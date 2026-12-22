import CryptoKit
import Foundation
import Testing

@testable import Heraldr

@MainActor
private struct Session {
    let mac: FakeMac
    let model: AppModel
    let suite: String

    init(
        _ scenario: FakeMacScenario, suite: String = "heraldr-tests-\(UUID().uuidString)", pollingInterval: Duration = .seconds(5)
    ) async {
        mac = FakeMac(scenario)
        model = AppModel(environment: .fake(scenario, mac: mac, suiteName: suite, pollingInterval: pollingInterval))
        self.suite = suite
        await model.refresh()
    }

    func relaunched() async -> AppModel {
        let model = AppModel(environment: .fake(await mac.scenario, mac: mac, suiteName: suite, relaunching: true))
        await model.refresh()
        return model
    }

    func workspace(_ id: String) throws -> Workspace {
        try #require(model.workspaces.first { $0.id == id })
    }

    func tab(_ id: String) throws -> Tab {
        try #require(model.tabs.first { $0.id == id })
    }
}

private func eventually(
    _ expectation: String, isolation: isolated (any Actor)? = #isolation, _ condition: () async -> Bool
) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            Issue.record("still waiting after 20 s: \(expectation)")
            return
        }
        await Task.yield()
    }
}

extension FakeMac {
    fileprivate func reached(_ step: String) async {
        await eventually("the Mac receives \(step)") { self.isWaiting(at: step) }
    }
}

private actor DialedConnection: MacConnection {
    private(set) var closed = false
    var isConnected: Bool { !closed }

    func run(_ command: String, input: Data, timeout: Duration) async throws -> CommandResult { .success("/Users/me") }
    func exchangeWithHerdr(at socketPath: String, _ request: Data) async throws -> Data { Data() }
    func close(timeout: Duration) async throws { closed = true }
}

private actor DialingMac {
    let connection = DialedConnection()
    private var pending: CheckedContinuation<Void, Never>?

    var isDialed: Bool { pending != nil }

    func answer(from address: String) async -> (connection: any MacConnection, address: String) {
        await withCheckedContinuation { pending = $0 }
        return (connection, address)
    }

    func pickUp() {
        pending?.resume()
        pending = nil
    }
}

private func world(
    agents: [FakeMacScenario.Agent] = [], jobs: [FakeMacScenario.Job] = [], failures: [String: String] = [:]
) -> FakeMacScenario {
    FakeMacScenario(
        workspaces: [
            .init(id: "wA", number: 1, label: "~"),
            .init(id: "wS", number: 2, label: "Acme"),
            .init(id: "wM", number: 3, label: "Naïve search"),
        ],
        tabs: [
            .init(id: "wA:t1", workspaceId: "wA", number: 1, label: "claude"),
            .init(id: "wS:t1", workspaceId: "wS", number: 1, label: "claude"),
            .init(id: "wS:t2", workspaceId: "wS", number: 2, label: "login-2fa"),
            .init(id: "wM:t3", workspaceId: "wM", number: 1, label: "claude"),
        ],
        agents: agents, jobs: jobs, failures: failures)
}

private func main(_ name: String, in workspace: String, _ status: String) -> FakeMacScenario.Agent {
    .init(name: name, kind: "claude", paneId: "\(workspace):p1", workspaceId: workspace, tabId: "\(workspace):t1", status: status)
}

private func tabClaude(_ status: String) -> FakeMacScenario.Agent {
    .init(name: nil, kind: "claude", paneId: "wS:p9", workspaceId: "wS", tabId: "wS:t2", status: status)
}

