import XCTest

@MainActor
final class DictationTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testDictateFromHomeAndTheActionButtonKeepingTheOpenDraft() {
        let app = launch("demo")
        pressActionButton()
        waitForDictation(in: app)
        XCTAssertEqual(label(of: "compose.pill", in: app), "~ — main")
        capture("action-button-dictation", in: app)
        app.buttons["Cancel"].tap()

        element("home.voice", in: app).tap()
        waitForDictation(in: app)
        XCTAssertTrue(app.buttons["Cancel"].exists)
        app.buttons["Cancel"].tap()
        waitFor(element("home.voice", in: app))

        element("tile.wS", in: app).tap()
        XCTAssertEqual(label(of: "target.workspace", in: app), "Acme")
        element("home.settings", in: app).tap()
        waitFor(app.navigationBars.firstMatch)
        pressActionButton()
        waitForDictation(in: app)
        XCTAssertEqual(label(of: "compose.pill", in: app), "~ — main")
        app.buttons["Cancel"].tap()
        XCTAssertEqual(label(of: "target.workspace", in: app), "~")

        element("tile.wS", in: app).tap()
        element("home.write", in: app).tap()
        let text = element("compose.text", in: app)
        waitFor(text)
        text.typeText("Fix the invoices export.")
        pressActionButton()
        waitForDictation(in: app)
        XCTAssertEqual(label(of: "compose.pill", in: app), "Acme — main")
        app.buttons["Cancel"].tap()

        XCTAssertEqual(element("compose.text", in: app).value as? String, "Fix the invoices export.")
        XCTAssertTrue(element("compose.target", in: app).label.hasPrefix("Acme — main"))
    }

    func testMicrophoneCutByIOSMovesOnToThePreviewWithWhatWasHeard() {
        let scenario = """
            {"workspaces":[{"id":"wA","number":1,"label":"~"}],
             "agents":[{"name":"home-main","kind":"claude","paneId":"wA:p1","workspaceId":"wA","tabId":"wA:t1","status":"idle"}],
             "dictation":{"heard":"Fix the invoices export","interrupted":true}}
            """
        let app = launch("custom", environment: ["HERALDR_FAKE_MAC": scenario])
        element("home.voice", in: app).tap()

        let text = element("compose.text", in: app)
        waitFor(text, timeout: 30)
        XCTAssertTrue((text.value as? String ?? "").localizedCaseInsensitiveContains("invoices"))
        XCTAssertFalse(app.buttons["Stop dictation"].exists)
        capture("dictation-cut-preview", in: app)
    }

    func testLeavingTheAppWhileTheMicrophoneIsPreparedAbandonsTheDictation() {
        let scenario = """
            {"workspaces":[{"id":"wA","number":1,"label":"~"}],
             "agents":[{"name":"home-main","kind":"claude","paneId":"wA:p1","workspaceId":"wA","tabId":"wA:t1","status":"idle"}],
             "dictation":{"heard":"Fix the invoices export","preparing":true}}
            """
        let app = launch("custom", environment: ["HERALDR_FAKE_MAC": scenario])
        element("home.voice", in: app).tap()
        leaveAndReturnWhilePreparing(in: app)
        waitFor(element("home.write", in: app))
        capture("dictation-abandoned-home", in: app)

        element("home.write", in: app).tap()
        let text = element("compose.text", in: app)
        waitFor(text)
        text.typeText("Fix the invoices export.")
        element("compose.dictate", in: app).tap()
        leaveAndReturnWhilePreparing(in: app)
        waitFor(text)
        XCTAssertEqual(text.value as? String, "Fix the invoices export.")
        capture("dictation-abandoned-preview", in: app)
    }

    private func leaveAndReturnWhilePreparing(in app: XCUIApplication) {
        waitFor(app.buttons["Cancel"])
        XCTAssertFalse(app.buttons["Stop dictation"].isEnabled)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(app.buttons["Cancel"].waitForNonExistence(timeout: 10), "dictation screen still open")
    }

    private func waitForDictation(in app: XCUIApplication) {
        waitFor(app.buttons["Stop dictation"])
    }
}
