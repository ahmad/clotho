import XCTest

/// Phase 1 end-to-end UI tests against the Mac's dev clothod:
/// - Glance-First PaneScreen (opening an existing pane shows "Fit to phone" without popping the keyboard,
///   tapping "Fit to phone" clears Glance Mode without popping the keyboard, tapping the terminal brings up
///   the compact 2-layer KeyBar with all 7 essentials + Layer 2 symbols/snippets).
/// - Docked In-Pane Agent Action Bar (`paneAgentBar`) + auto-focused Quick Reply on a waiting agent.
/// - Settings Phase 1 controls: Done Alerts (`donePushPicker`), "Why Didn't It Alert?" (`whyDidntItAlert`),
///   and Remote Hooks (`agentHooks-Local Mac (dev)`) with explicit confirmation sheet naming remote files.
final class Phase1UITests: XCTestCase {
    func testGlanceModeKeyBarAndInPaneAgentBar() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Glance Mode & 390pt KeyBar") }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()

        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        newWorkspace.tap()

        let actions = app.buttons["Pane actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 30))
        sleep(2)

        // Start a waiting agent inside this pane so we can verify In-Pane Agent Bar on reopen too.
        app.typeText("sh -c '/tmp/cki-ios-bin/clothod report waiting --agent claude --session ios-phase1-test --message \"Choose: 1. Fast 2. Safe\"; sleep 180'\n")
        sleep(2)

        // Compact 2-layer KeyBar while typing: essentials visible with zero scrolling, Layer 2 via key.more.
        let more = app.buttons["key.more"]
        if more.waitForExistence(timeout: 5) {
            for id in ["key.esc", "key.ctrl", "key.tab", "key.newline", "key.paste", "key.hideKeyboard"] {
                XCTAssertTrue(app.buttons[id].exists, "Layer 1 essential key \(id) missing")
            }
            more.tap()
            let back = app.buttons["key.back"]
            XCTAssertTrue(back.waitForExistence(timeout: 3), "Layer 2 did not open")
            XCTAssertTrue(app.buttons["key.snippets"].exists, "Layer 2 Snippets missing")
            XCTAssertTrue(app.buttons["key.|"].exists, "Layer 2 symbol | missing")
            back.tap()
            XCTAssertTrue(more.waitForExistence(timeout: 3), "Layer 1 did not return")
        }

        // Leave the pane and reopen it from Agents -> must open in Glance Mode with docked In-Pane Agent Bar!
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.showTab("Agents")
        let row = app.buttons.matching(NSPredicate(format: "identifier == 'needsYouAgent' AND label CONTAINS 'Choose:'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "waiting agent row did not appear")

        // Verify Quick Reply shows numbered choices (1/2/3) and auto-focuses.
        let replyButton = app.buttons["replyAgent"].firstMatch
        XCTAssertTrue(replyButton.exists)
        XCTAssertGreaterThanOrEqual(replyButton.frame.height, 43.5, "Reply button must be >= 44pt")
        replyButton.tap()
        XCTAssertTrue(app.navigationBars["Reply to Claude"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["quickReplyChip-num-1"].waitForExistence(timeout: 3), "numbered choice chips missing")
        XCTAssertTrue(app.buttons["promptChip-/compact"].exists, "quick prompt chips missing")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        // Open existing pane -> Glance Mode ("Fit to phone" visible, keyboard NOT up) + In-Pane Agent Bar docked.
        row.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        let fitToPhone = app.buttons["fitToPhone"]
        XCTAssertTrue(fitToPhone.waitForExistence(timeout: 5), "existing pane must open in Glance Mode")
        XCTAssertFalse(app.buttons["key.hideKeyboard"].exists, "Glance Mode must not pop the software keyboard")

        let agentBar = app.descendants(matching: .any)["paneAgentBar"]
        XCTAssertTrue(agentBar.waitForExistence(timeout: 5), "In-Pane Agent Action Bar must be docked")
        XCTAssertTrue(app.buttons["paneBarResolve"].exists)
        XCTAssertTrue(app.buttons["paneBarReply"].exists)
        attach(app, "glance mode and in-pane bar")

        // Tap "Fit to phone" -> exits Glance Mode WITHOUT popping the software keyboard.
        fitToPhone.tap()
        XCTAssertTrue(fitToPhone.waitForNonExistence(timeout: 5), "Fit to phone should exit Glance Mode")
        XCTAssertFalse(app.buttons["key.hideKeyboard"].exists, "Fit to phone should not raise keyboard")

        // Tap terminal -> raises keyboard & KeyBar.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38)).tap()
        XCTAssertTrue(app.buttons["key.hideKeyboard"].waitForExistence(timeout: 5), "tapping terminal must show KeyBar")

        // Resolve from In-Pane Agent Bar and clean up tab.
        app.buttons["key.hideKeyboard"].tap()
        let barResolve = app.buttons["paneBarResolve"]
        if barResolve.waitForExistence(timeout: 3) {
            barResolve.tap()
            XCTAssertTrue(agentBar.waitForNonExistence(timeout: 8), "Resolve should dismiss In-Pane Agent Bar")
        }
        actions.tap()
        app.buttons["Close tab"].tapWhenSettled()
    }

    func testSettingsDonePushPushLogAndRemoteHooksSheet() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Settings tab") }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()

        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)

        app.showTab("Settings")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))

