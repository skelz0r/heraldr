#if DEBUG
    import Foundation

    actor FakeMac: MacTransport {
        static let pairedMac = PairedMac(
            addresses: ["192.168.1.20", "100.64.0.2"], port: 22, username: "me", hostKeyFingerprint: "SHA256:fake")

        private(set) var scenario: FakeMacScenario
        private(set) var commands: [String] = []
        private(set) var prompts: [String] = []
        private(set) var lexiconBackup: Data?
        private(set) var replies: [String] = []
        private(set) var queueScripts: [String] = []
        private(set) var relay: (dispatcher: String, template: String)?
        private var sequence = 100
        private var holds: Set<String> = []
        private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
        private var staleAt: String?
        private var staleError = MacLinkError.connectionLost

        init(_ scenario: FakeMacScenario) {
            self.scenario = scenario
            holds = Set(scenario.stalled ?? [])
            staleAt = scenario.connectionLostAt
            lexiconBackup = scenario.lexiconBackupAtPairing.map { Data($0.utf8) }
        }

        func goStale(failingAt step: String, with error: MacLinkError = .connectionLost) {
            staleAt = step
            staleError = error
        }

        func goStale() {
            goStale(failingAt: Self.nextCommand)
        }

        private static let nextCommand = "*"

        func update(_ change: @Sendable (inout FakeMacScenario) -> Void) {
            change(&scenario)
        }

        func setJob(_ id: String, state: String, error: String? = nil) {
            guard let index = scenario.jobs?.firstIndex(where: { $0.id == id }) else { return }
            scenario.jobs?[index].state = state
            scenario.jobs?[index].error = error
        }

        func hold(_ step: String) {
            holds.insert(step)
        }

        func release(_ step: String, keepHolding: Bool = false) {
            if !keepHolding { holds.remove(step) }
            waiting.removeValue(forKey: step)?.resume()
        }

        func isWaiting(at step: String) -> Bool {
            waiting[step] != nil
        }

        func run(_ command: String, input: Data, timeout: Duration, replayable: Bool) async throws -> CommandResult {
            let arguments = Self.scriptArguments(of: command)
            let step = Self.step(of: arguments)
            if command.contains("herdr-dispatch' ") { queueScripts.append("mac") }
            if command.contains("heraldr/herdr-dispatch\" ") { queueScripts.append("copy") }
            try await pass(step)
            commands.append(arguments.isEmpty ? step : arguments.joined(separator: " "))
            let result = respond(to: step, arguments: arguments, input: input)
            try await pass("\(step):done")
            return result
        }

        private func respond(to step: String, arguments: [String], input: Data) -> CommandResult {
            if let failure = scenario.failures?[step] {
                return Self.failure(failure)
            }
            switch step {
            case "version":
                guard let version = scenario.macDispatchVersion else { return CommandResult(exitStatus: 1, stdout: Data(), stderr: Data()) }
                return .success("/Users/me/dotfiles/bin/herdr-dispatch\n\(version)\n")
            case "status":
                return .success(statusOutput())
            case "enqueue", "start":
                guard let options = Self.options(arguments.dropFirst()) else { return Self.failure("2:unknown enqueue argument") }
                return enqueue(options, prompt: input)
            case "configure-relay" where arguments.count == 2 && !input.isEmpty:
                relay = (arguments[1], String(decoding: input, as: UTF8.self))
                return .success("")
            case "configure-relay":
                return Self.failure("2:usage")
            case "attach":
                guard ["jpg", "png"].contains(arguments.dropFirst().first ?? "") else { return Self.failure("2:invalid extension") }
                guard !input.isEmpty, input.count <= 20_000_000 else { return Self.failure("2:invalid attachment size: \(input.count)") }
                sequence += 1
                return .success("/Users/me/.local/state/heraldr/attachments/capture-\(sequence).jpg\n")
            case "read-answer" where arguments.count == 2:
                guard let answer = scenario.answers?[arguments[1]] else {
                    return CommandResult(exitStatus: 2, stdout: Data(), stderr: Data("no answer for \(arguments[1])".utf8))
                }
                return .success(answer)
            case "install-dispatch" where input.isEmpty, "register-push" where input.isEmpty:
                return Self.failure("2:empty file")
            case "reply" where arguments.count == 4:
                return reply(pane: arguments[1], questionId: arguments[2], option: arguments[3], hook: input)
            case "reply":
                return Self.failure("2:usage")
            case "lexicon-get":
                return CommandResult(exitStatus: 0, stdout: lexiconBackup ?? Data(), stderr: Data())
            case "lexicon-put":
                lexiconBackup = input
                return .success("")
            default:
                return .success("")
            }
        }

        private func enqueue(_ options: [String: String], prompt: Data) -> CommandResult {
            guard let workspaceId = options["--workspace"], !workspaceId.isEmpty else { return Self.failure("2:usage") }
            if let announced = options["--bytes"] {
                guard options["--start"] == nil, announced.wholeMatch(of: #/0|[1-9][0-9]*/#) != nil else { return Self.failure("2:usage") }
                guard announced == String(prompt.count) else {
                    return Self.failure("2:incomplete prompt: \(prompt.count) bytes received, \(announced) expected")
                }
            }
            if let pane = options["--pane"] {
                guard options["--label"] == nil, options["--start"] == nil else { return Self.failure("2:usage") }
                guard pane.wholeMatch(of: #/[A-Za-z0-9]+:[A-Za-z0-9]+/#) != nil else { return Self.failure("2:invalid pane: \(pane)") }
                guard !prompt.isEmpty else { return Self.failure("2:empty prompt") }
                return .success(enqueue(workspaceId: workspaceId, agent: pane, prompt: prompt))
            }
            guard let label = options["--label"], !label.isEmpty else { return Self.failure("2:invalid label") }
            let mains = mainAgents(of: workspaceId)
            let named = AgentName.forWorkspace(label: label)
            guard mains.count <= 1 || mains.contains(named) else {
                return Self.failure("2:several -main agents in \(workspaceId): \(mains.joined(separator: " "))")
            }
            let agent = mains.count == 1 ? mains[0] : named
            if options["--start"] != nil {
                guard options["--keep-context"] == nil else { return Self.failure("2:usage") }
                return .success(start(workspaceId: workspaceId, agent: agent))
            }
            guard !prompt.isEmpty else { return Self.failure("2:empty prompt") }
            return .success(enqueue(workspaceId: workspaceId, agent: agent, prompt: prompt))
        }

        func exchangeWithHerdr(_ request: Data) async throws -> Data {
            let method = (try? JSONSerialization.jsonObject(with: request) as? [String: Any])?["method"] as? String ?? ""
            try await pass(method)
            commands.append(method)
            if let failure = scenario.failures?[method] {
                return Self.json(["id": "cli", "error": ["code": "fake_failure", "message": failure]])
            }
            switch method {
            case "workspace.list":
                return Self.json(["id": "cli", "result": ["type": "workspace_list", "workspaces": workspacesPayload()]])
            case "agent.list":
                return Self.json(["id": "cli", "result": ["type": "agent_list", "agents": agentsPayload()]])
            case "tab.list":
                return Self.json(["id": "cli", "result": ["type": "tab_list", "tabs": tabsPayload()]])
            default:
                return Self.json(["id": "cli", "error": ["code": "unknown_method", "message": "unknown method \(method)"]])
            }
        }

        func disconnect() async {
            staleAt = nil
        }

        nonisolated func newLink() -> any MacTransport {
            FakeLink(mac: self)
        }

        private func pass(_ step: String) async throws {
            if holds.contains(step) {
                await withCheckedContinuation { waiting[step] = $0 }
            }
            try Task.checkCancellation()
            if staleAt == step || (staleAt == Self.nextCommand && !step.hasSuffix(":done")) {
                staleAt = nil
                throw staleError
            }
            if let unreachable = scenario.unreachable {
                throw MacLinkError.unreachable(unreachable)
            }
        }

        private func reply(pane: String, questionId: String, option: String, hook: Data) -> CommandResult {
            guard pane.wholeMatch(of: #/[A-Za-z0-9]+:[A-Za-z0-9]+/#) != nil else { return Self.failure("2:invalid pane: \(pane)") }
            guard questionId.wholeMatch(of: #/[0-9a-f]{16}/#) != nil else { return Self.failure("2:invalid question: \(questionId)") }
            guard let number = Int(option), option.wholeMatch(of: #/[1-9]/#) != nil else { return Self.failure("2:invalid option: \(option)") }
            guard !hook.isEmpty else { return Self.failure("2:empty hook") }
            guard let index = scenario.agents?.firstIndex(where: { $0.paneId == pane }), let agent = scenario.agents?[index] else {
                return Self.failure("3:Claude is no longer waiting for this answer")
            }
            guard agent.name?.hasSuffix(AgentName.suffix) == true else { return Self.failure("2:pane \(pane) is not a -main agent") }
            guard agent.status == "blocked" else { return Self.failure("3:Claude is no longer waiting for this answer") }
            guard let question = agent.question, question.id == questionId else { return Self.failure("3:the question on the Mac changed") }
            guard question.options.contains(number) else { return Self.failure("2:option \(number) cannot be answered from the iPhone") }
            replies.append("\(pane) \(number)")
            scenario.agents?[index].status = "working"
            scenario.agents?[index].question = nil
            return .success("")
        }

        private func mainAgents(of workspaceId: String) -> [String] {
            (scenario.agents ?? []).compactMap { agent in
                guard agent.workspaceId == workspaceId, let name = agent.name, name.hasSuffix(AgentName.suffix) else { return nil }
                return name
            }
        }

        private func enqueue(workspaceId: String, agent: String, prompt: Data) -> String {
            prompts.append(String(decoding: prompt, as: UTF8.self))
            sequence += 1
            let id = "20261012120000-\(String(format: "%012d", sequence))-fa\(sequence)"
            let (state, error) = outcome(workspaceId: workspaceId, agent: agent)
            scenario.jobs = (scenario.jobs ?? []) + [FakeMacScenario.Job(id: id, workspaceId: workspaceId, agent: agent, state: state, error: error)]
            if state == "sent" {
                startWorking(agent)
            }
            return id + "\n"
        }

        private func start(workspaceId: String, agent: String) -> String {
            sequence += 1
            let id = "20261012120000-\(String(format: "%012d", sequence))-fa\(sequence)"
            let owner = scenario.agents?.first { $0.name == agent }?.workspaceId
            let tab = scenario.tabs?.first { $0.workspaceId == workspaceId }
            let pending = (scenario.jobs ?? []).contains { $0.agent == agent && ($0.state == "queued" || $0.state == "sending") }
            let error: String? =
                if pending { nil } else if let owner {
                    owner == workspaceId ? nil : "agent \(agent) belongs to workspace \(owner)"
                } else if tab != nil { scenario.startFailure } else { "first tab not found in \(workspaceId)" }
            if !pending && owner == nil && error == nil {
                scenario.agents =
                    (scenario.agents ?? []) + [
                        FakeMacScenario.Agent(
                            name: agent, kind: "claude", paneId: "\(workspaceId):p\(sequence)", workspaceId: workspaceId, tabId: tab?.id,
                            status: "idle")
                    ]
            }
            scenario.jobs =
                (scenario.jobs ?? []) + [
                    FakeMacScenario.Job(
                        id: id, workspaceId: workspaceId, agent: agent, state: pending ? "queued" : error == nil ? "sent" : "failed",
                        error: error, kind: "start")
                ]
            return id + "\n"
        }

        private func outcome(workspaceId: String, agent: String) -> (String, String?) {
            let agents = scenario.agents ?? []
            let isPane = agent.contains(":")
            let pending = (scenario.jobs ?? []).contains { $0.agent == agent && ($0.state == "queued" || $0.state == "sending") }
            guard let target = agents.first(where: { isPane ? $0.paneId == agent : $0.name == agent }) else {
                if isPane { return ("failed", "no Claude left in pane \(agent)") }
                if pending { return ("queued", nil) }
                guard scenario.tabs?.contains(where: { $0.workspaceId == workspaceId }) == true else {
                    return ("failed", "first tab not found in \(workspaceId)")
                }
                return scenario.startFailure.map { ("failed", $0) } ?? ("sent", nil)
            }
            if isPane && target.kind != "claude" {
                return ("failed", "no Claude left in pane \(agent)")
            }
            if isPane, let name = target.name {
                return ("failed", "pane \(agent) is agent \(name): target it by name")
            }
            if let owner = target.workspaceId, owner != workspaceId {
                return ("failed", isPane ? "pane \(agent) belongs to workspace \(owner)" : "agent \(agent) belongs to workspace \(owner)")
            }
            return ["idle", "done"].contains(target.status) && !pending ? ("sent", nil) : ("queued", nil)
        }

        private func startWorking(_ agent: String) {
            guard let index = scenario.agents?.firstIndex(where: { $0.name == agent || $0.paneId == agent }) else { return }
            scenario.agents?[index].status = "working"
        }

        private func statusOutput() -> String {
            (scenario.jobs ?? []).map { job in
                [
                    job.id, job.workspaceId, job.agent, job.state, job.error ?? "", job.answered == true ? "answered" : "",
                    job.kind ?? "send",
                ]
                .joined(separator: "\t")
            }
            .joined(separator: "\n") + "\n"
        }

        private func workspacesPayload() -> [[String: Any]] {
            (scenario.workspaces ?? []).map { workspace in
                [
                    "workspace_id": workspace.id, "number": workspace.number, "label": workspace.label,
                    "agent_status": "working", "focused": false, "pane_count": 2, "tab_count": 2,
                ]
            }
        }

        private func tabsPayload() -> [[String: Any]] {
            (scenario.tabs ?? []).map { tab in
                var payload: [String: Any] = [
                    "tab_id": tab.id, "workspace_id": tab.workspaceId, "number": tab.number,
                    "agent_status": "idle", "focused": false, "pane_count": 1,
                ]
                payload["label"] = tab.label
                return payload
            }
        }

        private func agentsPayload() -> [[String: Any]] {
            (scenario.agents ?? []).map { agent in
                var payload: [String: Any] = [
                    "agent_status": agent.status, "focused": false, "revision": 3, "cwd": "/Users/me/work",
                    "agent_session": ["agent": "claude", "kind": "id", "value": "session"],
                ]
                payload["name"] = agent.name
                payload["agent"] = agent.kind
                payload["pane_id"] = agent.paneId
                payload["workspace_id"] = agent.workspaceId
                payload["tab_id"] = agent.tabId
                return payload
            }
        }

        private static func json(_ object: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        }

        static func scriptArguments(of command: String) -> [String] {
            for script in ["heraldr.sh\" ", "herdr-dispatch\" ", "herdr-dispatch' "] {
                if let range = command.range(of: script, options: .backwards) {
                    return shellWords(String(command[range.upperBound...]))
                }
            }
            return command.contains("command -v herdr-dispatch") ? ["version"] : []
        }

        private static func step(of arguments: [String]) -> String {
            guard let first = arguments.first else { return "install" }
            return first == "enqueue" && arguments.contains("--start") ? "start" : first
        }

        private static func options(_ arguments: ArraySlice<String>) -> [String: String]? {
            var options: [String: String] = [:]
            var remaining = arguments[...]
            while let flag = remaining.popFirst() {
                switch flag {
                case "--start", "--keep-context":
                    options[flag] = ""
                case "--workspace", "--label", "--pane", "--bytes":
                    guard let value = remaining.popFirst() else { return nil }
                    options[flag] = value
                default:
                    return nil
                }
            }
            return options
        }

        private static func shellWords(_ text: String) -> [String] {
            var words: [String] = []
            var current = ""
            var quoted = false
            var inWord = false
            var escaped = false
            for character in text {
                if escaped {
                    current.append(character)
                    escaped = false
                } else if quoted {
                    if character == "'" { quoted = false } else { current.append(character) }
                } else if character == "'" {
                    quoted = true
                    inWord = true
                } else if character == "\\" {
                    escaped = true
                    inWord = true
                } else if character == " " {
                    if inWord { words.append(current) }
                    current = ""
                    inWord = false
                } else {
                    current.append(character)
                    inWord = true
                }
            }
            if inWord { words.append(current) }
            return words
        }
    }

    private actor FakeLink: MacTransport {
        private let mac: FakeMac
        private var closed = false

        init(mac: FakeMac) {
            self.mac = mac
        }

        func run(_ command: String, input: Data, timeout: Duration, replayable: Bool) async throws -> CommandResult {
            try refuseWhenClosed()
            let result = try await mac.run(command, input: input, timeout: timeout, replayable: replayable)
            try refuseWhenClosed()
            return result
        }

        func exchangeWithHerdr(_ request: Data) async throws -> Data {
            try refuseWhenClosed()
            let response = try await mac.exchangeWithHerdr(request)
            try refuseWhenClosed()
            return response
        }

        func disconnect() async {
            closed = true
            await mac.disconnect()
        }

        private func refuseWhenClosed() throws {
            guard !closed else { throw MacLinkError.unreachable("no paired Mac") }
        }
    }

    extension FakeMac {
        static func failure(_ scripted: String) -> CommandResult {
            let parts = scripted.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let status = Int32(parts[0]) else {
                return CommandResult(exitStatus: 1, stdout: Data(), stderr: Data(scripted.utf8))
            }
            return CommandResult(exitStatus: status, stdout: Data(), stderr: Data(parts[1].utf8))
        }
    }

    extension CommandResult {
        static func success(_ output: String) -> CommandResult {
            CommandResult(exitStatus: 0, stdout: Data(output.utf8), stderr: Data())
        }
    }
#endif