@MainActor
@Suite("Notice shown after a send")
struct SendNoticeTests {
    @Test("to a ready main: the Mac clears the context then hands over")
    func readyMain() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))

        try await session.model.send("Fix the bug", to: Target(session.workspace("wS")))

        #expect(session.model.notice?.kind == .sent)
        #expect(session.model.notice?.title == "Sent to Acme")
        #expect(session.model.notice?.detail == "The Mac clears Claude's context, then hands it the request.")
    }

    @Test("without agent: the Mac starts Claude in the first tab under the agent name")
    func missingAgent() async throws {
        let session = await Session(world())

        try await session.model.send("Add a subtitle", to: Target(session.workspace("wM")))

        #expect(session.model.notice?.title == "Sent to Naïve search")
        #expect(session.model.notice?.detail == "The Mac starts Claude in the first tab, named naive-search-main, then hands it the request.")
    }

    @Test("to a renamed workspace: the existing -main gets the request, no other one is started")
    func renamedWorkspace() async throws {
        let session = await Session(world(agents: [main("herdr-ios-companion-main", in: "wM", "idle")]))

        try await session.model.send("Add a subtitle", to: Target(session.workspace("wM")))

        #expect(session.model.notice?.detail == "The Mac clears Claude's context, then hands it the request.")
        #expect(await session.mac.scenario.jobs?.map(\.agent) == ["herdr-ios-companion-main"])
    }

    @Test("to an agent that works, is blocked or already has a queued send: queued")
    func busyAgent() async throws {
        let session = await Session(
            world(
                agents: [main("acme-main", in: "wS", "blocked"), main("home-main", in: "wA", "idle")],
                jobs: [.init(id: "j1", workspaceId: "wA", agent: "home-main", state: "queued")]))

        try await session.model.send("After your question", to: Target(session.workspace("wS")))
        #expect(session.model.notice?.kind == .queued)
        #expect(session.model.notice?.title == "Queued for Acme")
        #expect(session.model.notice?.detail == "Claude is busy: the request goes out as soon as it is done.")

        try await session.model.send("After the pending send", to: Target(session.workspace("wA")))
        #expect(session.model.notice?.title == "Queued for ~")
    }

    @Test("to a ready tab: as is without /clear, context cleared with /clear")
    func readyTab() async throws {
        let session = await Session(world(agents: [tabClaude("done")]))
        let target = Target(try session.workspace("wS"), tab: try session.tab("wS:t2"))

        try await session.model.send("Make the button bigger", to: target)
        #expect(session.model.notice?.title == "Sent to Acme — login-2fa")
        #expect(session.model.notice?.detail == "The Mac hands the request as is to Claude, which keeps its context.")

        await session.mac.update { $0.agents?[0].status = "idle" }
        await session.model.refresh()
        try await session.model.send("Start over", to: target, clearingContext: true)
        #expect(session.model.notice?.detail == "The Mac clears Claude's context, then hands it the request.")
        let sizes = await session.mac.prompts.map(\.utf8.count)
        #expect(
            await session.mac.commands.filter { $0.contains("--pane") } == [
                "enqueue --workspace wS --pane wS:p9 --keep-context --bytes \(sizes[0])",
                "enqueue --workspace wS --pane wS:p9 --bytes \(sizes[1])",
            ])
    }

    @Test("to a tab whose Claude reports no pane id: refused, never handed to the -main of the workspace")
    func tabWithoutPaneId() async throws {
        var claude = tabClaude("idle")
        claude.paneId = ""
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle"), claude]))
        let target = Target(try session.workspace("wS"), tab: try session.tab("wS:t2"))

        await #expect(throws: (any Error).self) {
            try await session.model.send("Start over", to: target, clearingContext: true)
        }
        #expect(await session.mac.commands.allSatisfy { !$0.hasPrefix("enqueue") })
    }
}

@MainActor
@Suite("Failed send")
struct SendFailureTests {
    @Test("a send announces its size in bytes, accents and emoji included, so that the Mac refuses it when the connection cuts it")
    func announcedSize() async throws {
        let session = await Session(world(agents: [tabClaude("idle")]))

        try await session.model.send("Décale le café 📯", to: Target(try session.workspace("wS"), tab: try session.tab("wS:t2")))

        let prompt = try #require(await session.mac.prompts.first)
        #expect(prompt.utf8.count > prompt.count)
        #expect(await session.mac.commands.contains { $0.hasSuffix("--bytes \(prompt.utf8.count)") })
    }

    @Test("a send refused by the Mac reports its error to the preview and is marked failed in the history")
    func refusedByMac() async throws {
        let session = await Session(world(failures: ["enqueue": "2:invalid agent name: x"]))

        await #expect(throws: MacLinkError.self) {
            try await session.model.send("Request", to: Target(try session.workspace("wS")))
        }

        let entry = try #require(session.model.history.entries.first)
        #expect(entry.status == .failed)
        #expect(entry.error == "Command refused by the Mac (2): invalid agent name: x")
    }

    @Test("several -main, none named after the label: the target says so and the Mac refuses the send")
    func severalMains() async throws {
        let session = await Session(
            world(agents: [main("w---acme-main", in: "wS", "idle"), main("acme_api-main", in: "wS", "idle")]))
        let target = Target(try session.workspace("wS"))

        #expect(session.model.targetState(for: target) == .ambiguousMain(["w---acme-main", "acme_api-main"]))
        await #expect(throws: MacLinkError.self) { try await session.model.send("Request", to: target) }

        #expect(
            session.model.history.entries.first?.error
                == "Command refused by the Mac (2): several -main agents in wS: w---acme-main acme_api-main")
        #expect(await session.mac.scenario.jobs?.isEmpty ?? true)
    }

    @Test("a send that fails on the Mac before the next refresh is announced")
    func failsBeforeNextRefresh() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wM", "idle")]))

        try await session.model.send("Wrong target", to: Target(session.workspace("wS")))

        #expect(session.model.notice?.kind == .failed)
        #expect(session.model.notice?.title == "Failed to send to Acme")
        #expect(session.model.notice?.detail == "agent acme-main belongs to workspace wM")
    }

    @Test("a send seen failed by another refresh before the Mac returned its id is still announced")
    func failureSeenBeforeJobId() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wM", "idle")]))
        await session.mac.hold("enqueue:done")
        let acme = try session.workspace("wS")
        let sending = Task { try await session.model.send("Wrong target", to: Target(acme)) }
        while !(await session.mac.isWaiting(at: "enqueue:done")) { await Task.yield() }
        await session.model.refresh()
        await session.mac.release("enqueue:done")

        try await sending.value

        #expect(session.model.notice?.title == "Failed to send to Acme")
        #expect(session.model.notice?.detail == "agent acme-main belongs to workspace wM")
    }

    @Test("two tracked sends that fail between two refreshes are both announced")
    func twoFailures() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "working"), main("home-main", in: "wA", "working")]))
        try await session.model.send("First", to: Target(session.workspace("wS")))
        try await session.model.send("Second", to: Target(session.workspace("wA")))
        let jobs = await session.mac.scenario.jobs ?? []

        for job in jobs {
            await session.mac.setJob(job.id, state: "failed", error: "agent wait: agent_not_found")
        }
        await session.model.refresh()

        #expect(session.model.notice?.title == "2 sends failed")
        #expect(session.model.notice?.detail == "Acme: agent wait: agent_not_found\n~: agent wait: agent_not_found")
    }

    @Test("a failure already announced is not announced again at the next refresh")
    func announcedOnce() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wM", "idle")]))
        try await session.model.send("Wrong target", to: Target(session.workspace("wS")))
        #expect(session.model.notice?.kind == .failed)
        session.model.notice = nil

        await session.model.refresh()

        #expect(session.model.notice == nil)
    }
}