        // Done Alerts preference picker.
        let donePicker = app.buttons["donePushPicker"]
        for _ in 0..<3 where !donePicker.exists { app.swipeUp() }
        XCTAssertTrue(donePicker.waitForExistence(timeout: 5), "Done Alerts picker missing")

        // "Why Didn't It Alert?" decision log viewer.
        let whyAlert = app.buttons["whyDidntItAlert"]
        for _ in 0..<3 where !whyAlert.exists { app.swipeUp() }
        XCTAssertTrue(whyAlert.waitForExistence(timeout: 5), "Why Didn't It Alert? row missing")
        whyAlert.tap()
        XCTAssertTrue(app.navigationBars["Why Didn't It Alert?"].waitForExistence(timeout: 5))
        attach(app, "push log")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Remote Hooks inspection + explicit file-naming confirmation sheet (cancelled without writing).
        let hooksRow = app.buttons["agentHooks-Local Mac (dev)"]
        for _ in 0..<4 where !hooksRow.exists { app.swipeUp() }
        XCTAssertTrue(hooksRow.waitForExistence(timeout: 5), "Remote Hooks row missing in Settings")
        hooksRow.tap()
        XCTAssertTrue(app.navigationBars["Agent Status · Local Mac (dev)"].waitForExistence(timeout: 5))
        sleep(1)
        attach(app, "remote hooks")

        // The dev daemon's four agents, in its order, and no Gemini CLI row. The list builds rows as they come
        // into view, so it is scrolled when the next one isn't there yet.
        let agents = ["claude", "codex", "antigravity", "copilot"]
        let rows = agents.map { app.descendants(matching: .any)["hookRow-\($0)"] }
        XCTAssertTrue(rows[0].waitForExistence(timeout: 10), "no hookRow-claude")
        XCTAssertFalse(app.descendants(matching: .any)["hookRow-gemini"].exists, "Gemini CLI has no row on a current daemon")
        attach(app, "hooks four rows")
        for i in 1..<rows.count {
            if !rows[i].waitForExistence(timeout: 3) { app.swipeUp() }
            XCTAssertTrue(rows[i].waitForExistence(timeout: 5), "no hookRow-\(agents[i])")
            if rows[i - 1].exists {
                XCTAssertLessThan(rows[i - 1].frame.minY, rows[i].frame.minY, "\(agents[i - 1]) must come before \(agents[i])")
            }
        }
        XCTAssertFalse(app.descendants(matching: .any)["hookRow-gemini"].exists, "Gemini CLI has no row on a current daemon")

        // If any install/update/uninstall action is available, verify tapping opens the confirmation sheet and Cancel works.
        let installAll = app.buttons["installAllHooks"]
        let anyHookAction = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'hookInstall-' OR identifier BEGINSWITH 'hookUninstall-'")).firstMatch
        let trigger = installAll.exists ? installAll : anyHookAction
        if trigger.waitForExistence(timeout: 5) {
            trigger.tap()
            let confirm = app.buttons["confirmHooksAction"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Hook mutation MUST present explicit confirmation sheet")
            let fileEntry = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'hookConfirmFile-'")).firstMatch
            XCTAssertTrue(fileEntry.exists, "Confirmation sheet must name exact remote config files")
            attach(app, "hooks confirm sheet")
            app.buttons["Cancel"].tap()
            XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        }
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
