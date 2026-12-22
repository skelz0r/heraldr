import Foundation

struct DispatchJob: Identifiable, Equatable, Sendable {
    enum State: String, Sendable {
        case queued
        case sending
        case sent
        case failed
    }

    enum Kind: String, Sendable {
        case send
        case start
    }

    let id: String
    let workspaceId: String
    let agent: String
    let state: State
    let error: String?
    var answered = false
    var kind = Kind.send

    var isPending: Bool { state == .queued || state == .sending }
    var targetsPane: Bool { agent.contains(":") }

    static func parse(statusOutput: String) -> [DispatchJob] {
        statusOutput.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 4, let state = State(rawValue: fields[3]),
                fields[2].hasSuffix(AgentName.suffix) || fields[2].contains(":")
            else { return nil }
            let error = fields.count > 4 && !fields[4].isEmpty ? fields[4] : nil
            return DispatchJob(
                id: fields[0], workspaceId: fields[1], agent: fields[2], state: state, error: error,
                answered: fields.count > 5 && fields[5] == "answered",
                kind: fields.count > 6 && fields[6] == Kind.start.rawValue ? .start : .send)
        }
    }
}

struct UnconfirmedSend: Error, LocalizedError {
    static let advice = "The Mac may have received the request: check in Claude before resending it."

    let cause: any Error

    var errorDescription: String? { "\(cause.localizedDescription). \(Self.advice)" }
}

struct Dispatcher: Sendable {
    let link: any MacTransport
    let queue: QueueResolver

    private static let stateDirectory = "\"$HOME/.local/state/heraldr\""
    static let script = "\"$HOME/.local/state/heraldr/heraldr.sh\""

    static let bundledScript: Data = Bundle.main.resource("heraldr.sh")
    static let bundledNotifyHook: Data = Bundle.main.resource("notify-hook.mjs")

    func registerPush(_ device: PushDevice) async throws {
        try await installScript()
        let arguments = [device.token, device.environment, device.topic, device.teamId].map(ShellWord.quoted).joined(separator: " ")
        let result = try await link.run("/bin/sh \(Self.script) register-push \(arguments)", input: Self.bundledNotifyHook)
        guard result.exitStatus == 0 else { throw failure(result) }
    }

    func reply(to question: QuestionReply, choosing option: QuestionReply.Option) async throws {
        try await installScript()
        let arguments = [question.paneId, question.questionId, String(option.number)].map(ShellWord.quoted).joined(separator: " ")
        let result = try await link.run("/bin/sh \(Self.script) reply \(arguments)", input: Self.bundledNotifyHook, replayable: false)
        guard result.exitStatus == 0 else { throw failure(result) }
    }