@MainActor
@Suite("Send the Mac may have received without the app knowing")
struct UnconfirmedSendTests {
    private func sendLosingTheReply(_ error: MacLinkError, in session: Session) async throws -> SentRequest {
        await session.mac.hold("enqueue:done")
        let acme = try session.workspace("wS")
        let sending = Task { try await session.model.send("Fix the bug", to: Target(acme)) }
        await session.mac.reached("enqueue:done")
        await session.mac.goStale(failingAt: "enqueue:done", with: error)
        await session.mac.release("enqueue:done")
        await #expect(throws: (any Error).self) { try await sending.value }
        return try #require(session.model.history.entries.first)
    }

    @Test(
        "a reply lost once the Mac has the request is not announced as a failure: the history warns before a resend",
        arguments: [
            (MacLinkError.connectionLost, "Connection to the Mac lost"),
            (MacLinkError.timedOut, "The Mac did not answer in time"),
        ])
    func replyLost(error: MacLinkError, reason: String) async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))

        let entry = try await sendLosingTheReply(error, in: session)

        #expect(await session.mac.prompts.count == 1)
        #expect(entry.status == .unconfirmed)
        #expect(entry.error == "\(reason). The Mac may have received the request: check in Claude before resending it.")
    }

    @Test("a reply without a job id, from a channel closed too early, is not taken for a success")
    func replyWithoutJobId() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")], failures: ["enqueue": "0:channel closed"]))

        await #expect(throws: UnconfirmedSend.self) {
            try await session.model.send("Fix the bug", to: Target(session.workspace("wS")))
        }

        #expect(session.model.history.entries.first?.status == .unconfirmed)
        #expect(session.model.notice == nil)
    }

    @Test("a resend whose reply is lost says it may have been received, not that it failed")
    func resendReplyLost() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        try await session.model.send("Fix the bug", to: Target(session.workspace("wS")))
        let entry = try #require(session.model.history.entries.first)
        await session.mac.goStale(failingAt: "enqueue:done")

        await session.model.resend(entry)

        #expect(session.model.notice?.title == "Send to Acme not confirmed")
        #expect(
            session.model.notice?.detail
                == "Connection to the Mac lost. The Mac may have received the request: check in Claude before resending it.")
    }

    @Test("a send that finds the Mac unreachable before handing over the request is a failure")
    func unreachableBeforeEnqueue() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        let acme = try session.workspace("wS")
        await session.mac.hold("enqueue")
        let sending = Task { try await session.model.send("Fix the bug", to: Target(acme)) }
        await session.mac.reached("enqueue")
        await session.mac.update { $0.unreachable = "timed out" }
        await session.mac.release("enqueue")

        await #expect(throws: (any Error).self) { try await sending.value }

        #expect(await session.mac.prompts.isEmpty)
        #expect(session.model.history.entries.first?.status == .failed)
        #expect(session.model.history.entries.first?.error == "Mac unreachable (timed out)")
    }

    @Test("locking the iPhone right after Send leaves the app time to receive the Mac's reply")
    func backgroundTime() async throws {
        let scenario = world(agents: [main("acme-main", in: "wS", "idle")])
        let mac = FakeMac(scenario)
        var asked: [String] = []
        var given = 0
        let model = AppModel(
            environment: .fake(
                scenario, mac: mac, suiteName: "heraldr-tests-\(UUID().uuidString)",
                beginBackgroundTask: { name in
                    asked.append(name)
                    return { given += 1 }
                }))
        await model.refresh()
        let acme = try #require(model.workspaces.first { $0.id == "wS" })
        await mac.hold("enqueue:done")
        let sending = Task { try await model.send("Fix the bug", to: Target(acme)) }
        await mac.reached("enqueue:done")

        #expect(asked.count == 1)
        #expect(given == 0)
        await mac.release("enqueue:done")
        try await sending.value
        #expect(given == 1)
    }
}

