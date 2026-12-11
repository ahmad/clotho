import XCTest

/// The iPhone's three tabs against the Mac's dev clothod, with several agents: five fake ones in one tab's
/// panes (`-FakeAgents YES`: waiting, done, error, running, starting) and a real permission request from
/// Claude Code's hook in another. Agents (light and dark), Machines and Settings are attached as screenshots.
final class TabsUITests: XCTestCase {
    func testTabsAndAgentRows() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("the iPhone's tabs") }
        executionTimeAllowance = 360
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Machines"].waitForExistence(timeout: 30), "UI tests start on Machines")
        for name in ["Agents", "Machines", "Settings"] { XCTAssertTrue(app.tabBars.buttons[name].exists, "no \(name) tab") }

        // A permission request, from the hook as Claude Code runs it (see PermissionUITests).
        let actions = app.buttons["Pane actions"]
        newWorkspace(app)
        let payload = #"{"hook_event_name":"PermissionRequest","session_id":"ios-tabs-test","tool_name":"Bash","tool_input":{"command":"npm test -- --watch=false"},"cwd":"/tmp"}"#
        app.typeText("clear; printf '%s\\n' '\(payload)' > /tmp/cki-ios/tabs-perm.json; /tmp/cki-ios-bin/clothod report --claude-permission < /tmp/cki-ios/tabs-perm.json; echo; echo hook-done\n")
        sleep(1)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Five fake agents, one per pane.
        newWorkspace(app)
        for direction in ["Split right", "Split down", "Split right", "Split down"] {
            XCTAssertTrue(actions.waitForExistence(timeout: 10))
            actions.tap()
            app.buttons[direction].tapWhenSettled()
            sleep(1)
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Agents: the permission ask with its exact command and Allow/Deny (44pt+ triage card). Earlier tests in
        // a full suite run may leave older fake agents above it in oldest-first Needs you order, so reveal it.
        app.showTab("Agents")
        XCTAssertTrue(app.buttons.matching(identifier: "needsYouAgent").firstMatch.waitForExistence(timeout: 15), "no agents")
        let asking = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Allow Bash: npm test -- --watch=false?'")).firstMatch
        reveal(asking, in: app)
        XCTAssertTrue(asking.waitForExistence(timeout: 5), "no permission row")
        XCTAssertTrue(asking.label.contains("Local Mac (dev)"), asking.label)
        XCTAssertTrue(asking.label.contains("Claude"), asking.label)
        XCTAssertTrue(asking.label.contains("Needs you"), asking.label)
        let allow = app.buttons["allowRequest"].firstMatch
        let deny = app.buttons["denyRequest"].firstMatch
        if !allow.isHittable { app.swipeUp() }
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        XCTAssertTrue(deny.exists)
        XCTAssertGreaterThanOrEqual(allow.frame.height, 43.5, "Allow target must be >= 44pt")
        XCTAssertGreaterThanOrEqual(deny.frame.height, 43.5, "Deny target must be >= 44pt")
        let badge = app.tabBars.buttons["Agents"].value as? String ?? ""
        XCTAssertFalse(badge.isEmpty, "no badge on Agents")
        // One muted agent for the screenshots: its bell is crossed out, and it moves under Working.
        let erring = app.buttons.matching(NSPredicate(format: "identifier == 'needsYouAgent' AND label CONTAINS 'Error'")).firstMatch
        reveal(erring, in: app)
        XCTAssertTrue(erring.waitForExistence(timeout: 5))
        erring.press(forDuration: 1.2)
        app.buttons["Mute"].tapWhenSettled()
        // Under Working, which is folded until opened, and may be below the screen when earlier tests left agents
        // (rows exist once shown).
        let muted = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Muted'")).firstMatch
        sleep(1)
        app.setWorkingAgents(expanded: true)
        reveal(muted, in: app)
        XCTAssertTrue(muted.exists, "no muted row")
        reveal(asking, in: app, upFirst: false)
        // Two pinned agents: the permission ask, and a running one (Pin on the leading swipe and in the menu).
        asking.press(forDuration: 1.2)
        app.buttons["Pin"].tapWhenSettled()
        let runningRow = app.buttons.matching(NSPredicate(format: "identifier == 'quietAgent' AND label CONTAINS 'Running'")).firstMatch
        reveal(runningRow, in: app)
        runningRow.swipeRight()
        app.buttons["Pin"].tapWhenSettled()
        let navBottom = app.navigationBars.firstMatch.frame.maxY
        for _ in 0..<14 where !(app.staticTexts["Pinned"].exists && app.staticTexts["Pinned"].frame.minY >= navBottom) {
            app.swipeDown()
        }
        XCTAssertTrue(app.staticTexts["Pinned"].waitForExistence(timeout: 5), "no Pinned section")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier IN {'needsYouAgent', 'doneAgent', 'quietAgent'} AND label CONTAINS 'Pinned'")).count, 2)
        sleep(1)
        attach(app, "agents light")

        // Dark, from Settings.
        app.showTab("Settings")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let summarizeHeader = app.staticTexts.matching(NSPredicate(format: "label == 'Summarize Agent Messages' OR label == 'SUMMARIZE AGENT MESSAGES'")).firstMatch
        for _ in 0..<3 where !summarizeHeader.exists { app.swipeUp() }
        XCTAssertTrue(summarizeHeader.exists)
        for _ in 0..<3 where !app.buttons["appearancePicker"].isHittable { app.swipeDown() }
        attach(app, "settings light")
        choose(app, "Dark")
        attach(app, "settings dark")
        app.showTab("Agents")
        sleep(1)
        attach(app, "agents dark")
        app.showTab("Machines")
        attach(app, "machines dark")
        app.showTab("Settings")
        choose(app, "System")
        app.showTab("Machines")
        sleep(1)
        attach(app, "machines light")

        // Clean up: unmute, answer the request (the hook ends), then close both tabs from their agents' rows (a pane
        // without a real agent shows a fake one).
        app.showTab("Agents")
        let place = asking.label.components(separatedBy: ", ").first ?? ""
        reveal(muted, in: app)
        muted.press(forDuration: 1.2)
        app.buttons["Unmute"].tapWhenSettled()
        XCTAssertTrue(muted.waitForNonExistence(timeout: 5))
        let denyButton = app.buttons["denyRequest"].firstMatch
        for _ in 0..<10 where !(denyButton.exists && denyButton.isHittable && denyButton.frame.minY >= navBottom + 12) {
            app.swipeDown()
        }
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: denyButton)], timeout: 5)
        denyButton.tapWhenSettled()
        XCTAssertTrue(denyButton.waitForNonExistence(timeout: 10))
        // The fake agents' workspace was made right after the permission one: "Workspace N+1".
        let number = Int(place.split(separator: " ").dropFirst().first ?? "") ?? 0
        let running = "Workspace \(number + 1) ›"
        let rows = app.buttons.matching(NSPredicate(format: "identifier IN {'needsYouAgent', 'doneAgent', 'quietAgent'}"))
        for predicate in [NSPredicate(format: "label CONTAINS 'Running' AND label BEGINSWITH %@", running),
                          NSPredicate(format: "label BEGINSWITH %@", place)] {
            let row = rows.matching(predicate).firstMatch
            reveal(row, in: app)
            guard row.exists else { continue }
            row.tap()
            XCTAssertTrue(actions.waitForExistence(timeout: 10))
            actions.tap()
            app.buttons["Close tab"].tapWhenSettled()
            XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 10))
        }
        // Folded again, as later tests (and a new install) find it.
        app.setWorkingAgents(expanded: false)
    }

    /// Scrolls until `element` is cleanly on screen below the navigation bar (a List builds rows only once
    /// they're on screen, and translucent iOS 27 nav bars can overlap elements at low Y).
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, upFirst: Bool = true) {
        let navBottom = app.navigationBars.firstMatch.frame.maxY
        let clear = { element.exists && element.isHittable && element.frame.minY >= navBottom + 8 }
        if upFirst {
            for _ in 0..<8 where !clear() { app.swipeUp() }
            for _ in 0..<16 where !clear() { app.swipeDown() }
        } else {
            for _ in 0..<12 where !clear() { app.swipeDown() }
            for _ in 0..<12 where !clear() { app.swipeUp() }
        }
    }

    private func newWorkspace(_ app: XCUIApplication) {
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        newWorkspace.tap()
        XCTAssertTrue(app.buttons["Pane actions"].waitForExistence(timeout: 30))
        sleep(2)
    }

    private func choose(_ app: XCUIApplication, _ appearance: String) {
        app.buttons["appearancePicker"].tap()
        app.buttons[appearance].tapWhenSettled()
        sleep(1)
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
