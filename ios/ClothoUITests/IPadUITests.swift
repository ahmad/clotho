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
    /// it runs against any clothod): its row in the sidebar stays a row, with the question as its summary and
    /// nothing to answer it with, and opens the Pane. The Pane's bar, beside the sidebar, has the options, none
    /// over another, and a tap on one there is one send. Screenshots in light and in dark, then of a long
    /// question and of one that can only be read.
    /// (Named to run after testSidebarShowsAntigravity, which ends with no agents listed.)
    func testSidebarShowsPickerQuestion() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        XCUIDevice.shared.orientation = .landscapeLeft
        // Three launches, and the appearance changed six times.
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

        let bar = app.descendants(matching: .any)["paneAgentBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "no bar under the Pane for the question")
        let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
        let log = app.descendants(matching: .any).matching(identifier: "fakeAnswerLog").firstMatch

        // The sidebar's row: the question, and nothing of the answer panel.
        scrollSidebar(app, to: row)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no Antigravity row in the sidebar")
        XCTAssertTrue(row.label.contains("Which test option would you like to pick?"), "the sidebar's row doesn't ask the question: \(row.label)")
        XCTAssertEqual(answerPartsOutsideTheBar(app, bar), [], "answer controls in the sidebar")

        // The Pane's bar: the three options in order, each a button, none over another, and a Write-in field
        // one line tall.
        var above = revealInBar(app, "answerPrompt")
        XCTAssertNotNil(above, "no question in the Pane's bar")
        for index in 1...3 {
            guard let option = revealInBar(app, "answerOption-\(index)") else {
                XCTFail("no option \(index) in the Pane's bar")
                continue
            }
            XCTAssertEqual(option.elementType, .button, "option \(index) in the bar isn't a button")
            XCTAssertGreaterThanOrEqual(option.frame.height, 39.5, "option \(index) is too small to tap")
            if let above, above.exists {
                XCTAssertGreaterThanOrEqual(option.frame.minY, above.frame.maxY - 0.5,
                                            "option \(index) (\(option.frame)) lies over what is above it (\(above.frame))")
            }
            if index == 1 { XCTAssertTrue(option.label.contains("Recommended"), "option 1 doesn't say Recommended: \(option.label)") }
            above = option
        }
        XCTAssertNotNil(revealInBar(app, "answerSkip"), "no Skip Question in the Pane's bar")
        if let field = revealInBar(app, "answerWriteInField") {
            XCTAssertLessThanOrEqual(field.frame.height, 60, "the Write-in field is \(field.frame.height) pt tall")
        } else {
            XCTFail("no Write-in field in the Pane's bar")
        }
        for choice in ["Light", "Dark"] {
            appearance(app, choice)
            hideKeyboard(app)
            _ = revealInBar(app, "answerOption-1")
            attach(app, "ipad answer options \(choice.lowercased())")
        }

        // One tap in the bar, one send; the bar says the answer went, and the sidebar still has no controls.
        XCTAssertFalse(log.exists, "something was sent before any tap: \(log.exists ? log.label : "")")
        if let second = revealInBar(app, "answerOption-2") {
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: second)], timeout: 10)
            second.tap()
            XCTAssertTrue(log.waitForExistence(timeout: 10), "the tap sent nothing")
            XCTAssertEqual(log.label, "sent 1: option 2")
            XCTAssertEqual(revealInBar(app, "answerNote")?.label, "Answered. Waiting for Antigravity.", "the bar doesn't say the answer went")
            let stillOn = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answerOption-' OR identifier == 'answerSkip'"))
                .allElementsBoundByIndex.filter { $0.exists && $0.isEnabled }.map(\.identifier)
            XCTAssertEqual(stillOn, [], "an answered question still takes an answer")
            sleep(1)
            XCTAssertEqual(log.label, "sent 1: option 2", "more than one send for one tap")
            XCTAssertEqual(answerPartsOutsideTheBar(app, bar), [], "answer controls in the sidebar after an answer")
            attach(app, "ipad answer options answered dark")
        }
        appearance(app, "System")

        // A long question with six long options, and one that can only be read: the same Pane, launched again
        // with another scenario. Its row in the sidebar opens the Pane.
        for scenario in ["long", "viewonly"] {
            app.terminate()
            app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", scenario]
            app.launch()
            XCTAssertTrue(overview.waitForExistence(timeout: 30), "\(scenario): no sidebar after a relaunch")
            hideKeyboard(app)
            scrollSidebar(app, to: row)
            XCTAssertTrue(row.waitForExistence(timeout: 15), "\(scenario): no Antigravity row in the sidebar")
            // A row, however long the question: about the height of any other agent's.
            XCTAssertLessThanOrEqual(row.frame.height, 140, "\(scenario): the sidebar's row is \(row.frame.height) pt tall")
            row.tap()
            XCTAssertTrue(actions.waitForExistence(timeout: 15), "\(scenario): the row didn't open the Pane beside the sidebar")
            hideKeyboard(app)
            XCTAssertTrue(bar.waitForExistence(timeout: 15), "\(scenario): no bar under the Pane for the question")
            XCTAssertEqual(answerPartsOutsideTheBar(app, bar), [], "\(scenario): answer controls in the sidebar")
            guard let first = revealInBar(app, "answerOption-1") else {
                XCTFail("\(scenario): no option in the Pane's bar")
                continue
            }
            if scenario == "long" {
                XCTAssertGreaterThanOrEqual(first.label.count, 100, "the long option was cut: \(first.label)")
                var above: XCUIElement? = first
                for index in 2...6 {
                    let option = revealInBar(app, "answerOption-\(index)")
                    XCTAssertNotNil(option, "long: no option \(index) in the Pane's bar")
                    if let option, let above, above.exists {
                        XCTAssertGreaterThanOrEqual(option.frame.minY, above.frame.maxY - 0.5,
                                                    "long: option \(index) (\(option.frame)) lies over option \(index - 1) (\(above.frame))")
                    }
                    above = option
                }
                XCTAssertEqual(revealInBar(app, "answerMoreOptions")?.label, "2 more options in the terminal")
                attach(app, "ipad answer long, end")
            } else {
                XCTAssertNotEqual(first.elementType, .button, "a view-only option is a button")
                XCTAssertEqual(revealInBar(app, "answerNote")?.label, "Answer in the terminal")
                XCTAssertEqual(app.buttons.matching(identifier: "answerSkip").count, 0, "Skip Question on a question that can only be read")
            }
            for choice in ["Light", "Dark"] {
                appearance(app, choice)
                hideKeyboard(app)
                _ = revealInBar(app, "answerOption-1")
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

    /// The user's own two questions, a step at a time (`-FakeAgentAnswer steps`, a machine with
    /// `agent.answer.steps`): the Pane's bar beside the sidebar says "Question 1 of 2" and answers it with a tap;
    /// then "Question 2 of 2" with boxes to tick and Submit All Answers. The sidebar's row only ever shows the
    /// question. Then a step that takes only Skip from here, and one whose list isn't on the Pane's screen.
    /// Screenshots of each in light and in dark.
    /// (Named to run after testSidebarShowsPickerQuestion, which closes its tab.)
    func testSteppedPickerOnIPad() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        XCUIDevice.shared.orientation = .landscapeLeft
        // Three launches, and the appearance changed eight times.
        executionTimeAllowance = 720
        let app = XCUIApplication()
        // A long gap between the questions: on the iPad each query of the bar (with the sidebar's rows) takes a
        // second or more, and the note and the controls between the questions are checked before question 2 is up.
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", "steps", "-FakeStepGap", "8"]
        app.launch()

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

        let bar = app.descendants(matching: .any)["paneAgentBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "no bar under the Pane for the question")
        let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
        let log = app.descendants(matching: .any).matching(identifier: "fakeAnswerLog").firstMatch
        let position = app.descendants(matching: .any).matching(identifier: "answerPosition").firstMatch
        func enabledControls() -> [String] {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'answerOption-' OR identifier IN {'answerSkip', 'answerSubmit', 'answerWriteInSend'}"))
                .allElementsBoundByIndex.filter { $0.exists && $0.isEnabled }.map(\.identifier)
        }
        func waitFor(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() > deadline { return false }
                usleep(200_000)
            }
            return true
        }

        // The sidebar's row: the question, and nothing of the answer panel.
        scrollSidebar(app, to: row)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no Antigravity row in the sidebar")
        XCTAssertTrue(row.label.contains("What editor theme do you prefer?"), "the sidebar's row doesn't ask the question: \(row.label)")
        XCTAssertEqual(answerPartsOutsideTheBar(app, bar), [], "answer controls in the sidebar")

        // Question 1 of 2: three option buttons.
        XCTAssertTrue(waitFor(15) { position.exists && position.label == "Question 1 of 2" }, "the bar doesn't say question 1 of 2")
        XCTAssertNotNil(revealInBar(app, "answerPrompt"), "no question in the Pane's bar")
        for index in 1...3 {
            let option = revealInBar(app, "answerOption-\(index)")
            XCTAssertEqual(option?.elementType, .button, "option \(index) in the bar isn't a button")
        }
        XCTAssertNotNil(revealInBar(app, "answerWriteInField"), "no Write-in field on question 1")
        for choice in ["Light", "Dark"] {
            appearance(app, choice)
            hideKeyboard(app)
            _ = revealInBar(app, "answerPosition")
            attach(app, "ipad answer steps question 1 of 2 \(choice.lowercased())")
        }
        XCTAssertFalse(log.exists, "something was sent before any tap: \(log.exists ? log.label : "")")
        if let first = revealInBar(app, "answerOption-1") {
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: first)], timeout: 10)
            first.tap()
            XCTAssertTrue(log.waitForExistence(timeout: 10), "the tap sent nothing")
            XCTAssertEqual(log.label, "sent 1: option 1 #1")
            XCTAssertEqual(revealInBar(app, "answerNote")?.label,
                           "Answer sent. The next question shows here once it's up in the terminal.", "the bar doesn't say question 2 is coming")
            XCTAssertEqual(enabledControls(), [], "something takes a tap between the questions")
        } else {
            XCTFail("no option 1 in the Pane's bar")
        }

        // Question 2 of 2: boxes, two ticked, and Submit All Answers.
        XCTAssertTrue(waitFor(25) { position.exists && position.label == "Question 2 of 2" }, "question 2 never came to the bar")
        XCTAssertEqual(answerPartsOutsideTheBar(app, bar), [], "answer controls in the sidebar on question 2")
        for index in [2, 3] {
            guard let option = revealInBar(app, "answerOption-\(index)") else {
                XCTFail("no box for option \(index)")
                continue
            }
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: option)], timeout: 10)
            option.tap()
            XCTAssertTrue(waitFor(5) { option.value as? String == "checked" }, "option \(index) didn't tick")
        }
        let submit = revealInBar(app, "answerSubmit")
        XCTAssertEqual(submit?.label, "Submit All Answers")
        XCTAssertEqual(submit?.isEnabled, true, "Submit All Answers is off with two options ticked")
        XCTAssertEqual(log.label, "sent 1: option 1 #1", "a tick sent something")
        for choice in ["Light", "Dark"] {
            appearance(app, choice)
            hideKeyboard(app)
            _ = revealInBar(app, "answerSubmit")
            attach(app, "ipad answer steps question 2 of 2 ticked \(choice.lowercased())")
        }
        if let submit = revealInBar(app, "answerSubmit") {
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: submit)], timeout: 10)
            submit.tap()
            XCTAssertTrue(waitFor(10) { log.label == "sent 2: options 2,3 #2" }, "Submit sent \(log.label)")
            XCTAssertTrue(waitFor(10) { revealInBar(app, "answerNote")?.label == "All answers sent. Waiting for Antigravity." },
                          "the bar doesn't say all answers went")
            XCTAssertEqual(enabledControls(), [], "an answered call still takes an answer")
            XCTAssertEqual(answerPartsOutsideTheBar(app, bar), [], "answer controls in the sidebar after the answers")
        }
        appearance(app, "System")

        // A step that takes only Skip, and one whose list isn't on the Pane's screen: the same Pane, launched again
        // with another scenario. Its row in the sidebar opens the Pane.
        let notes = [
            "steps-skiponly": "Finish this one in the terminal: an option is already ticked there, or the Pane is too short to show them all. Untick it there to answer here, or skip.",
            "steps-pagenotshowing": "This question is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller.",
        ]
        for scenario in ["steps-skiponly", "steps-pagenotshowing"] {
            app.terminate()
            app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", scenario]
            app.launch()
            XCTAssertTrue(overview.waitForExistence(timeout: 30), "\(scenario): no sidebar after a relaunch")
            hideKeyboard(app)
            scrollSidebar(app, to: row)
            XCTAssertTrue(row.waitForExistence(timeout: 15), "\(scenario): no Antigravity row in the sidebar")
            row.tap()
            XCTAssertTrue(actions.waitForExistence(timeout: 15), "\(scenario): the row didn't open the Pane beside the sidebar")
            hideKeyboard(app)
            XCTAssertTrue(bar.waitForExistence(timeout: 15), "\(scenario): no bar under the Pane for the question")
            XCTAssertEqual(answerPartsOutsideTheBar(app, bar), [], "\(scenario): answer controls in the sidebar")
            let first = revealInBar(app, "answerOption-1")
            XCTAssertNotNil(first, "\(scenario): option 1 isn't there to read")
            XCTAssertNotEqual(first?.elementType, .button, "\(scenario): an option to read is a button")
            if scenario == "steps-skiponly" {
                XCTAssertEqual(position.label, "Question 2 of 2")
                XCTAssertEqual(revealInBar(app, "answerSkipOnly")?.label, notes[scenario])
                let skip = revealInBar(app, "answerSkip")
                XCTAssertNotNil(skip, "\(scenario): no Skip Question")
                if let skip {
                    wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: skip)], timeout: 10)
                }
                XCTAssertEqual(enabledControls(), ["answerSkip"], "\(scenario): more than Skip takes a tap")
            } else {
                XCTAssertEqual(revealInBar(app, "answerNote")?.label, notes[scenario])
                sleep(1)
                XCTAssertEqual(enabledControls(), [], "\(scenario): something takes a tap")
            }
            for choice in ["Light", "Dark"] {
                appearance(app, choice)
                hideKeyboard(app)
                _ = revealInBar(app, scenario == "steps-skiponly" ? "answerSkipOnly" : "answerNote")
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

    /// The answer panel's rule on the iPad (`assertAPressMovesNothing`, AnswerLayoutProbe.swift): between a press and the
    /// next step nothing that can be pressed moves, and the note and Open Pane (the Briefing's) stay on screen. Question 2
    /// of `steps-refused` (a tick, then Submit All Answers) and question 1 of `steps-refused1` (the lowest option), each
    /// refused `not_showing` and pressed again, on the Pane's bar and the Briefing's beside the sidebar: in landscape
    /// and upright at the usual text size (the panel within its 400 pt), and in landscape at Accessibility L. Each path
    /// on a new launch, so each starts with nothing sent. Screenshots of each.
    /// (Named to run after testSteppedPickerOnIPad.)
    func testSteppedPickerPressMovesNothingOnIPad() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        executionTimeAllowance = 1500
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", "steps-refused"]
        app.launch()
        let overview = app.buttons.containing(.staticText, identifier: "Overview").firstMatch
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        let actions = app.buttons["Pane actions"].firstMatch
        let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
        let bar = app.descendants(matching: .any)["paneAgentBar"]
        XCTAssertTrue(overview.waitForExistence(timeout: 30), "no Overview in the sidebar")
        hideKeyboard(app)
        scrollSidebar(app, to: overview)
        overview.tap()
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 15), "Overview didn't show the machine")
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 15)
        newWorkspace.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 30), "the new tab didn't open beside the sidebar")
        app.terminate()

        let large = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        let paths: [(scenario: String, briefing: Bool, upright: Bool, size: String, extra: [String])] = [
            ("steps-refused", false, false, "usual text", []),
            ("steps-refused", true, false, "usual text", []),
            ("steps-refused1", false, false, "usual text", []),
            ("steps-refused1", true, false, "usual text", []),
            ("steps-refused", false, true, "usual text", []),
            ("steps-refused1", true, true, "usual text", []),
            ("steps-refused", true, false, "large text", large),
            ("steps-refused1", false, false, "large text", large),
        ]
        for path in paths {
            let single = path.scenario == "steps-refused1"
            let place = "iPad, question \(single ? 1 : 2), \(path.briefing ? "the Briefing's" : "the Pane's") bar, "
                + "\(path.upright ? "upright" : "landscape"), \(path.size)"
            // Opened from the sidebar in landscape, where the sidebar is beside the Pane.
            XCUIDevice.shared.orientation = .landscapeLeft
            app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", path.scenario, "-FakeAgentBriefing", "YES"]
                + AnswerLayoutProbe.gated + path.extra
            app.launch()
            if !actions.waitForExistence(timeout: 5) {
                hideKeyboard(app)
                scrollSidebar(app, to: row)
                XCTAssertTrue(row.waitForExistence(timeout: 15), "\(place): no Antigravity row in the sidebar")
                row.tap()
                XCTAssertTrue(actions.waitForExistence(timeout: 15), "\(place): the row didn't open the Pane")
            }
            hideKeyboard(app)
            if path.briefing {
                let modes = app.segmentedControls["paneModeToggle"]
                XCTAssertTrue(modes.waitForExistence(timeout: 10), "\(place): no Briefing and Terminal choice")
                modes.buttons["Briefing"].tap()
                XCTAssertTrue(app.descendants(matching: .any)["paneBriefingView"].waitForExistence(timeout: 5), "\(place): no Briefing")
            }
            if path.upright {
                XCUIDevice.shared.orientation = .portrait
                let window = app.windows.firstMatch
                let deadline = Date().addingTimeInterval(10)
                while window.frame.width > window.frame.height, Date() < deadline { usleep(200_000) }
            }
            sleep(1)
            XCTAssertTrue(bar.waitForExistence(timeout: 15), "\(place): no bar under the Pane for the question")
            assertAPressMovesNothing(app, in: bar, single: single, openPane: path.briefing,
                                     limit: path.extra.isEmpty ? 400 : nil, place: place)
            app.terminate()
        }

        // The tab: closed from the Pane, in landscape.
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", "steps-refused"]
        app.launch()
        if !actions.waitForExistence(timeout: 5) {
            hideKeyboard(app)
            scrollSidebar(app, to: row)
            row.tap()
            XCTAssertTrue(actions.waitForExistence(timeout: 15), "the row didn't open the Pane to close it")
        }
        for attempt in 1...3 {
            openMenu(app, item: "Close tab")
            if actions.waitForNonExistence(timeout: 10) { break }
            attach(app, "attempt \(attempt): tab still open")
        }
        XCTAssertFalse(actions.exists, "Close tab didn't close the tab")
    }

    /// The Write-in's keyboard goes only to the terminal of the Pane the screen shows and focuses: a Tab split in two,
    /// both Panes' made-up agents asking (`-FakeAgentAnswer options`); the user types in Pane 1's Write-in and moves
    /// the focus to Pane 2, by the Pane strip, by Command-] (Next Pane) and by Command-Option-Right. Pane 1's bar goes
    /// with its focus. The keyboard is then Pane 2's terminal's or nobody's (never a Write-in's), and what is typed
    /// next never reaches Pane 1's shell: each shell tells itself apart by writing its `$CLOTHO_PANE` to a file.
    /// (Named to run last: it closes its tab.)
    func testWriteInKeyboardStaysWithTheFocusedPane() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("needs an iPad simulator") }
        executionTimeAllowance = 600
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let dir = "/tmp/cki-ios-keys"
        try? FileManager.default.removeItem(atPath: dir)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func written(_ name: String, timeout: TimeInterval = 10) -> String? {
            let deadline = Date().addingTimeInterval(timeout)
            repeat {
                if let text = try? String(contentsOfFile: "\(dir)/\(name)", encoding: .utf8),
                   text.hasSuffix("\n") { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
                usleep(200_000)
            } while Date() < deadline
            return nil
        }
        func hasKeyboard(_ element: XCUIElement) -> Bool {
            element.exists && (element.value(forKey: "hasKeyboardFocus") as? Bool ?? false)
        }

        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", "options"]
        app.launch()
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
        sleep(2)
        // Pane 1's shell, before the split: which Pane it is.
        app.typeText("echo \"$CLOTHO_PANE\" > \(dir)/first\n")
        let first = written("first")
        XCTAssertNotNil(first, "Pane 1's shell wrote nothing")
        split(app, "Split right", panes: 2, note: "keyboard")

        let one = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '1 '")).firstMatch
        let two = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '2 '")).firstMatch
        let field = app.descendants(matching: .any).matching(identifier: "answerWriteInField").firstMatch
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        func selected(_ chip: XCUIElement) -> Bool {
            XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: chip)],
                             timeout: 10) == .completed
        }
        for (way, name) in [("the Pane strip", "strip"), ("Command-]", "next"), ("Command-Option-Right", "arrow")] {
            // Pane 1 focused, its bar's Write-in typed in.
            XCTAssertTrue(one.waitForExistence(timeout: 10), "\(way): no Pane 1 in the Pane strip")
            one.tap()
            XCTAssertTrue(selected(one), "\(way): Pane 1 never took the focus")
            sleep(1)
            hideKeyboard(app)
            guard let input = revealInBar(app, "answerWriteInField") else {
                XCTFail("\(way): no Write-in in Pane 1's bar")
                continue
            }
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: input)], timeout: 15)
            input.tap()
            input.typeText("zq")
            XCTAssertTrue(hasKeyboard(input), "\(way): Pane 1's Write-in doesn't have the keyboard")

            // The focus to Pane 2, without touching Pane 1's terminal.
            switch way {
            case "the Pane strip": two.tap()
            case "Command-]": app.typeKey("]", modifierFlags: .command)
            default: app.typeKey(.rightArrow, modifierFlags: [.command, .option])
            }
            XCTAssertTrue(selected(two), "\(way): Pane 2 never took the focus")
            // Every hand-off waits a turn of the main queue, and the split's own a turn: well past both.
            sleep(2)
            attach(app, "ipad write-in keyboard after \(way)")
            XCTAssertFalse(hasKeyboard(field), "\(way): a Write-in has the keyboard after the focus moved")

            // Whatever has the keyboard now takes a line: never Pane 1's shell.
            if focused.exists {
                app.typeText("echo \"$CLOTHO_PANE\" > \(dir)/after-\(name)\n")
                let pane = written("after-\(name)")
                XCTAssertNotNil(pane, "\(way): the line typed after the focus moved reached no shell")
                if let pane, let first {
                    XCTAssertNotEqual(pane, first, "\(way): what was typed in Pane 2 reached Pane 1's shell")
                }
            }
        }

        hideKeyboard(app)
        for attempt in 1...3 {
            openMenu(app, item: "Close tab")
            if actions.waitForNonExistence(timeout: 10) { break }
            attach(app, "attempt \(attempt): tab still open")
        }
        XCTAssertFalse(actions.exists, "Close tab didn't close the tab")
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

    /// The identifiers of everything the answer panel draws that isn't inside the Pane's bar: the sidebar's rows
    /// show the question and hold none of it.
    private func answerPartsOutsideTheBar(_ app: XCUIApplication, _ bar: XCUIElement) -> [String] {
        let parts = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'answerOption-' OR identifier IN {'agentAnswerPanel', 'answerPrompt', 'answerWriteInField', "
                + "'answerWriteInSend', 'answerSkip', 'answerNote', 'answerMoreOptions', 'answerOpenPane', 'answerPosition', "
                + "'answerSubmit', 'answerSubmitsAll', 'answerSkipOnly', 'answerWriteInTerminal'}"))
        let area = bar.exists ? bar.frame : .zero
        return parts.allElementsBoundByIndex
            .filter { $0.exists && !$0.frame.isEmpty && ($0.frame.midX < area.minX || $0.frame.midX > area.maxX) }
            .map(\.identifier)
    }

    /// The element with this identifier in the Pane's bar, with the bar's panel scrolled until the element's
    /// middle is in it; nil when there is none. Short, slow drags held at their end, so the panel doesn't coast,
    /// and none for an element already in view.
    private func revealInBar(_ app: XCUIApplication, _ identifier: String) -> XCUIElement? {
        let target = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        guard target.waitForExistence(timeout: 5) else { return nil }
        let panel = app.descendants(matching: .any).matching(identifier: "agentAnswerPanel").firstMatch
        let bar = app.descendants(matching: .any)["paneAgentBar"]
        // The panel's question and options scroll; Submit, Skip and the note sit under them, in view.
        let scroll = app.scrollViews.matching(identifier: "answerPanelScroll").firstMatch
        if scroll.exists, !scroll.descendants(matching: .any).matching(identifier: identifier).firstMatch.exists,
           panel.exists, panel.frame.contains(CGPoint(x: target.frame.midX, y: target.frame.midY)) {
            return target
        }
        for _ in 0..<24 {
            let area = scroll.exists ? scroll : (panel.exists ? panel : bar)
            guard area.exists, !target.frame.isEmpty else { return target }
            if area.frame.contains(CGPoint(x: target.frame.midX, y: target.frame.midY)) { return target }
            let step = max(-100, min(100, target.frame.midY - area.frame.midY))
            let middle = area.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            middle.withOffset(CGVector(dx: 0, dy: step / 2))
                .press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -step / 2)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        return target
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