@MainActor
@Suite("Screenshots attached to a send")
struct SendImagesTests {
    @Test("screenshots are stored on the Mac one by one, then cited by their path in the request")
    func imagesUploadedThenCited() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))

        try await session.model.send("The button overflows", images: [Data([1]), Data([2])], to: Target(session.workspace("wS")))

        let commands = await session.mac.commands.filter { $0.hasPrefix("attach") || $0.hasPrefix("enqueue") }
        let prompt = try #require(await session.mac.prompts.first)
        #expect(commands == ["attach jpg", "attach jpg", "enqueue --workspace wS --label Acme --bytes \(prompt.utf8.count)"])
        #expect(
            prompt.contains(
                "The button overflows\n\nAttached screenshots, read them with Read:\n- /Users/me/.local/state/heraldr/attachments/capture-101.jpg\n- /Users/me/.local/state/heraldr/attachments/capture-102.jpg"
            ))
        #expect(session.model.history.entries.first?.attachments?.count == 2)
    }

    @Test("a refused screenshot fails the send before the job, the stored screenshots stay in the history")
    func refusedImage() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        await session.mac.hold("attach")
        let sending = Task { try await session.model.send("Two screenshots", images: [Data([1]), Data([2])], to: Target(session.workspace("wS"))) }
        while !(await session.mac.isWaiting(at: "attach")) { await Task.yield() }
        await session.mac.release("attach", keepHolding: true)
        while !(await session.mac.isWaiting(at: "attach")) { await Task.yield() }
        await session.mac.update { $0.failures = ["attach": "1:attachments dir unavailable"] }
        await session.mac.release("attach")

        await #expect(throws: MacLinkError.self) { try await sending.value }

        let entry = try #require(session.model.history.entries.first)
        #expect(entry.status == .failed)
        #expect(entry.attachments == ["/Users/me/.local/state/heraldr/attachments/capture-101.jpg"])
        #expect(await session.mac.prompts.isEmpty)
    }
}

@MainActor
@Suite("Screen refresh")
struct RefreshTests {
    @Test("a tab.list failure keeps the last tab list, the rest of the screen is updated")
    func tabListFailureKeepsTabs() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        await session.mac.update {
            $0.failures = ["tab.list": "tab.list unavailable"]
            $0.agents?[0].status = "working"
        }

        await session.model.refresh()

        #expect(session.model.connection == .online)
        #expect(session.model.tabs.map(\.id) == ["wA:t1", "wS:t1", "wM:t3", "wS:t2"])
        #expect(session.model.targetState(for: try session.workspace("wS")) == .agent(.working, workingOnOurRequest: false))
    }

    @Test("without a tab list received, a tab.list failure lets the workspaces show without tabs")
    func tabListFailureFirstTime() async throws {
        let session = await Session(world(failures: ["tab.list": "tab.list unavailable"]))

        #expect(session.model.connection == .online)
        #expect(session.model.workspaces.count == 3)
        #expect(session.model.tabs.isEmpty)
    }

    @Test("a refresh requested during another one is not lost")
    func refreshDuringRefresh() async throws {
        let session = await Session(world())
        await session.mac.hold("status")
        let first = Task { await session.model.refresh() }
        while !(await session.mac.isWaiting(at: "status")) { await Task.yield() }
        await session.mac.update { $0.workspaces?.append(.init(id: "wN", number: 4, label: "New")) }
        await session.model.refresh()
        await session.mac.release("status")

        await first.value

        #expect(session.model.workspaces.map(\.id).contains("wN"))
    }

    @Test("touching a tile while a periodic refresh runs does not show the Mac as unreachable")
    func selectDuringPeriodicRefresh() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "working")]), pollingInterval: .milliseconds(10))
        await session.mac.hold("workspace.list")
        await session.mac.reached("workspace.list")

        session.model.select(try session.workspace("wM"))
        await session.mac.release("workspace.list", keepHolding: true)
        await session.mac.reached("workspace.list")

        #expect(session.model.connection == .online)
        await session.mac.release("workspace.list")
    }

    @Test("a refresh requested while a periodic refresh runs does not show the Mac as unreachable")
    func refreshDuringPeriodicRefresh() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "working")]), pollingInterval: .milliseconds(10))
        await session.mac.hold("workspace.list")
        await session.mac.reached("workspace.list")

        await session.model.refresh()
        for _ in 1...2 {
            await session.mac.release("workspace.list", keepHolding: true)
            await session.mac.reached("workspace.list")
        }

        #expect(session.model.connection == .online)
        await session.mac.release("workspace.list")
    }

    @Test("leaving the app during a periodic refresh lets it finish, then stops refreshing")
    func pauseDuringPeriodicRefresh() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "working")]), pollingInterval: .milliseconds(10))
        await session.mac.hold("workspace.list")
        await session.mac.reached("workspace.list")
        await session.mac.update { $0.workspaces?.append(.init(id: "wN", number: 4, label: "New")) }

        session.model.pause()
        await session.mac.release("workspace.list")
        await eventually("the refresh ends") { session.model.connection != .online || session.model.workspaces.count == 4 }

        #expect(session.model.connection == .online)
        let refreshes = await session.mac.commands.filter { $0 == "workspace.list" }.count
        try await Task.sleep(for: .milliseconds(100))
        #expect(await session.mac.commands.filter { $0 == "workspace.list" }.count == refreshes)
    }

    @Test("an agent without tab_id or workspace_id does not prevent reading the others")
    func agentWithoutTab() async throws {
        let session = await Session(
            world(agents: [
                .init(name: "orphan-main", kind: "claude", paneId: nil, workspaceId: nil, tabId: nil, status: "idle"),
                main("acme-main", in: "wS", "blocked"),
            ]))

        #expect(session.model.connection == .online)
        #expect(session.model.targetState(for: try session.workspace("wS")) == .agent(.blocked, workingOnOurRequest: false))
    }

    @Test("a targeted tab that disappears from herdr hands the target back to the main of its workspace")
    func targetedTabDisappears() async throws {
        let session = await Session(world(agents: [tabClaude("idle")]))
        session.model.select(try session.workspace("wS"), tab: try session.tab("wS:t2"))
        #expect(session.model.selectedTarget?.tab?.id == "wS:t2")

        await session.mac.update {
            $0.tabs?.removeAll { $0.id == "wS:t2" }
            $0.agents = []
        }
        await session.model.refresh()

        #expect(session.model.selectedTarget?.workspace.id == "wS")
        #expect(session.model.selectedTarget?.tab == nil)
    }
}