    func upload(_ image: Data) async throws -> String {
        let result = try await link.run("/bin/sh \(Self.script) attach jpg", input: image)
        guard result.exitStatus == 0 else { throw failure(result) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func send(_ text: String, attachments: [String] = [], to workspace: Workspace) async throws -> String {
        let script = try await queue.script(using: self)
        return try await enqueueRequest(
            script, ["--workspace", workspace.id, "--label", workspace.label],
            prompt: PromptEnvelope.wrap(text, attachments: attachments, for: workspace, answeringWith: script))
    }

    func send(
        _ text: String, attachments: [String] = [], toPane paneId: String, in workspace: Workspace, clearingContext: Bool
    ) async throws -> String {
        guard valid(paneId: paneId) else { throw MacLinkError.commandFailed(status: 2, stderr: "invalid pane: \(paneId)") }
        let script = try await queue.script(using: self)
        return try await enqueueRequest(
            script, ["--workspace", workspace.id, "--pane", paneId] + (clearingContext ? [] : ["--keep-context"]),
            prompt: PromptEnvelope.forTab(text, attachments: attachments))
    }

    func startMain(of workspace: Workspace) async throws -> String {
        let script = try await queue.script(using: self)
        return try await enqueueStart(script, ["--workspace", workspace.id, "--label", workspace.label])
    }

    private func enqueueRequest(_ script: QueueScript, _ arguments: [String], prompt: String) async throws -> String {
        try await installScript()
        do {
            let jobId = try await runEnqueue(script, arguments, prompt: prompt)
            guard !jobId.isEmpty else { throw MacLinkError.connectionLost }
            return jobId
        } catch {
            guard Self.mayHaveReachedTheMac(error) else { throw error }
            throw UnconfirmedSend(cause: error)
        }
    }

    private static func mayHaveReachedTheMac(_ error: any Error) -> Bool {
        switch error as? MacLinkError {
        case .unreachable, .hostKeyChanged, .authenticationRefused, .tailscaleSSH, .commandFailed: false
        case .connectionLost, .timedOut, nil: true
        }
    }

    private func enqueueStart(_ script: QueueScript, _ arguments: [String]) async throws -> String {
        try await installScript()
        return try await runEnqueue(script, arguments + ["--start"], prompt: nil)
    }

    private func runEnqueue(_ script: QueueScript, _ arguments: [String], prompt: String?) async throws -> String {
        let input = Data((prompt ?? "").utf8)
        let announcedSize = prompt == nil ? [] : ["--bytes", String(input.count)]
        let command = "\(script.invocation) enqueue \((arguments + announcedSize).map(ShellWord.quoted).joined(separator: " "))"
        let result = try await queued(link.run(command, input: input, replayable: false), by: script)
        guard result.exitStatus == 0 else { throw failure(result) }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func queued(_ result: CommandResult, by script: QueueScript) async -> CommandResult {
        if result.exitStatus == Self.commandNotFound { await queue.forget(script) }
        return result
    }

    private static let commandNotFound: Int32 = 127

    private func valid(paneId: String) -> Bool {
        paneId.wholeMatch(of: #/[A-Za-z0-9]+:[A-Za-z0-9]+/#) != nil
    }

    func jobs() async throws -> [DispatchJob] {
        guard let script = try? await queue.script(using: self) else { return [] }
        let result = try await queued(link.run("\(script.invocation) status"), by: script)
        guard result.exitStatus == 0 else { throw failure(result) }
        return DispatchJob.parse(statusOutput: result.output)
    }

    var lexiconMirror: LexiconMirror {
        LexiconMirror(
            fetch: {
                try await installScript()
                let result = try await link.run("/bin/sh \(Self.script) lexicon-get")
                guard result.exitStatus == 0 else { throw failure(result) }
                return result.stdout
            },
            store: { lexicon in
                try await installScript()
                let result = try await link.run("/bin/sh \(Self.script) lexicon-put", input: lexicon)
                guard result.exitStatus == 0 else { throw failure(result) }
            })
    }

    func answer(toJob jobId: String) async throws -> Answer {
        let script = try await queue.script(using: self)
        let result = try await queued(link.run("\(script.invocation) read-answer \(ShellWord.quoted(jobId))"), by: script)
        guard result.exitStatus == 0 else { throw failure(result) }
        guard let answer = Answer(scriptOutput: result.output) else {
            throw MacLinkError.commandFailed(status: result.exitStatus, stderr: "unreadable answer")
        }
        return answer
    }

    var journalMirror: DictationJournalMirror {
        DictationJournalMirror { entries in
            try await installScript()
            let result = try await link.run("/bin/sh \(Self.script) journal-append", input: entries)
            guard result.exitStatus == 0 else { throw failure(result) }
        }
    }

    func installScript() async throws {
        let incoming = "\(Self.stateDirectory)/incoming-$$.sh"
        let command = "mkdir -p \(Self.stateDirectory) && cat > \(incoming) && /bin/sh \(incoming) install < \(incoming); rc=$?; rm -f \(incoming); exit $rc"
        let result = try await link.run(command, input: Self.bundledScript)
        guard result.exitStatus == 0 else { throw failure(result) }
    }

    func resolveQueueScript() async throws -> QueueScript {
        let found = try await link.run(
            "dispatcher=\"$(command -v herdr-dispatch)\" && printf '%s\\n' \"$dispatcher\" && /bin/bash \"$dispatcher\" version")
        let lines = found.output.split(separator: "\n", maxSplits: 1).map(String.init)
        let script = QueueScript.choose(
            macPath: found.exitStatus == 0 ? lines.first : nil,
            macVersion: found.exitStatus == 0 && lines.count == 2 ? HerdrDispatchVersion(versionOutput: lines[1]) : nil,
            bundled: QueueScript.bundledVersion)
        try await installScript()
        if script.isCopy {
            let installed = try await link.run("/bin/sh \(Self.script) install-dispatch", input: QueueScript.bundledCopy)
            guard installed.exitStatus == 0 else { throw unavailable(installed) }
        }
        let relay = try await link.run(
            "/bin/sh \(Self.script) configure-relay \(script.path)", input: Data(PromptEnvelope.relayTemplate(answeringWith: script).utf8))
        guard relay.exitStatus == 0 else { throw failure(relay) }
        return script
    }

    private func failure(_ result: CommandResult) -> MacLinkError {
        .commandFailed(status: result.exitStatus, stderr: result.errorOutput)
    }

    private func unavailable(_ result: CommandResult) -> MacLinkError {
        .commandFailed(
            status: result.exitStatus,
            stderr: "herdr-dispatch missing or too old on the Mac, and its copy could not be installed: \(result.errorOutput)")
    }
}
