import XCTest

/// Phase 1, saved state, against the Mac's dev clothod: show a pane live, quit, relaunch with connections
/// held back, and the pane opens at once from the saved copy (dimmed, read-only, its last screen), then goes
/// live in place when the connection is let through.
final class SavedStateUITests: XCTestCase {
    /// Generous waits for launches and the connection: a busy build host shouldn't fail this test.
    private let launch: TimeInterval = 30

    func testRelaunchShowsTheSavedPaneThenGoesLive() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()
        app.staticTexts["Local Mac (dev)"].firstMatch.tap()
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: launch))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: launch)
        newWorkspace.tap()
        XCTAssertTrue(app.buttons["Pane actions"].waitForExistence(timeout: launch))
        sleep(2)
        // A working directory to find the tab by after the relaunch (its row shows it; the shell's prompt
        // would overwrite a title), and colourful output to see in the saved screen.
        app.typeText("mkdir -p /tmp/saved-state-test && cd /tmp/saved-state-test && clear; printf '\\033[1;32msaved screen\\033[0m %s\\n' $((6*7))\n")
        sleep(2)
        attach(app, "live before quitting")
        // Leaving the pane saves its screen; the model is saved a moment after it changes. The cwd reaches the
        // model only when the daemon notices it (it polls when the shell doesn't report it), so wait for the
        // live row to show it before quitting.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let liveRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "saved-state-test")).firstMatch
        var shown = false
        for _ in 0..<15 {
            if liveRow.waitForExistence(timeout: 2) { shown = true; break }
            app.swipeUp()
        }
        XCTAssertTrue(shown, "the tab never showed its new cwd live")
        sleep(3)
        app.terminate()

        // Relaunch with the connection held back long enough that even a slow launch sees the saved copy first.
        app.launchArguments = ["-UITesting", "-HoldConnections", "60"]
        app.launch()
        let machine = app.staticTexts["Local Mac (dev)"].firstMatch
        XCTAssertTrue(machine.waitForExistence(timeout: launch))
        machine.tap()
        // Before scrolling: the header with New Workspace scrolls away (the list only keeps the rows in view).
        XCTAssertFalse(app.buttons["New Workspace"].firstMatch.isEnabled, "still the saved model")
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "saved-state-test")).firstMatch
        // Earlier tests leave many workspaces above it.
        for _ in 0..<12 where !row.waitForExistence(timeout: 1) || !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.exists, "the saved model lists the tab before the machine connects")
        row.tap()

        let badge = app.descendants(matching: .any)["savedBadge"]
        XCTAssertTrue(badge.waitForExistence(timeout: launch), "the pane opens from the saved copy, marked as saved")
        XCTAssertTrue(badge.label.hasPrefix("Last seen"), badge.label)
        XCTAssertFalse(app.staticTexts["noPreview"].exists, "its last screen was saved")
        XCTAssertFalse(app.buttons["Pane actions"].isEnabled, "read-only until live")
        attach(app, "saved")

        // Let through: the badge goes, the pane's own snapshot replaces the saved screen, and actions work.
        XCTAssertTrue(badge.waitForNonExistence(timeout: 90), "never went live")
        let actions = app.buttons["Pane actions"]
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: actions)], timeout: launch)
        sleep(1)
        attach(app, "live again")

        // Close what the test made (reopened existing pane starts in Glance Mode: tap to type).
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        sleep(1)
        app.typeText("cd; rmdir /tmp/saved-state-test\n")
        actions.tap()
        let close = app.buttons["Close tab"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        close.tapWhenSettled()
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
