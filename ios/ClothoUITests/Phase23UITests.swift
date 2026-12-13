import XCTest

/// Phase 2 & Phase 3 end-to-end UI tests against the Mac's dev clothod:
/// - Triage Deck (`triageDeckButton` when 2+ agents need you, Skip cycling, Done).
/// - Briefing ↔ Terminal dual-mode toggle (`paneModeToggle`, `paneBriefingView`, `promptComposerBar`).
/// - Native Git Changes & Diff viewer (`gitStrip` tap -> `changesFileList` -> `gitDiffContent`).
/// - Curated Terminal Theme picker in Settings (`themePicker`), cleanly reset to Follow Appearance.
final class Phase23UITests: XCTestCase {
    func testTriageDeckOpensWithMultipleNeedingYou() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Triage Deck test") }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES"]
        app.launch()

        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        newWorkspace.tapWhenSettled()

        let actions = app.buttons["Pane actions"]
        if !actions.waitForExistence(timeout: 10) { newWorkspace.tapWhenSettled() }
        XCTAssertTrue(actions.waitForExistence(timeout: 30))

        // Split 4 times -> 5 panes in the tab so FakeAgents synthesizes 2+ Needs You rows (waiting + error + odd done).
        for direction in ["Split right", "Split down", "Split right", "Split down"] {
            actions.tap()
            let item = app.buttons[direction].firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.tapWhenSettled()
            sleep(1)
        }

        // Navigate back to Agents tab -> "Triage N" pill must appear.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.showTab("Agents")

        let triageButton = app.buttons["triageDeckButton"]
        XCTAssertTrue(triageButton.waitForExistence(timeout: 15), "Triage pill must appear when >=2 agents need you")
        triageButton.tap()

        XCTAssertTrue(app.descendants(matching: .any)["triageDeckAsk"].waitForExistence(timeout: 5), "Triage Deck card should appear")
        let skipButton = app.buttons["triageDeckSkip"]
        XCTAssertTrue(skipButton.waitForExistence(timeout: 5), "Skip button missing on Triage Deck")
        skipButton.tap()

        app.buttons["triageDeckDone"].tap()
        XCTAssertTrue(triageButton.waitForExistence(timeout: 5))

        // Clean up the exact 5-pane workspace we created via HomeView's newestWorkspaceRow() (same pattern
        // as PaneActionsUITests & PermissionUITests), leaving zero leaked fake agents for TabsUITests.
        app.showTab("Machines")
        let createdWorkspace = app.newestWorkspaceRow()
        createdWorkspace.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 15), "failed to reopen created 5-pane workspace for cleanup")
        actions.tap()
        app.buttons["Close tab"].tapWhenSettled()
        XCTAssertTrue(actions.waitForNonExistence(timeout: 10), "Close tab did not close the 5-pane tab")
    }

    func testBriefingModeAndGitChangesDiffSheet() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Briefing & Diff sheet test") }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()

        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        newWorkspace.tapWhenSettled()

        let actions = app.buttons["Pane actions"]
        if !actions.waitForExistence(timeout: 10) { newWorkspace.tapWhenSettled() }
        XCTAssertTrue(actions.waitForExistence(timeout: 30))
        sleep(2)

        // Create a temporary git repo with an uncommitted change AND report a Claude agent in this pane.
        // The report's job is a command of its own, after a `;`: in a POSIX shell (the test daemon's /bin/sh)
        // `a && cd repo && job &` runs the whole list, `cd` included, in a background subshell, so the pane's
        // shell would never enter the repo and no git strip would show. (zsh backgrounds only the last command.)
        let repo = "/tmp/cki-ios-p2-diff"
        defer { try? FileManager.default.removeItem(atPath: repo) }
        app.typeText("rm -rf \(repo) && git init -q -b main \(repo) && cd \(repo)"
                     + " && printf 'let x = 1\\n' > app.swift"
                     + " && git add app.swift && git -c user.name=t -c user.email=t@t commit -q -m init"
                     + " && printf 'let x = 2\\nlet y = 3\\n' > app.swift"
                     + "; sh -c '/tmp/cki-ios-bin/clothod report done --agent claude --session ios-p2-test --message \"Updated **app.swift** cleanly.\"; sleep 120' &\n")

        let strip = app.descendants(matching: .any)["gitStrip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 30), "git strip did not appear")

        // Wait for git changes count, then tap gitSummary to open the Changes & Diff sheet.
        let summary = app.staticTexts["gitSummary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        let changes = app.staticTexts["gitChanges"]
        XCTAssertTrue(changes.waitForExistence(timeout: 20), "git changes count did not appear")
        summary.tap()

        let fileButton = app.buttons["changedFile:app.swift"].firstMatch
        XCTAssertTrue(fileButton.waitForExistence(timeout: 15), "changed file app.swift did not list")
        fileButton.tap()
        XCTAssertTrue(app.descendants(matching: .any)["gitDiffContent"].waitForExistence(timeout: 10), "diff viewer did not load")
        // Pop diff detail back to the Changes list, then dismiss the Changes sheet.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let doneButton = app.navigationBars.buttons["Done"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 5))
        doneButton.tap()

        // Switch to Briefing mode via 1-tap toggle and verify PromptComposerBar.
        let modeToggle = app.segmentedControls["paneModeToggle"]
        XCTAssertTrue(modeToggle.waitForExistence(timeout: 15), "Briefing/Terminal toggle missing on agent pane")
        modeToggle.buttons["Briefing"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["paneBriefingView"].waitForExistence(timeout: 5), "Briefing view did not appear")
        XCTAssertTrue(app.descendants(matching: .any)["briefingComposerField"].waitForExistence(timeout: 5), "PromptComposerBar composer field did not appear")
        XCTAssertTrue(app.buttons["briefingComposerSend"].exists, "PromptComposerBar send button did not appear")

        // Switch back to Terminal mode, wait for terminal focus to settle, then leave repo and close tab.
        modeToggle.buttons["Terminal"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["paneBriefingView"].waitForNonExistence(timeout: 5))
        if !app.buttons["key.hideKeyboard"].waitForExistence(timeout: 2) {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap()
            _ = app.buttons["key.hideKeyboard"].waitForExistence(timeout: 3)
        }
        app.typeText("cd /tmp && rm -rf \(repo)\n")
        sleep(1)
        actions.tap()
        app.buttons["Close tab"].tapWhenSettled()
        XCTAssertTrue(actions.waitForNonExistence(timeout: 10))
    }

    func testTerminalThemePickerInSettings() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()

        app.showTab("Settings")
        let picker = app.buttons["themePicker"]
        for _ in 0..<4 where !(picker.exists && picker.isHittable) { app.swipeUp() }
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "Terminal Theme picker missing in Settings")
        picker.tap()
        let tokyo = app.buttons["Tokyo Night"]
        XCTAssertTrue(tokyo.waitForExistence(timeout: 5))
        tokyo.tapWhenSettled()

        // Reset back to Follow Appearance so AppearanceUITests starts clean.
        for _ in 0..<4 where !(picker.exists && picker.isHittable) { app.swipeUp() }
        picker.tap()
        let follow = app.buttons["Follow Appearance"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        follow.tapWhenSettled()
    }
}
