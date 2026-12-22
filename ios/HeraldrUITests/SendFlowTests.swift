import XCTest

@MainActor
final class SendFlowTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testWriteAndSendToTheMainThenQueueBehindABusyAgent() {
        let app = launch("demo")
        element("tile.wM", in: app).tap()
        element("home.write", in: app).tap()
        let text = element("compose.text", in: app)
        waitFor(text)
        XCTAssertEqual(element("compose.target", in: app).label.hasPrefix("Naïve search — main"), true)
        XCTAssertEqual(label(of: "compose.state", in: app), "Ready. A send clears its context, then hands over the request.")
        XCTAssertFalse(element("compose.send", in: app).isEnabled)
        XCTAssertFalse(element("compose.clear", in: app).exists)
        capture("empty-preview", in: app)

        text.typeText("Add typo tolerance to the search")
        XCTAssertTrue(element("compose.send", in: app).isEnabled)
        XCTAssertTrue(app.staticTexts["Written"].exists)
        capture("written-preview", in: app)

        element("compose.send", in: app).tap()
        let sent = notice(containing: "Sent to Naïve search", in: app)
        waitFor(sent)
        XCTAssertTrue(sent.label.contains("The Mac clears Claude's context, then hands it the request."))
        XCTAssertEqual(label(of: "target.state", in: app), "Working on your request")
        capture("sent-notice", in: app)

        element("tile.wH", in: app).tap()
        element("home.write", in: app).tap()
        element("compose.text", in: app).typeText("And add a test")
        XCTAssertEqual(label(of: "compose.state", in: app), "Working. A new send will wait until it finishes its work.")
        element("compose.send", in: app).tap()
        let queued = notice(containing: "Queued for Heraldr", in: app)
        waitFor(queued)
        XCTAssertTrue(queued.label.contains("Claude is busy: the request goes out as soon as it is done."))
        capture("queued-notice", in: app)
    }

    func testChangeTargetInThePreviewThenSendToATabWithClear() {
        let app = launch("demo")
        waitFor(element("tile.wH", in: app))
        element("home.write", in: app).tap()
        element("compose.target", in: app).tap()
        waitFor(element("picker.wH:t2", in: app))
        capture("change-target", in: app)
        element("picker.wH:t2", in: app).tap()

        XCTAssertTrue(element("compose.target", in: app).label.hasPrefix("Heraldr — harness-qa"))
        waitFor(element("compose.clear", in: app))
        XCTAssertEqual(label(of: "compose.state", in: app), "Ready. A send hands over the request as is, keeping its context.")
        element("compose.clear", in: app).tap()
        XCTAssertEqual(label(of: "compose.state", in: app), "Ready. A send clears its context, then hands over the request.")
        element("compose.text", in: app).typeText("Start over")
        capture("tab-clear-preview", in: app)

        element("compose.send", in: app).tap()
        let sent = notice(containing: "Sent to Heraldr — harness-qa", in: app)
        waitFor(sent)
        XCTAssertTrue(sent.label.contains("The Mac clears Claude's context, then hands it the request."))
    }

    func testRefusedSendStaysOnScreen() {
        let scenario = """
            {"workspaces":[{"id":"wA","number":1,"label":"~"}],
             "agents":[{"name":"home-main","kind":"claude","paneId":"wA:p1","workspaceId":"wA","tabId":"wA:t1","status":"idle"}],
             "failures":{"enqueue":"2:empty prompt"}}
            """
        let app = launch("custom", environment: ["HERALDR_FAKE_MAC": scenario])
        element("home.write", in: app).tap()
        element("compose.text", in: app).typeText("Request")
        element("compose.send", in: app).tap()

        XCTAssertEqual(label(of: "compose.error", in: app), "Command refused by the Mac (2): empty prompt")
        XCTAssertTrue(element("compose.text", in: app).exists)
        capture("failed-preview", in: app)
    }

    func testLostReplyWarnsInThePreviewThenInTheHistory() {
        let scenario = """
            {"workspaces":[{"id":"wA","number":1,"label":"~"}],
             "agents":[{"name":"home-main","kind":"claude","paneId":"wA:p1","workspaceId":"wA","tabId":"wA:t1","status":"idle"}],
             "connectionLostAt":"enqueue:done"}
            """
        let warning = "Connection to the Mac lost. The Mac may have received the request: check in Claude before resending it."
        let app = launch("custom", environment: ["HERALDR_FAKE_MAC": scenario])
        element("home.write", in: app).tap()
        element("compose.text", in: app).typeText("Request")
        element("compose.send", in: app).tap()

        XCTAssertEqual(label(of: "compose.error", in: app), warning)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        capture("unconfirmed-preview", in: app)

        element("compose.close", in: app).tap()
        element("home.history", in: app).tap()
        waitFor(app.staticTexts[warning])
        XCTAssertTrue(app.descendants(matching: .any)["Not confirmed"].exists)
        capture("unconfirmed-history", in: app)
    }
}
