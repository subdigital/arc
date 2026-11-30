import XCTest

final class LaunchTests: XCTestCase {
    @MainActor
    func testFirstLaunchShowsTheJoinFlow() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Join Your Tracker"].waitForExistence(timeout: 10))
        // The simulator has no iCloud account, so discovery ends with a message and Check Again.
        XCTAssertTrue(app.buttons["checkAgain"].waitForExistence(timeout: 30))
    }
}
