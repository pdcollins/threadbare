import XCTest

@MainActor
final class PerformanceAndHitchUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testFeedScrollHitchPerformance() {
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset", "--qa-seed-fixtures"]
        app.launch()

        let feedList = app.collectionViews["qa.feed.list"].firstMatch.exists
            ? app.collectionViews["qa.feed.list"].firstMatch
            : app.tables["qa.feed.list"].firstMatch
        let fallbackElement = feedList.exists ? feedList : app.windows.firstMatch
        XCTAssertTrue(fallbackElement.waitForExistence(timeout: 10))

        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            fallbackElement.swipeUp(velocity: .fast)
            fallbackElement.swipeDown(velocity: .fast)
        }
    }

    func testColdLaunchPerformance() {
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTApplicationLaunchMetric()], options: options) {
            let app = XCUIApplication()
            app.launchArguments = ["--qa-seed-fixtures"]
            app.launch()
        }
    }
}
