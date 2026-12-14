import XCTest

/// The regular-width layout on an iPad simulator, against the Mac's clothod: the sidebar lists the machine and
/// its tabs, the detail shows the selection, and quick open jumps to a workspace. Skipped on an iPhone.
final class IPadUITests: XCTestCase {
    func testSidebarDetailAndQuickOpen() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()

        let overview = app.buttons.containing(.staticText, identifier: "Overview").firstMatch
        XCTAssertTrue(overview.waitForExistence(timeout: 10), "no sidebar")
        XCTAssertTrue(app.staticTexts["Choose a tab"].exists, "no empty detail")
        attach(app, "sidebar")
        overview.tap()
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 15)
        let current = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ', current'"))
        let before = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Workspace '")).count
        newWorkspace.tap()

        // The new tab opens in the detail column, next to the sidebar.
        let actions = app.buttons["Pane actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 10), "the new tab didn't open beside the sidebar")
        XCTAssertTrue(overview.isHittable, "the sidebar went away")
        sleep(2)
        app.typeText("echo ipad-$((6*7))\n")
        sleep(1)
        attach(app, "tab beside sidebar")
        XCTAssertGreaterThan(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Workspace '")).count, before - 1)
        let name = current.firstMatch.label.replacingOccurrences(of: ", current", with: "")
        XCTAssertTrue(name.hasPrefix("Workspace "), "current workspace: \(name)")

        // Back to the overview, then quick open finds the workspace by name.
        overview.tap()
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 5))
        app.buttons["Quick Open"].firstMatch.tap()
        let search = app.textFields["quickOpenField"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText(name)
        let hit = app.buttons.containing(.staticText, identifier: name).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 5), "quick open didn't find \(name)")
        attach(app, "quick open")
        search.typeText("\n")
        XCTAssertTrue(actions.waitForExistence(timeout: 10), "Return didn't open the workspace")

        actions.tap()
        let close = app.buttons["Close tab"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        attach(app, "pane menu")
        close.tapWhenSettled()
        sleep(1)
        attach(app, "after close tab")
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 10), "closing the tab didn't go back to the machine")
        XCUIDevice.shared.orientation = .portrait
    }

    /// The sidebar's agents, with fake ones (`-FakeAgents YES`): the same three groups as the iPhone's Agents tab,
    /// in order, with Working folded until its header is tapped.
    /// (Named to run after testSidebarDetailAndQuickOpen, which counts the sidebar's workspaces: closing a tab
    /// leaves its empty workspace there.)
    ///
    /// Every step waits for what it changed (the pane count, the detail column), not for a fixed time, and the
    /// keyboard is put away before the sidebar is used: with it up, the lower sidebar rows are under it.
    func testSidebarShowsAgentGroups() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES"]
        app.launch()

        // Ten fake agents in two tabs: every state twice, and the two finished ones on an even and an odd pane, so
        // one is under Done and one under Needs you.
        let overview = app.buttons.containing(.staticText, identifier: "Overview").firstMatch
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        let actions = app.buttons["Pane actions"].firstMatch
        for round in 1...2 {
            XCTAssertTrue(overview.waitForExistence(timeout: 30), "no Overview in the sidebar")
            hideKeyboard(app)
            scrollSidebar(app, to: overview)
            overview.tap()
            // The machine's overview has no pane, so a Pane actions button after this is the new tab's.
            XCTAssertTrue(newWorkspace.waitForExistence(timeout: 15), "round \(round): Overview didn't show the machine")
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 15)
            XCTAssertTrue(actions.waitForNonExistence(timeout: 10), "round \(round): a pane is still showing beside the Overview")
            newWorkspace.tap()
            XCTAssertTrue(actions.waitForExistence(timeout: 30), "round \(round): the new tab didn't open beside the sidebar")
            for (index, direction) in ["Split right", "Split down", "Split right", "Split down"].enumerated() {
                split(app, direction, panes: index + 2, note: "round \(round)")
            }
        }

        // The keyboard away, so the sidebar has its whole height, and the sidebar back at its top.
        hideKeyboard(app)

        // The headers, down the sidebar: Needs you, Done, Working.
        let needsYou = app.staticTexts["Needs you"].firstMatch
        let done = app.staticTexts["Done"].firstMatch
        let working = app.buttons["workingGroup"]
        scrollSidebar(app, to: needsYou, up: false)
        XCTAssertTrue(needsYou.waitForExistence(timeout: 10), "no Needs you group in the sidebar")
        attach(app, "sidebar groups")
        scrollSidebar(app, to: done)
        XCTAssertTrue(done.exists, "no Done group below Needs you")
        if needsYou.exists { XCTAssertLessThan(needsYou.frame.minY, done.frame.minY, "Done is above Needs you") }
        scrollSidebar(app, to: working)
        XCTAssertTrue(working.exists && working.isHittable, "no Working group below Done")
        if done.exists { XCTAssertLessThan(done.frame.minY, working.frame.minY, "Working is above Done") }

        // Working opens and folds from its header, here too.
        let before = working.value as? String
        XCTAssertTrue(["collapsed", "expanded"].contains(before ?? ""), "the Working header says \(before ?? "nothing")")
        XCTAssertTrue(working.label.hasPrefix("Working, "), working.label)
        XCTAssertGreaterThanOrEqual(working.frame.height, 43.5, "the Working header is too small to tap")
        attach(app, "sidebar working \(before ?? "")")
        working.tap()
        let other = before == "collapsed" ? "expanded" : "collapsed"
        wait(for: [expectation(for: NSPredicate(format: "value == %@", other), evaluatedWith: working)], timeout: 5)
        attach(app, "sidebar working \(other)")
        if other == "expanded" {
            scrollSidebar(app, to: working, up: false)
            working.tap()
            wait(for: [expectation(for: NSPredicate(format: "value == 'collapsed'"), evaluatedWith: working)], timeout: 5)
        }

        // Close both tabs: each has one waiting agent, whose row opens its pane. From the Overview each time, which
        // has no pane: the Pane actions button that then shows is the opened tab's, and it goes when the tab closes.
        let waiting = app.buttons.matching(NSPredicate(format: "identifier == 'needsYouAgent' AND label CONTAINS 'cargo test --release'"))
        for round in 1...2 {
            hideKeyboard(app)
            scrollSidebar(app, to: overview)
            overview.tap()
            XCTAssertTrue(actions.waitForNonExistence(timeout: 10), "close \(round): a pane is still showing beside the Overview")
            let row = waiting.firstMatch
            scrollSidebar(app, to: row, up: false)
            XCTAssertTrue(row.waitForExistence(timeout: 10), "close \(round): no waiting agent in the sidebar")
            let label = row.label
            row.tap()
            XCTAssertTrue(actions.waitForExistence(timeout: 15), "close \(round): the agent's row didn't open its pane")
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '5 '")).firstMatch.waitForExistence(timeout: 10),
                          "close \(round): the opened tab doesn't have five panes")
            for attempt in 1...3 {
                openMenu(app, item: "Close tab")
                if actions.waitForNonExistence(timeout: 10) { break }
                attach(app, "close \(round), attempt \(attempt): tab still open")
            }
            XCTAssertFalse(actions.exists, "close \(round): Close tab didn't close the tab")
            // The tab's agents leave the sidebar with it.
            let gone = NSPredicate(format: "identifier == 'needsYouAgent' AND label == %@", label)
            XCTAssertTrue(app.buttons.matching(gone).firstMatch.waitForNonExistence(timeout: 10), "close \(round): \(label) is still listed")
        }
        hideKeyboard(app)
        XCTAssertFalse(waiting.firstMatch.exists, "a fake agent's tab is still open")
        XCTAssertFalse(needsYou.exists, "agents are still listed after both tabs closed")
        XCUIDevice.shared.orientation = .portrait
    }

    /// The sidebar's agents when they are Antigravity's (`-FakeAgentKind antigravity`): a row names it.
    /// (Named to run after testSidebarShowsAgentGroups, which ends with no agents listed.)
    func testSidebarShowsAntigravity() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentKind", "antigravity"]
        app.launch()

        // Five fake agents in one tab: one in each state.
        let overview = app.buttons.containing(.staticText, identifier: "Overview").firstMatch
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        let actions = app.buttons["Pane actions"].firstMatch
        XCTAssertTrue(overview.waitForExistence(timeout: 30), "no Overview in the sidebar")
        hideKeyboard(app)
        scrollSidebar(app, to: overview)
        overview.tap()
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 15), "Overview didn't show the machine")
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 15)
        XCTAssertTrue(actions.waitForNonExistence(timeout: 10), "a pane is still showing beside the Overview")
        newWorkspace.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 30), "the new tab didn't open beside the sidebar")
        for (index, direction) in ["Split right", "Split down", "Split right", "Split down"].enumerated() {
            split(app, direction, panes: index + 2, note: "antigravity")
        }
        hideKeyboard(app)

        let rows = app.buttons.matching(NSPredicate(format: "identifier IN {'needsYouAgent', 'doneAgent', 'quietAgent'}"))
        let row = rows.matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
        scrollSidebar(app, to: row, up: false)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no Antigravity row in the sidebar")
        attach(app, "ipad sidebar antigravity")

        // The tab is still in the detail column: close it.
        for attempt in 1...3 {
            openMenu(app, item: "Close tab")
            if actions.waitForNonExistence(timeout: 10) { break }
            attach(app, "attempt \(attempt): tab still open")
        }
        XCTAssertFalse(actions.exists, "Close tab didn't close the tab")
        XCUIDevice.shared.orientation = .portrait
    }

    /// An Antigravity agent that asks with its picker (`-FakeAgentAnswer`: made-up agents and a made-up sender, so
    /// it runs against any clothod): the sidebar's card lists the options, each wrapped inside the sidebar, and a
    /// tap on one there is one send. Screenshots in light and in dark, then of a long question and of one that
    /// can only be read, whose Open Pane shows the Pane.
    /// (Named to run after testSidebarShowsAntigravity, which ends with no agents listed.)
    func testSidebarShowsPickerQuestion() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        XCUIDevice.shared.orientation = .landscapeLeft
        // Three launches, and the appearance changed four times.
        executionTimeAllowance = 600
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", "options"]
        app.launch()

        // One Pane: under `-FakeAgentAnswer` its made-up agent waits with the question.
        let overview = app.buttons.containing(.staticText, identifier: "Overview").firstMatch
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        let actions = app.buttons["Pane actions"].firstMatch
        XCTAssertTrue(overview.waitForExistence(timeout: 30), "no Overview in the sidebar")
        hideKeyboard(app)
        scrollSidebar(app, to: overview)
        overview.tap()
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 15), "Overview didn't show the machine")
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 15)
        XCTAssertTrue(actions.waitForNonExistence(timeout: 10), "a pane is still showing beside the Overview")
        newWorkspace.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 30), "the new tab didn't open beside the sidebar")
        hideKeyboard(app)

        // The Pane's bar, beside the sidebar, offers the options too.
        XCTAssertTrue(app.descendants(matching: .any)["paneAgentBar"].waitForExistence(timeout: 15), "no bar under the Pane for the question")

        // The sidebar's card: the three options in order, each inside the sidebar however long its words.
        let width = sidebarWidth(app)
        var options: [XCUIElement] = []
        for index in 1...3 {
            guard let option = revealInSidebar(app, "answerOption-\(index)") else {
                XCTFail("no option \(index) on the sidebar's card")
                continue
            }
            XCTAssertEqual(option.elementType, .button, "option \(index) in the sidebar isn't a button")
            XCTAssertLessThanOrEqual(option.frame.maxX, width + 0.5, "option \(index) runs out of the sidebar")
            XCTAssertGreaterThanOrEqual(option.frame.minX, 0, "option \(index) runs out of the sidebar")
            XCTAssertGreaterThanOrEqual(option.frame.height, 43.5, "option \(index) is too small to tap")
            options.append(option)
        }
        if options.count == 3 {
            XCTAssertTrue(options[0].label.contains("Recommended"), "option 1 doesn't say Recommended: \(options[0].label)")
            XCTAssertLessThan(options[0].frame.minY, options[1].frame.minY, "option 2 is above option 1")
            XCTAssertLessThan(options[1].frame.minY, options[2].frame.minY, "option 3 is above option 2")
        }
        XCTAssertNotNil(revealInSidebar(app, "answerSkip"), "no Skip Question on the sidebar's card")
        XCTAssertNotNil(revealInSidebar(app, "answerWriteInField"), "no Write-in field on the sidebar's card")
        for choice in ["Light", "Dark"] {
            appearance(app, choice)
            hideKeyboard(app)
            _ = revealInSidebar(app, "answerOption-1")
            attach(app, "ipad answer options \(choice.lowercased())")
            _ = revealInSidebar(app, "answerSkip")
            attach(app, "ipad answer options, end \(choice.lowercased())")
        }

        // One tap in the sidebar, one send; the card and the Pane's bar both say the answer went.
        let log = app.descendants(matching: .any).matching(identifier: "fakeAnswerLog").firstMatch
        XCTAssertFalse(log.exists, "something was sent before any tap: \(log.exists ? log.label : "")")
        if let second = revealInSidebar(app, "answerOption-2") {
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: second)], timeout: 10)
            second.tap()
            XCTAssertTrue(log.waitForExistence(timeout: 10), "the tap sent nothing")
            XCTAssertEqual(log.label, "sent 1: option 2")
            let note = revealInSidebar(app, "answerNote")
            XCTAssertEqual(note?.label, "Answered. Waiting for Antigravity.", "the sidebar's card doesn't say the answer went")
            let stillOn = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answerOption-' OR identifier == 'answerSkip'"))
                .allElementsBoundByIndex.filter { $0.exists && $0.isEnabled }.map(\.identifier)
            XCTAssertEqual(stillOn, [], "an answered question still takes an answer")
            sleep(1)
            XCTAssertEqual(log.label, "sent 1: option 2", "more than one send for one tap")
            attach(app, "ipad answer options answered dark")
        }
        appearance(app, "System")

        // A long question with six long options, and one that can only be read: the same Pane, launched again
        // with another scenario. Its row in the sidebar opens the Pane, for the Appearance menu.
        for scenario in ["long", "viewonly"] {
            app.terminate()
            app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", scenario]
            app.launch()
            // The app comes back on the same Pane. The sidebar's card can be tall enough to push Overview out of
            // the list, so the wait is for the question itself.
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "answerPrompt").firstMatch.waitForExistence(timeout: 30),
                          "\(scenario): the question isn't shown after a relaunch")
            hideKeyboard(app)
            guard let first = revealInSidebar(app, "answerOption-1") else {
                XCTFail("\(scenario): no option on the sidebar's card")
                continue
            }
            XCTAssertLessThanOrEqual(first.frame.maxX, width + 0.5, "\(scenario): option 1 runs out of the sidebar")
            if scenario == "long" {
                XCTAssertGreaterThanOrEqual(first.label.count, 100, "the long option was cut: \(first.label)")
                XCTAssertGreaterThan(first.frame.height, 44.5, "a 120-character option on one line in the sidebar")
                for index in 2...6 {
                    let option = revealInSidebar(app, "answerOption-\(index)")
                    XCTAssertNotNil(option, "long: no option \(index) on the sidebar's card")
                    if let option { XCTAssertLessThanOrEqual(option.frame.maxX, width + 0.5, "long: option \(index) runs out of the sidebar") }
                }
                XCTAssertEqual(revealInSidebar(app, "answerMoreOptions")?.label, "2 more options in the terminal")
                attach(app, "ipad answer long, end")
                // The Pane, from the agent's row.
                let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
                scrollSidebar(app, to: row, up: false)
                XCTAssertTrue(row.waitForExistence(timeout: 10), "long: no Antigravity row in the sidebar")
                row.tap()
            } else {
                XCTAssertNotEqual(first.elementType, .button, "a view-only option is a button")
                XCTAssertEqual(revealInSidebar(app, "answerNote")?.label, "Answer in the terminal")
                XCTAssertEqual(app.buttons.matching(identifier: "answerSkip").count, 0, "Skip Question on a question that can only be read")
                // The Pane, from the card's own button.
                guard let openPane = revealInSidebar(app, "answerOpenPane") else {
                    XCTFail("viewonly: no Open Pane on the sidebar's card")
                    continue
                }
                openPane.tap()
            }
            XCTAssertTrue(actions.waitForExistence(timeout: 15), "\(scenario): the Pane didn't open beside the sidebar")
            hideKeyboard(app)
            for choice in ["Light", "Dark"] {
                appearance(app, choice)
                hideKeyboard(app)
                _ = revealInSidebar(app, "answerOption-1")
                attach(app, "ipad answer \(scenario) \(choice.lowercased())")
            }
            appearance(app, "System")
            XCTAssertFalse(log.exists, "\(scenario): something was sent: \(log.exists ? log.label : "")")
        }

        // The tab is in the detail column: close it.
        for attempt in 1...3 {
            openMenu(app, item: "Close tab")
            if actions.waitForNonExistence(timeout: 10) { break }
            attach(app, "attempt \(attempt): tab still open")
        }
        XCTAssertFalse(actions.exists, "Close tab didn't close the tab")
        XCUIDevice.shared.orientation = .portrait
    }

    /// Light, Dark or System from the Pane's menu (as AppearanceUITests does it): the iPad has no Settings tab.
    private func appearance(_ app: XCUIApplication, _ choice: String) {
        openMenu(app, item: "Appearance")
        let item = app.buttons[choice].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no \(choice) under Appearance")
        item.tap()
        XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 10))
        sleep(1)
    }

    /// Where the sidebar ends: the Overview row spans it, less the list's own margins.
    private func sidebarWidth(_ app: XCUIApplication) -> CGFloat {
        let overview = app.buttons.containing(.staticText, identifier: "Overview").firstMatch
        let window = app.windows.firstMatch.frame.width
        return overview.exists ? min(overview.frame.maxX + 40, window * 0.4) : window * 0.4
    }

    /// The element with this identifier that is in the sidebar, scrolled until its middle is on screen; nil when
    /// the sidebar has none. The Pane's bar in the detail column shows the same panel, with the same identifiers.
    private func revealInSidebar(_ app: XCUIApplication, _ identifier: String) -> XCUIElement? {
        let window = app.windows.firstMatch.frame
        let edge = window.width * 0.3
        let found = { () -> XCUIElement? in
            app.descendants(matching: .any).matching(identifier: identifier).allElementsBoundByIndex
                .first { $0.exists && !$0.frame.isEmpty && $0.frame.midX < edge }
        }
        let shown = { (element: XCUIElement) -> Bool in
            element.frame.midY > window.minY + 80 && element.frame.midY < window.maxY - 20
        }
        for up in [true, false] {
            for _ in 0..<(up ? 6 : 12) {
                if let element = found(), shown(element) { return element }
                swipeSidebar(app, up: up)
            }
        }
        return found().flatMap { shown($0) ? $0 : nil }
    }

    /// Splits the pane on screen and waits for the tab's strip to count `panes`. A menu tap that didn't take (the
    /// menu was still opening, or closed again) is tried again; a split is only ever asked for while the strip is
    /// one short.
    private func split(_ app: XCUIApplication, _ direction: String, panes: Int, note: String) {
        let chip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(panes) ")).firstMatch
        for attempt in 1...3 {
            openMenu(app, item: direction)
            if chip.waitForExistence(timeout: 10) { return }
            attach(app, "\(note), \(direction), attempt \(attempt): still under \(panes) panes")
        }
        XCTFail("\(note): \(direction) didn't make pane \(panes)")
    }

    /// Opens the Pane actions menu and taps one of its items.
    private func openMenu(_ app: XCUIApplication, item name: String) {
        let actions = app.buttons["Pane actions"].firstMatch
        let item = app.buttons[name].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 15), "no Pane actions button for \(name)")
        actions.tap()
        // The first tap can be lost while the pane is still coming in.
        if !item.waitForExistence(timeout: 5) { actions.tap() }
        item.tapWhenSettled()
    }

    /// Puts the software keyboard away, if it is up.
    private func hideKeyboard(_ app: XCUIApplication) {
        // By identifier (KeyBar's "key.hideKeyboard"), so the key's wording can change.
        let hide = app.buttons.matching(identifier: "key.hideKeyboard").firstMatch
        guard hide.exists, hide.isHittable else { return }
        hide.tap()
        _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
    }

    /// Swipes the sidebar until the element is there to tap (rows off screen aren't in the list), first one way
    /// and then back the other.
    private func scrollSidebar(_ app: XCUIApplication, to element: XCUIElement, up: Bool = true) {
        for direction in [up, !up] {
            for _ in 0..<4 {
                if element.exists && element.isHittable { return }
                swipeSidebar(app, up: direction)
            }
        }
    }

    /// A swipe inside the sidebar, which is the window's leading quarter in landscape.
    private func swipeSidebar(_ app: XCUIApplication, up: Bool) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: up ? 0.7 : 0.3))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: up ? 0.3 : 0.7))
        from.press(forDuration: 0.05, thenDragTo: to)
    }

    /// The whole screen, upright in landscape too (`attachScreen`, ScreenShots.swift).
    private func attach(_ app: XCUIApplication, _ name: String) { attachScreen(name) }
}
