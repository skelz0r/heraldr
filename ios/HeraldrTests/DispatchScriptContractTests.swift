import Foundation
import Testing

@testable import Heraldr

@Suite("Contract between the app and herdr-dispatch")
struct DispatchScriptContractTests {
    @Test("herdr-dispatch status lines become the sends shown by the app")
    func statusLines() {
        let jobs = DispatchJob.parse(
            statusOutput: """
                20261010120000-41-ab12cd34\tw1\thome-main\tqueued\t
                20261010120100-42-ef56ab78\tw5\tnaive-search-main\tfailed\tagent naive-search-main belongs to workspace w9

                """)

        #expect(
            jobs == [
                DispatchJob(id: "20261010120000-41-ab12cd34", workspaceId: "w1", agent: "home-main", state: .queued, error: nil),
                DispatchJob(
                    id: "20261010120100-42-ef56ab78", workspaceId: "w5", agent: "naive-search-main", state: .failed,
                    error: "agent naive-search-main belongs to workspace w9"),
            ])
        #expect(jobs.map(\.isPending) == [true, false])
    }

    @Test("a send the -main answered is flagged by status, an older script without that column stays readable")
    func answeredColumn() {
        let jobs = DispatchJob.parse(statusOutput: "a\tw1\thome-main\tsent\t\tanswered\nb\tw1\thome-main\tsent\t\t\nc\tw1\thome-main\tsent\t\n")

        #expect(jobs.map(\.answered) == [true, false, false])
    }

    @Test("a start from the grid is told apart from a send, an older script without that column only lists sends")
    func kindColumn() {
        let jobs = DispatchJob.parse(
            statusOutput: "a\tw1\thome-main\tqueued\t\t\tstart\nb\tw1\thome-main\tqueued\t\t\tsend\nc\tw1\thome-main\tsent\t\t\n")

        #expect(jobs.map(\.kind) == [.start, .send, .send])
    }

    @Test("read-answer output gives the summary, then the full answer in markdown")
    func readAnswer() throws {
        let answer = try #require(Answer(scriptOutput: "The cache is cleared on every deploy.\n\n## Details\n\nThe `purge` job runs after `deploy`.\n"))

        #expect(answer.summary == "The cache is cleared on every deploy.")
        #expect(answer.body == "## Details\n\nThe `purge` job runs after `deploy`.")
        #expect(Answer(scriptOutput: "\nno summary") == nil)
    }

    @Test("an unknown state from a newer script is ignored without hiding the other sends")
    func unknownState() {
        let jobs = DispatchJob.parse(statusOutput: "a\tw1\thome-main\tcancelled\t\nb\tw1\thome-main\tsending\t\n")

        #expect(jobs.map(\.id) == ["b"])
    }

    @Test("without a script installed on the Mac, no send is listed")
    func noScript() {
        #expect(DispatchJob.parse(statusOutput: "").isEmpty)
    }

    @Test("a job of another sender on the Mac, neither to a -main nor to a pane, is not listed by the app")
    func foreignJobs() {
        let jobs = DispatchJob.parse(
            statusOutput: "a\tw1\tci-fix-navette\tqueued\t\t\tsend\nb\tw1\thome-main\tqueued\t\t\tsend\nc\tw1\tw1:p3\tsent\t\t\tsend\n")

        #expect(jobs.map(\.id) == ["b", "c"])
    }

    @Test("the Home relay wraps the request exactly as the app does for a project")
    func relayEnvelopeMatchesApp() {
        let project = Workspace(id: "w5", number: 5, label: "Naïve search")

        for script in [QueueScript.copy, .onMac(at: "/Users/me/dotfiles/bin/herdr-dispatch")] {
            let relayed = PromptEnvelope.relayTemplate(answeringWith: script)
                .replacingOccurrences(of: PromptEnvelope.requestPlaceholder, with: "Add a subtitle")
            #expect(PromptEnvelope.wrap("Add a subtitle", for: project, answeringWith: script) == relayed)
        }
    }

    @Test("Home and a project hand the answer to a simple question back through the herdr-dispatch the app sends with")
    func answerCommand() {
        let home = Workspace(id: "wA", number: 1, label: "Home")
        let project = Workspace(id: "w5", number: 5, label: "Naïve search")
        let mac = QueueScript.onMac(at: "/Users/me/dotfiles/bin/herdr-dispatch")

        for workspace in [home, project] {
            #expect(
                PromptEnvelope.wrap("x", for: workspace, answeringWith: mac)
                    .contains("`/bin/bash '/Users/me/dotfiles/bin/herdr-dispatch' answer \(PromptEnvelope.jobIdPlaceholder)`"))
            #expect(
                PromptEnvelope.wrap("x", for: workspace, answeringWith: .copy)
                    .contains("`/bin/bash \"$HOME/.local/state/heraldr/herdr-dispatch\" answer \(PromptEnvelope.jobIdPlaceholder)`"))
        }
        #expect(!PromptEnvelope.forTab("x").contains("answer"))
    }

    @Test("Home, whatever its label, gets the instructions to relay to the project; a project never gets them")
    func homeEnvelope() {
        let home = Workspace(id: "wA", number: 1, label: "Home")
        let project = Workspace(id: "w5", number: 5, label: "Naïve search")

        #expect(PromptEnvelope.wrap("x", for: home, answeringWith: .copy).contains("heraldr.sh\" relay"))
        #expect(!PromptEnvelope.wrap("x", for: project, answeringWith: .copy).contains("relay"))
    }

    @Test("a send to a tab warns about possible dictation, without instructions or /start")
    func tabEnvelope() {
        #expect(
            PromptEnvelope.forTab("  The button is too small\n") == """
                Request sent from the iPhone (may come from voice dictation: watch for transcription errors).

                The button is too small
                """)
    }

    @Test("attached screenshots are cited by their path on the Mac, after the text, to a main as to a tab")
    func attachmentsCitedByPath() {
        let project = Workspace(id: "w5", number: 5, label: "Naïve search")
        let paths = ["/Users/me/.local/state/heraldr/attachments/a.jpg", "/Users/me/.local/state/heraldr/attachments/b.jpg"]
        let cited = """
            The button overflows

            Attached screenshots, read them with Read:
            - /Users/me/.local/state/heraldr/attachments/a.jpg
            - /Users/me/.local/state/heraldr/attachments/b.jpg
            """

        #expect(
            PromptEnvelope.wrap("The button overflows\n", attachments: paths, for: project, answeringWith: .copy)
                == PromptEnvelope.wrap(cited, for: project, answeringWith: .copy))
        #expect(PromptEnvelope.forTab("The button overflows", attachments: paths).hasSuffix(cited))
    }

    @Test("Home relays the paths of attached screenshots with the request")
    func homeRelaysAttachments() {
        let home = Workspace(id: "wA", number: 1, label: "Home")
        let prompt = PromptEnvelope.wrap("x", attachments: ["/tmp/a.jpg"], for: home, answeringWith: .copy)

        #expect(prompt.contains("- /tmp/a.jpg"))
        #expect(prompt.contains("followed by the paths of the attached screenshots"))
    }
}

