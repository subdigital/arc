import XCTest

final class LaunchTests: XCTestCase {
    @MainActor
    func testFirstLaunchShowsTheJoinFlow() {
        let app = XCUIApplication()
        app.launch()
        let title = app.staticTexts["Join Your Tracker"]
        XCTAssertTrue(
            title.waitForExistence(timeout: 20),
            "Join Your Tracker title never appeared. UI:\n\(app.debugDescription)")
        // The simulator has no iCloud account, so discovery ends with a message and Check Again.
        // Discovery can sit on a progress spinner first, so the wait is generous.
        XCTAssertTrue(
            app.buttons["checkAgain"].waitForExistence(timeout: 60),
            "Check Again never appeared after the title did. UI:\n\(app.debugDescription)")
    }
}
