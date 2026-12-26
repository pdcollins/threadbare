import XCTest

@MainActor
final class ThreadbareQAUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset", "--qa-seed-fixtures"] + extraArguments
        app.launch()
        return app
    }

    func testFeedFiltersAndSettingsNavigation() {
        let app = launchApp()

        let flagshipRow = app.descendants(matching: .any)["qa.feed.row.900101"].firstMatch
        XCTAssertTrue(flagshipRow.waitForExistence(timeout: 10), "Seeded flagship story should appear in feed")

        let offlineTab = app.buttons["qa.feed.filter.offline"]
        XCTAssertTrue(offlineTab.waitForExistence(timeout: 5))
        offlineTab.tap()
        XCTAssertTrue(flagshipRow.waitForExistence(timeout: 5))

        let bookmarkedTab = app.buttons["qa.feed.filter.bookmarked"]
        bookmarkedTab.tap()
        XCTAssertTrue(flagshipRow.waitForExistence(timeout: 5))

        let allTab = app.buttons["qa.feed.filter.all"]
        allTab.tap()

        let settingsButton = app.buttons["qa.toolbar.settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.tap()

        let settingsDone = app.buttons["qa.settings.done"]
        XCTAssertTrue(settingsDone.waitForExistence(timeout: 5))
        settingsDone.tap()
        XCTAssertTrue(flagshipRow.waitForExistence(timeout: 5))
    }

    func testArticleReaderModeSwitchCommentsAndAudioPlayer() {
        let app = launchApp()

        let flagshipRow = app.descendants(matching: .any)["qa.feed.row.900101"].firstMatch
        XCTAssertTrue(flagshipRow.waitForExistence(timeout: 10))
        flagshipRow.tap()

        let modePicker = app.segmentedControls["qa.reader.modePicker"]
        XCTAssertTrue(modePicker.waitForExistence(timeout: 8), "Reader/Web segmented picker should appear")
        modePicker.buttons["Web"].tap()
        modePicker.buttons["Reader"].tap()

        let commentsButton = app.buttons["qa.article.toolbar.comments"]
        XCTAssertTrue(commentsButton.waitForExistence(timeout: 5))
        commentsButton.tap()

        let closeComments = app.buttons["qa.comments.close"]
        XCTAssertTrue(closeComments.waitForExistence(timeout: 6), "Comments drawer should open")
        let filterField = app.textFields["qa.comments.filterField"]
        XCTAssertTrue(filterField.waitForExistence(timeout: 4))
        filterField.tap()
        filterField.typeText("WAL")
        closeComments.tap()

        let listenButton = app.buttons["qa.article.toolbar.listen"]
        XCTAssertTrue(listenButton.waitForExistence(timeout: 5))
        listenButton.tap()

        let listenNowItem = app.buttons["Listen Now"]
        XCTAssertTrue(listenNowItem.waitForExistence(timeout: 5))
        listenNowItem.tap()

        let closeAudio = app.buttons["qa.audio.close"]
        XCTAssertTrue(closeAudio.waitForExistence(timeout: 8), "Audio mini-player should appear")
        closeAudio.tap()
    }

    func testOfflineModeBannerAndSwitchToOfflineFilter() {
        let app = launchApp(extraArguments: ["--qa-offline"])

        let showOfflineButton = app.buttons["qa.banner.offline.showOffline"]
        XCTAssertTrue(showOfflineButton.waitForExistence(timeout: 10), "Offline banner should show 'Show Offline' CTA")
        showOfflineButton.tap()

        let flagshipRow = app.descendants(matching: .any)["qa.feed.row.900101"].firstMatch
        XCTAssertTrue(flagshipRow.waitForExistence(timeout: 5), "Cached story should remain visible in Offline filter")
    }

    func testFlightPackBannerOverlayAndCancel() {
        let app = launchApp(extraArguments: ["--qa-flight-pack-banner"])

        let cancelBannerButton = app.buttons["qa.banner.flightPack.cancel"]
        XCTAssertTrue(cancelBannerButton.waitForExistence(timeout: 10), "Flight Pack progress banner should appear")
        cancelBannerButton.tap()
        XCTAssertFalse(cancelBannerButton.waitForExistence(timeout: 2), "Cancelling should dismiss Flight Pack banner")
    }

    func testDeepLinkOpensTargetStory() {
        let app = launchApp(extraArguments: ["--qa-open-url", "threadbare://story/900101"])

        let commentsButton = app.buttons["qa.article.toolbar.comments"]
        XCTAssertTrue(commentsButton.waitForExistence(timeout: 10), "Deep link should open flagship story directly")
    }
}