@Suite("Choice between the herdr-dispatch of the Mac and the app's copy")
struct QueueScriptChoiceTests {
    let bundled = HerdrDispatchVersion(version: [1, 1, 0], protocolNumber: 1)
    let macPath = "/Users/me/dotfiles/bin/herdr-dispatch"

    func choice(_ versionOutput: String?, at path: String? = nil) -> QueueScript {
        QueueScript.choose(
            macPath: versionOutput == nil ? nil : path ?? macPath, macVersion: versionOutput.flatMap(HerdrDispatchVersion.init(versionOutput:)),
            bundled: bundled)
    }

    @Test("the Mac's script speaking the same protocol, as recent or newer than the copy, is used")
    func macScriptUsed() {
        #expect(choice("herdr-dispatch 1.1.0\njob-format 2\nprotocol 1\n") == .onMac(at: macPath))
        #expect(choice("herdr-dispatch 1.10.0\njob-format 3\nprotocol 1\nsomething new\n") == .onMac(at: macPath))
    }

    @Test("an older Mac script, another protocol, an unreadable version or no script at all: the copy is used")
    func copyUsed() {
        #expect(choice("herdr-dispatch 1.0.9\njob-format 2\nprotocol 1\n") == .copy)
        #expect(choice("herdr-dispatch 2.0.0\njob-format 3\nprotocol 2\n") == .copy)
        #expect(choice("herdr-dispatch 9.0.0\njob-format 1\n") == .copy)
        #expect(choice("command not found") == .copy)
        #expect(choice(nil) == .copy)
    }

    @Test("a Mac script found as a shell function or through a relative PATH entry is not reusable: the copy is used")
    func relativeScriptPath() {
        let current = "herdr-dispatch 1.1.0\njob-format 2\nprotocol 1\n"

        #expect(choice(current, at: "herdr-dispatch") == .copy)
        #expect(choice(current, at: "bin/herdr-dispatch") == .copy)
    }

    @Test("the copy embedded in the app declares its version and protocol")
    func bundledVersion() {
        #expect(QueueScript.bundledVersion.protocolNumber != nil)
    }
}
