import XCTest

/// Runs against the seeded demo tracker (`-ArcDemoTracker`, Debug builds only).
final class TrackerTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-ArcDemoTracker"]
        app.launch()
    }

    private func snapshot(_ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["ARC_UI_SNAPSHOT_DIR"] else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name).png")
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }

    @MainActor
    func testOpeningATicketShowsItsDetail() {
        let row = app.buttons["ticket.ARC-2"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        snapshot("list")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["detail.title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["detail.status"].exists)
        snapshot("detail")
        app.swipeUp()
        snapshot("detail-bottom")
    }

    /// An unfolded iPhone Duo (or an iPad) keeps the list beside the open ticket.
    @MainActor
    func testRegularWidthShowsTheListBesideTheTicket() throws {
        try XCTSkipUnless(
            app.windows.firstMatch.horizontalSizeClass == .regular,
            "Needs regular width: an unfolded iPhone Duo or an iPad.")
        let row = app.buttons["ticket.ARC-2"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["detail.empty"].exists)
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["detail.title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["ARC-2"].exists)
        let other = app.buttons["ticket.ARC-3"]
        XCTAssertTrue(other.isHittable)
        snapshot("side-by-side")
        other.tap()
        XCTAssertTrue(app.navigationBars["ARC-3"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["ARC-2"].exists)
    }

    @MainActor
    func testSidebarSwitchesToAProject() {
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        // A closed iPhone Duo puts the back button in a toolbar on the side, not in the navigation bar.
        let back = app.buttons["BackButton"]
        (back.exists ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        snapshot("sidebar")
        app.staticTexts["Website"].firstMatch.tap()
        XCTAssertTrue(app.buttons["ticket.WEB-1"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["ticket.ARC-2"].exists)
    }

    @MainActor
    func testBoardLayout() {
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        app.buttons["layoutToggle"].tap()
        XCTAssertTrue(
            app.buttons["card.ARC-1"].waitForExistence(timeout: 5)
                || app.otherElements["column.backlog"].waitForExistence(timeout: 1))
        sleep(2)
        snapshot("board")
        app.buttons["layoutToggle"].tap()
    }

    @MainActor
    func testCreatingATicket() {
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        app.buttons["newTicket"].tap()
        let title =
            app.textFields["newTicket.title"].firstMatch.exists
            ? app.textFields["newTicket.title"] : app.textViews["newTicket.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.typeText("Written on the phone")
        snapshot("create")
        app.buttons["newTicket.create"].tap()
        XCTAssertTrue(app.staticTexts["Written on the phone"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testCreatedToastAtLargeTextSizes() {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        app.buttons["newTicket"].tap()
        let title =
            app.textFields["newTicket.title"].firstMatch.exists
            ? app.textFields["newTicket.title"] : app.textViews["newTicket.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.typeText("Opened from the toast")
        snapshot("create-large")
        app.buttons["newTicket.create"].tap()
        XCTAssertTrue(app.buttons["toast"].waitForExistence(timeout: 5))
        snapshot("created-toast-large")
    }

    @MainActor
    func testProjectEditorSuggestsATicketPrefix() {
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        let back = app.buttons["BackButton"]
        (back.exists ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        app.buttons["New Project"].tap()
        let name = app.textFields["projectName"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Gifty")
        let prefix = app.textFields["ticketPrefix"]
        XCTAssertTrue(prefix.exists)
        XCTAssertEqual(prefix.placeholderValue, "GIFT")
        snapshot("project-editor")
    }

    @MainActor
    func testProjectEditorAtLargeTextSizes() {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        let back = app.buttons["BackButton"]
        (back.exists ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        app.buttons["New Project"].tap()
        let name = app.textFields["projectName"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Gifty")
        snapshot("project-editor-large")
    }

    @MainActor
    func testTicketStatusIsShownByTheTitleAtLargeTextSizes() {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXL"]
        app.launch()
        let row = app.buttons["ticket.ARC-2"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["detail.title"].waitForExistence(timeout: 5))
        let status = app.buttons["detail.headerStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.isHittable)
        snapshot("detail-xxl")
        status.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        snapshot("status-menu-xxl")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["detail.headerStatus"].label.contains("Done"))
    }

    @MainActor
    func testMilestonesShowProgressAndOpenABoard() {
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        let back = app.buttons["BackButton"]
        (back.exists ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        let entry =
            app.buttons["sidebar.milestones"].firstMatch.exists
            ? app.buttons["sidebar.milestones"] : app.staticTexts["Milestones"]
        entry.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Beta"].waitForExistence(timeout: 5))
        snapshot("milestones")
        app.staticTexts["Beta"].tap()
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["ticket.WEB-1"].exists)
        app.buttons["layoutToggle"].tap()
        sleep(2)
        snapshot("milestone-board")
    }

    @MainActor
    func testMilestonesAtLargeTextSizes() {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        let back = app.buttons["BackButton"]
        (back.exists ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        let entry =
            app.buttons["sidebar.milestones"].firstMatch.exists
            ? app.buttons["sidebar.milestones"] : app.staticTexts["Milestones"]
        entry.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Beta"].waitForExistence(timeout: 5))
        snapshot("milestones-large")
    }

    @MainActor
    private func openMovePrompt(snapshotName: String) {
        XCTAssertTrue(app.buttons["ticket.ARC-2"].waitForExistence(timeout: 10))
        app.buttons["ticket.ARC-2"].tap()
        let project = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Project'")).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        project.tap()
        let website = app.buttons["Website"].firstMatch
        XCTAssertTrue(website.waitForExistence(timeout: 5))
        website.tap()
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Move and Renumber as WEB-'")).firstMatch
                .waitForExistence(timeout: 5))
        snapshot(snapshotName)
    }

    @MainActor
    func testMovingATicketOffersToRenumberIt() {
        openMovePrompt(snapshotName: "move-prompt")
        let renumber = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Move and Renumber as WEB-'"))
            .firstMatch
        let newKey = renumber.label.replacingOccurrences(of: "Move and Renumber as ", with: "")
        renumber.tap()
        XCTAssertTrue(app.navigationBars[newKey].waitForExistence(timeout: 5))
    }

    @MainActor
    func testMovingATicketCanKeepItsNumber() {
        openMovePrompt(snapshotName: "move-prompt-keep")
        app.buttons["Move and Keep ARC-2"].firstMatch.tap()
        let project = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Project' AND label CONTAINS 'Website'")
        ).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["ARC-2"].exists)
    }

    @MainActor
    func testMovePromptAtLargeTextSizes() {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        openMovePrompt(snapshotName: "move-prompt-large")
    }
}