@MainActor
@Suite("Target working on the app's request")
struct WorkingOnOurRequestTests {
    @Test("after a send, the target works on your request, even after the app relaunches")
    func survivesRelaunch() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        try await session.model.send("Fix the bug", to: Target(session.workspace("wS")))
        #expect(session.model.targetState(for: try session.workspace("wS")) == .agent(.working, workingOnOurRequest: true))

        let relaunched = await session.relaunched()
        let acme = try #require(relaunched.workspaces.first { $0.id == "wS" })

        #expect(relaunched.targetState(for: acme) == .agent(.working, workingOnOurRequest: true))
    }

    @Test("a failed send does not count as a pending request")
    func failedSendDoesNotCount() async throws {
        let session = await Session(
            world(
                agents: [main("acme-main", in: "wS", "working")], failures: ["enqueue": "refused"]))

        _ = try? await session.model.send("Fix the bug", to: Target(session.workspace("wS")))

        #expect(session.model.targetState(for: try session.workspace("wS")) == .agent(.working, workingOnOurRequest: false))
    }
}

@MainActor
@Suite("Resend from the history")
struct ResendTests {
    @Test("a resend goes back to the original tab with the same /clear choice and the screenshots already stored")
    func resendToTab() async throws {
        let session = await Session(world(agents: [tabClaude("idle")]))
        try await session.model.send(
            "Make it bigger", images: [Data([1])], to: Target(try session.workspace("wS"), tab: try session.tab("wS:t2")),
            clearingContext: true)
        let entry = try #require(session.model.history.entries.first)

        await session.model.resend(entry)

        let sizes = await session.mac.prompts.map(\.utf8.count)
        #expect(
            await session.mac.commands.filter { $0.contains("--pane") || $0.hasPrefix("attach") } == [
                "attach jpg", "enqueue --workspace wS --pane wS:p9 --bytes \(sizes[0])",
                "enqueue --workspace wS --pane wS:p9 --bytes \(sizes[1])",
            ])
        #expect(session.model.history.entries.count == 2)
        #expect(session.model.history.entries.first?.attachments == entry.attachments)
    }

    @Test("a resend to a vanished tab does not go out and says so")
    func resendToMissingTab() async throws {
        let session = await Session(world(agents: [tabClaude("idle")]))
        try await session.model.send("Make it bigger", to: Target(try session.workspace("wS"), tab: try session.tab("wS:t2")))
        let entry = try #require(session.model.history.entries.first)
        await session.mac.update { $0.tabs?.removeAll { $0.id == "wS:t2" } }

        await session.model.resend(entry)

        #expect(session.model.notice?.title == "Acme — login-2fa no longer exists")
        #expect(session.model.notice?.detail == "Copy the text from the history to send it elsewhere.")
        #expect(session.model.history.entries.count == 1)
    }

    @Test("a resend without loaded workspaces asks to wait for the Mac")
    func resendWhileUnreachable() async throws {
        var scenario = world()
        scenario.unreachable = "timed out"
        scenario.history = [
            SentRequest(
                id: UUID(), text: "Request", workspaceId: "wS", workspaceLabel: "Acme", createdAt: .now, status: .sent)
        ]
        let session = await Session(scenario)
        let entry = try #require(session.model.history.entries.first)

        await session.model.resend(entry)

        #expect(session.model.notice?.title == "Mac unreachable")
        #expect(session.model.notice?.detail == "Resend the request once the workspaces have loaded.")
    }
}

@MainActor
@Suite("Connection to the Mac")
struct ConnectionTests {
    @Test("a Mac unreachable before the first list is announced with the detail")
    func unreachableFirst() async {
        var scenario = world()
        scenario.unreachable = "192.168.1.20: timed out"
        let session = await Session(scenario)

        #expect(session.model.connection == .unreachable("Mac unreachable (192.168.1.20: timed out)"))
        #expect(session.model.workspaces.isEmpty)
    }

    @Test("once a list arrived, an unreachable Mac keeps the list and the target")
    func unreachableLater() async throws {
        let session = await Session(world())
        session.model.select(try session.workspace("wM"))
        await session.mac.update { $0.unreachable = "timed out" }

        await session.model.refresh()

        #expect(session.model.workspaces.count == 3)
        #expect(session.model.selectedTarget?.workspace.id == "wM")
        if case .unreachable = session.model.connection {
        } else {
            Issue.record("connection \(session.model.connection) instead of unreachable")
        }
    }

    @Test("a link gone stale in the background is redialed: the refresh stays online")
    func staleLinkRefresh() async throws {
        let session = await Session(world())
        await session.mac.goStale(failingAt: "workspace.list")

        await session.model.refresh()

        #expect(session.model.connection == .online)
    }

