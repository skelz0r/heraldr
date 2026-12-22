import XCTest

@MainActor
final class SheetsTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testHistoryThenCopyResendSettingsAndLexicon() {
        let interrupted = "Send interrupted before the Mac replied. The Mac may have received the request: check in Claude before resending it."
        let app = launch("history")
        let history = element("home.history", in: app)
        history.tap()
        waitFor(app.staticTexts["Add a dark mode to the settings screen and check the contrast of the status dots"])
        app.navigationBars["History"].swipeUp()
        XCTAssertTrue(app.staticTexts["2 screenshots attached"].exists)
        XCTAssertTrue(app.staticTexts["Heraldr — harness-qa"].exists)
        capture("history-tasks", in: app)
        app.collectionViews.firstMatch.swipeUp()
        XCTAssertTrue(app.staticTexts["agent acme-main belongs to workspace wM"].exists)
        XCTAssertTrue(app.staticTexts["1 screenshot attached"].exists)
        XCTAssertTrue(app.staticTexts[interrupted].exists)
        capture("history-failures", in: app)

        app.buttons["Questions"].tap()
        waitFor(app.staticTexts["The cache is cleared on every deploy."])
        capture("history-questions", in: app)
        app.staticTexts["How does the thumbnail cache work?"].tap()
        waitFor(app.staticTexts["The thumbnail cache lives in tmp/thumbnails."])
        capture("answer", in: app)
        dismissSheet(in: app, backTo: history)

        history.tap()
        let copy = element("history.copy", in: app)
        waitFor(copy)
        copy.tap()
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 2))
        capture("history-copy", in: app, dark: false)
        element("history.resend", in: app).tap()
        waitFor(notice(containing: "Heraldr", in: app))

        element("home.settings", in: app).tap()
        waitFor(element("settings.lexicon", in: app))
        XCTAssertTrue(app.staticTexts["Installed build"].exists || app.staticTexts["INSTALLED BUILD"].exists)
        capture("settings", in: app)

        element("settings.lexicon", in: app).tap()
        waitFor(app.staticTexts["Acme"])
        XCTAssertTrue(app.staticTexts["ack me, acne"].exists)
        capture("lexicon", in: app)

        element("lexicon.add", in: app).tap()
        waitFor(app.navigationBars["New term"])
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        capture("lexicon-new-term", in: app)
    }

    func testEmptySheetsThenDictationLanguage() {
        let app = launch("demo")
        let history = element("home.history", in: app)
        history.tap()
        waitFor(app.staticTexts["No sends"])
        capture("empty-history", in: app)
        app.buttons["Questions"].tap()
        waitFor(app.staticTexts["No questions"])
        dismissSheet(in: app, backTo: history)

        element("home.settings", in: app).tap()
        let setting = element("settings.dictationLanguage", in: app)
        waitFor(setting)
        XCTAssertTrue(setting.label.contains("Same as iPhone"), setting.label)

        setting.tap()
        let iPhone = element("dictationLanguage.iPhone", in: app)
        waitFor(iPhone)
        XCTAssertTrue(iPhone.isSelected)
        capture("dictation-language", in: app)

        let french = element("dictationLanguage.fr-FR", in: app)
        for _ in 0..<3 where !french.isHittable {
            app.swipeUp()
        }
        french.tap()
        XCTAssertTrue(french.isSelected)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        waitFor(setting)
        XCTAssertTrue(setting.label.contains("French (France)"), setting.label)

        element("settings.lexicon", in: app).tap()
        waitFor(app.staticTexts["No terms"])
        capture("empty-lexicon", in: app)
    }

    func testUnreadableLexiconBackupIsAnnouncedInSettings() {
        let app = launch("unreadable-lexicon-backup")
        waitFor(element("tile.wH", in: app))
        element("home.settings", in: app).tap()
        element("settings.lexicon", in: app).tap()
        waitFor(app.staticTexts["No terms"])

        waitFor(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "cannot be read: it is left as is")).firstMatch)
        capture("lexicon-unreadable-backup", in: app)
    }

    func testPairingIgnoresTheActionButton() {
        let app = launch("unpaired")
        let paste = element("pairing.paste", in: app)
        waitFor(paste)
        XCTAssertTrue(app.staticTexts["Camera unavailable: paste the code instead"].exists)
        capture("pairing", in: app)

        pressActionButton()
        XCTAssertFalse(app.buttons["Stop dictation"].waitForExistence(timeout: 3))
        XCTAssertTrue(paste.exists)
    }
}