    @Test("a link gone stale in the background is redialed: the tapped answer loads in full")
    func staleLinkAnswer() async throws {
        var scenario = world()
        scenario.answers = ["job-1": "Fixed the login\nThe session cookie was not renewed."]
        let session = await Session(scenario)
        await session.mac.goStale(failingAt: "read-answer")
        let notification = try #require(
            AnswerNotification(userInfo: [
                "kind": "answer", "job_id": "job-1", "workspace_id": "wS",
                "aps": ["alert": ["body": "Fixed the login"]],
            ]))

        await session.model.open(notification)

        #expect(session.model.presentedAnswer?.failure == nil)
        #expect(session.model.presentedAnswer?.answer.body == "The session cookie was not renewed.")
    }

    @Test("a link gone stale in the background is redialed: the send goes through, once")
    func staleLinkSend() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        while case .changesPending = session.model.lexiconBackup { await Task.yield() }
        await session.mac.goStale()

        try await session.model.send("Fix the bug", to: Target(session.workspace("wS")))

        #expect(session.model.notice?.kind == .sent)
        #expect(await session.mac.prompts.count == 1)
    }

    @Test("a connection lost once the Mac has the request never sends it a second time")
    func connectionLostAfterEnqueue() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        await session.mac.hold("enqueue:done")
        let acme = try session.workspace("wS")
        let sending = Task { try await session.model.send("Fix the bug", to: Target(acme)) }
        while !(await session.mac.isWaiting(at: "enqueue:done")) { await Task.yield() }
        await session.mac.goStale(failingAt: "enqueue:done")
        await session.mac.release("enqueue:done")

        _ = try? await sending.value

        #expect(await session.mac.prompts.count == 1)
    }

    @Test("a Mac forgotten while the app is still dialing it stays forgotten once it answers")
    func forgottenWhileDialing() async throws {
        let suite = "heraldr-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dialing = DialingMac()
        let model = AppModel(
            environment: .fake(
                world(), suiteName: suite,
                connect: { mac in
                    MacLink(mac: mac, deviceKey: DeviceKey(privateKey: .init()), defaults: defaults) { mac, _ in
                        await dialing.answer(from: mac.addresses[1])
                    }
                }))
        let refreshing = Task { await model.refresh() }
        await eventually("the Mac is dialed") { await dialing.isDialed }

        await model.forgetMac()
        await dialing.pickUp()
        await refreshing.value

        #expect(PairedMacStore.load(from: defaults) == nil)
        #expect(model.mac == nil)
        #expect(await dialing.connection.closed)
    }

    @Test("on a question tap, its workspace becomes the target; without an opened link, the card offers it")
    func questionTap() async throws {
        let session = await Session(world())
        let question = try #require(
            QuestionNotification(userInfo: [
                "workspace_id": "wM", "agent": "na-ve-search-main", "session_url": "https://claude.ai/code/session_01",
            ]))

        await session.model.open(question)

        #expect(session.model.selectedTarget?.workspace.id == "wM")
        #expect(session.model.unopenedQuestion == question)
    }
}

@MainActor
@Suite("Corrections learned from a dictation")
struct LearningFromSendTests {
    private func dictated(_ text: String) -> ComposeView.Origin {
        .dictated(DictatedText(.cleaned(text, raw: text)))
    }

    @Test("a replacement undone in the preview is forgotten once, and never learned in reverse, when the first send fails")
    func undoneReplacementAcrossARetry() async throws {
        var scenario = world(agents: [main("acme-main", in: "wS", "idle")], failures: ["enqueue": "1:disk full"])
        var lexicon = DictationLexicon()
        lexicon.define("GitHub", heard: ["guithub"], at: Date(timeIntervalSince1970: 1_760_000_000))
        scenario.lexicon = lexicon
        let session = await Session(scenario)
        let origin = dictated("Open GitHub tomorrow")
        let acme = try Target(session.workspace("wS"))

        await #expect(throws: (any Error).self) {
            try await session.model.send("Open guithub tomorrow", origin: origin, to: acme)
        }
        #expect(session.model.lexicon == lexicon)
        await session.mac.update { $0.failures = [:] }
        try await session.model.send("Open guithub tomorrow", origin: origin, to: acme)

        #expect(session.model.lexicon.terms.map(\.text) == ["GitHub"])
        #expect(session.model.lexicon.terms.first?.variants.isEmpty == true)
    }

    @Test("a correction sent on the second attempt counts once")
    func correctionCountedOnce() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")], failures: ["enqueue": "1:disk full"]))
        let origin = dictated("Then on push the branch today")
        let acme = try Target(session.workspace("wS"))

        await #expect(throws: (any Error).self) {
            try await session.model.send("Then git push the branch today", origin: origin, to: acme)
        }
        await session.mac.update { $0.failures = [:] }
        try await session.model.send("Then git push the branch today", origin: origin, to: acme)

        #expect(session.model.lexicon.terms.first?.text == "git push")
        #expect(session.model.lexicon.terms.first?.variants.first?.count == 1)
    }

    @Test("a correction is kept as soon as the Mac accepts the send, without waiting for the next refresh")
    func correctionKeptBeforeTheRefresh() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        let acme = try Target(session.workspace("wS"))
        let origin = dictated("Then on push the branch today")
        await session.mac.hold("workspace.list")

        let sending = Task { try await session.model.send("Then git push the branch today", origin: origin, to: acme) }
        while !(await session.mac.isWaiting(at: "workspace.list")) { await Task.yield() }

        #expect(session.model.lexicon.terms.map(\.text) == ["git push"])
        await session.mac.release("workspace.list")
        try await sending.value
    }
}

@MainActor
@Suite("Answer chosen in a question notification")
struct NotificationAnswerTests {
    private static let questionId = "685f9aaf7c411d69"

    private func waitingAcme(question: String = questionId, status: String = "blocked") -> FakeMacScenario {
        var acme = main("acme-main", in: "wS", status)
        acme.question = FakeMacScenario.Question(id: question, options: [1, 2])
        return world(agents: [acme])
    }

    private func notification() throws -> (QuestionNotification, QuestionReply.Option) {
        let question = try #require(
            QuestionNotification(userInfo: [
                "workspace_id": "wS", "agent": "acme-main", "pane_id": "wS:p1", "question_id": Self.questionId,
                "options": [["number": 1, "label": "Postgres"], ["number": 2, "label": "SQLite"]],
            ]))
        return (question, try #require(question.reply?.options.last))
    }

    @Test("the option is typed on the Mac while Claude still waits on the same question")
    func answered() async throws {
        let session = await Session(waitingAcme())
        let (question, sqlite) = try notification()

        await session.model.answer(question, with: sqlite)

        #expect(await session.mac.replies == ["wS:p1 2"])
        #expect(session.model.notice?.kind == .sent)
        #expect(session.model.notice?.title == "Answer sent to acme-main")
        #expect(session.model.notice?.detail == "SQLite")
        #expect(session.model.agents.first?.agentStatus == .working)
    }

    @Test("a question that changed on the Mac is never answered, and the refusal is announced")
    func changedQuestion() async throws {
        let session = await Session(waitingAcme(question: "0000000000000000"))
        let (question, sqlite) = try notification()

        await session.model.answer(question, with: sqlite)

        #expect(await session.mac.replies.isEmpty)
        #expect(session.model.notice?.kind == .failed)
        #expect(session.model.notice?.title == "Answer not sent to acme-main")
        #expect(session.model.notice?.detail == "The question on the Mac changed: SQLite was not typed.")
    }

    @Test("once Claude moved on, the answer is refused")
    func noLongerWaiting() async throws {
        let session = await Session(waitingAcme(status: "working"))
        let (question, sqlite) = try notification()

        await session.model.answer(question, with: sqlite)

        #expect(await session.mac.replies.isEmpty)
        #expect(session.model.notice?.detail == "Claude is no longer waiting for this answer: SQLite was not typed.")
    }

    @Test("an unreachable Mac is announced with the option that was not sent")
    func unreachable() async throws {
        let session = await Session(waitingAcme())
        await session.mac.update { $0.unreachable = "timed out" }
        let (question, sqlite) = try notification()

        await session.model.answer(question, with: sqlite)

        #expect(session.model.notice?.kind == .failed)
        #expect(session.model.notice?.detail == "SQLite: Mac unreachable (timed out)")
    }
}

@MainActor
@Suite("Starting the -main of a workspace from the grid")
struct StartMainTests {
    @Test("without a -main: the Mac starts Claude in the first tab under the agent name, nothing goes to the history")
    func startsMissingMain() async throws {
        let session = await Session(world())
        let acme = try session.workspace("wS")
        #expect(session.model.targetState(for: acme) == .missing)

        await session.model.startMain(of: acme)

        #expect(await session.mac.commands.filter { $0.hasSuffix("--start") } == ["enqueue --workspace wS --label Acme --start"])
        #expect(await session.mac.prompts.isEmpty)
        #expect(session.model.notice?.kind == .sent)
        #expect(session.model.notice?.title == "Starting Claude in Acme")
        #expect(session.model.notice?.detail == "The Mac starts Claude in the first tab, named acme-main.")
        #expect(session.model.targetState(for: acme) == .agent(.idle, workingOnOurRequest: false))
        #expect(session.model.history.entries.isEmpty)
    }

    @Test("while Claude starts, the target says so and a send queues behind the start")
    func sendDuringStart() async throws {
        let session = await Session(
            world(jobs: [.init(id: "20261012120000-000000000001-aa", workspaceId: "wS", agent: "acme-main", state: "queued", kind: "start")]))
        let acme = try session.workspace("wS")
        #expect(session.model.targetState(for: acme) == .starting)

        try await session.model.send("Fix the bug", to: Target(acme))

        #expect(session.model.notice?.kind == .queued)
        #expect(session.model.notice?.title == "Queued for Acme")
        #expect(session.model.notice?.detail == "The request goes out as soon as Claude has started.")
        #expect(session.model.targetState(for: acme) == .sending)
    }

    @Test("several -main, none named after the label: the Mac refuses the start and the app says so")
    func refusedWithSeveralMains() async throws {
        let session = await Session(
            world(agents: [main("w---acme-main", in: "wS", "idle"), main("acme_api-main", in: "wS", "idle")]))

        await session.model.startMain(of: try session.workspace("wS"))

        #expect(session.model.notice?.kind == .failed)
        #expect(session.model.notice?.title == "Claude not started in Acme")
        #expect(
            session.model.notice?.detail == "Command refused by the Mac (2): several -main agents in wS: w---acme-main acme_api-main")
        #expect(await session.mac.scenario.jobs?.isEmpty ?? true)
    }

    @Test("a Claude that does not come up on the Mac is announced with the herdr reason")
    func herdrStartFails() async throws {
        var scenario = world()
        scenario.startFailure = "agent start: pane_not_ready"
        let session = await Session(scenario)

        await session.model.startMain(of: try session.workspace("wS"))

        #expect(session.model.notice?.kind == .failed)
        #expect(session.model.notice?.title == "Claude not started in Acme")
        #expect(session.model.notice?.detail == "agent start: pane_not_ready")
        #expect(session.model.targetState(for: try session.workspace("wS")) == .missing)
    }

    @Test("a start seen failed by another refresh before the Mac returned its id is still announced")
    func failureSeenBeforeJobId() async throws {
        var scenario = world()
        scenario.startFailure = "agent start: pane_not_ready"
        let session = await Session(scenario)
        await session.mac.hold("start:done")
        let acme = try session.workspace("wS")
        let starting = Task { await session.model.startMain(of: acme) }
        while !(await session.mac.isWaiting(at: "start:done")) { await Task.yield() }
        await session.model.refresh()
        await session.mac.release("start:done")

        await starting.value

        #expect(session.model.notice?.title == "Claude not started in Acme")
        #expect(session.model.notice?.detail == "agent start: pane_not_ready")
        session.model.notice = nil
        await session.model.refresh()
        #expect(session.model.notice == nil)
    }

    @Test("a start that fails while the Mac has not yet returned its id is announced only once")
    func failureAnnouncedOnceBeforeJobId() async throws {
        let session = await Session(
            world(jobs: [.init(id: "20261012120000-000000000001-aa", workspaceId: "wS", agent: "acme-main", state: "queued")]))
        await session.mac.hold("start:done")
        let acme = try session.workspace("wS")
        let starting = Task { await session.model.startMain(of: acme) }
        while !(await session.mac.isWaiting(at: "start:done")) { await Task.yield() }
        await session.model.refresh()
        let start = try #require(await session.mac.scenario.jobs?.last)
        await session.mac.setJob(start.id, state: "failed", error: "agent start: pane_not_ready")
        await session.model.refresh()
        #expect(session.model.notice?.title == "Claude not started in Acme")
        session.model.notice = nil
        await session.mac.release("start:done")

        await starting.value

        #expect(session.model.notice == nil)
    }
}

@MainActor
@Suite("Queue script used on the Mac")
struct QueueScriptOnMacTests {
    @Test("a Mac with a herdr-dispatch as recent as the app's copy keeps its own, and Claude answers through it")
    func macScriptKept() async throws {
        var scenario = world(agents: [main("acme-main", in: "wS", "idle")])
        scenario.macDispatchVersion = "herdr-dispatch 99.0.0\njob-format 9\nprotocol \(QueueScript.bundledVersion.protocolNumber ?? 0)"
        let session = await Session(scenario)

        try await session.model.send("Why is the cache slow?", to: Target(session.workspace("wS")))

        let mac = QueueScript.onMac(at: "/Users/me/dotfiles/bin/herdr-dispatch")
        #expect(await !session.mac.commands.contains("install-dispatch"))
        #expect(await session.mac.queueScripts.allSatisfy { $0 == "mac" })
        #expect(await session.mac.queueScripts.isEmpty == false)
        #expect(await session.mac.prompts.first?.contains("`/bin/bash '/Users/me/dotfiles/bin/herdr-dispatch' answer {{job_id}}`") == true)
        #expect(await session.mac.relay?.dispatcher == "/Users/me/dotfiles/bin/herdr-dispatch")
        #expect(await session.mac.relay?.template == PromptEnvelope.relayTemplate(answeringWith: mac))
    }

    @Test("a script gone from the Mac is looked up again at the next refresh, never used forever")
    func vanishedScript() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))
        await session.mac.update { $0.failures = ["status": "127:herdr-dispatch: No such file or directory"] }
        await session.model.refresh()
        await session.mac.update { $0.failures = nil }

        await session.model.refresh()

        #expect(await session.mac.commands.filter { $0 == "version" }.count == 2)
        #expect(session.model.connection == .online)
    }

    @Test("a Mac without herdr-dispatch gets the app's copy, and Claude answers through the copy")
    func copyInstalled() async throws {
        let session = await Session(world(agents: [main("acme-main", in: "wS", "idle")]))

        try await session.model.send("Why is the cache slow?", to: Target(session.workspace("wS")))

        #expect(await session.mac.commands.filter { $0 == "install-dispatch" }.count == 1)
        #expect(await session.mac.queueScripts.allSatisfy { $0 == "copy" })
        #expect(await session.mac.relay?.template == PromptEnvelope.relayTemplate(answeringWith: .copy))
        #expect(
            await session.mac.prompts.first?.contains("`/bin/bash \"$HOME/.local/state/heraldr/herdr-dispatch\" answer {{job_id}}`") == true)
    }

    @Test("without herdr-dispatch on the Mac and with its copy refused, the send fails with the reason, the screen stays online")
    func noQueueScript() async throws {
        let session = await Session(world(failures: ["install-dispatch": "1:disk full"]))

        await #expect(throws: MacLinkError.self) {
            try await session.model.send("Request", to: Target(try session.workspace("wS")))
        }

        #expect(session.model.connection == .online)
        #expect(
            session.model.history.entries.first?.error
                == "Command refused by the Mac (1): herdr-dispatch missing or too old on the Mac, and its copy could not be installed: disk full")
    }
}
