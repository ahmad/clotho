import XCTest

/// An idle agent and a wait's text as typed (clothod 0.1.39's `idle` and `plain_text`), against the Mac's dev
/// clothod with no fakes: a program typed into a pane says what Antigravity says (OSC 7501) and keeps running,
/// as an `idle` or a `blocked` ends with the program that reported it. Closing the Tab ends it.
final class IdleAgentUITests: XCTestCase {
    /// What the flagged wait asks, with the characters Markdown would take out. 30 bytes, so its base64 has no
    /// `=` padding to sit inside OSC 7501's `key=value` pairs.
    private static let ask = "Run **cargo test** in `tests`?"

    /// Antigravity prints `done` as it starts, having finished nothing: the daemon reads it as idle. The pane's
    /// header says "Idle" and offers no Resolve; the agent's row is under Working and reads "Idle"; nothing is
    /// badged and no banner comes. On the iPad the row is the sidebar's.
    func testIdleAntigravityReadsIdle() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()
        // Two appearances, and on the iPhone two trips to Settings.
        executionTimeAllowance = 360
        let actions = app.buttons["Pane actions"].firstMatch
        let badgeBefore = pad ? "" : badge(app)
        newPane(app)
        app.typeText("sh -c 'printf \"\\033]7501;state=done:app=antigravity\\007\"; sleep 300'\n")

        // The pane has an agent once the Briefing and Terminal choice shows.
        let modes = app.segmentedControls["paneModeToggle"]
        XCTAssertTrue(modes.waitForExistence(timeout: 15), "the pane has no agent after its program's OSC 7501 (a clothod before 0.1.38?)")
        // No banner: an idle agent is not news. (The test daemon's settle window is 0.3 s, so a `done` read as a
        // finished turn would have alerted by now.)
        XCTAssertFalse(banner.waitForExistence(timeout: 5), "a banner for an idle agent")
        // The terminal: nothing to resolve.
        XCTAssertFalse(app.descendants(matching: .any)["paneAgentBar"].exists, "the agent bar under an idle agent's terminal")
        XCTAssertFalse(app.buttons["paneBarResolve"].exists, "Resolve under an idle agent's terminal")

        // The briefing: its header's chip says Idle, never Done, and the composer has no Resolve.
        modes.buttons["Briefing"].tap()
        let briefing = app.descendants(matching: .any)["paneBriefingView"]
        XCTAssertTrue(briefing.waitForExistence(timeout: 5), "no briefing for the idle agent")
        XCTAssertTrue(briefing.staticTexts["Idle"].waitForExistence(timeout: 5), "the pane's header doesn't say Idle")
        XCTAssertFalse(briefing.staticTexts["Done"].exists, "the pane's header says Done for an idle agent")
        XCTAssertTrue(app.descendants(matching: .any)["promptComposerBar"].exists, "no composer under the briefing")
        XCTAssertFalse(app.buttons["briefingResolve"].exists, "Resolve in an idle agent's composer")
        XCTAssertFalse(app.buttons["paneBarResolve"].exists, "Resolve under an idle agent's briefing")
        appearance(app, "Light")
        attachScreen("idle antigravity pane light")
        appearance(app, "Dark")
        XCTAssertTrue(briefing.staticTexts["Idle"].exists, "the pane's header doesn't say Idle in dark")
        attachScreen("idle antigravity pane dark")

        let idle = app.buttons.matching(NSPredicate(format: "identifier == 'quietAgent' AND label CONTAINS '· Antigravity · Idle'")).firstMatch
        if pad {
            // The sidebar's Agents section: the row is under Working, which may be folded.
            hideKeyboard(app)
            let working = app.buttons["workingGroup"]
            scrollSidebar(app, to: working, up: false)
            XCTAssertTrue(working.waitForExistence(timeout: 10), "no Working group in the sidebar")
            let folded = working.value as? String == "collapsed"
            if folded {
                working.tap()
                wait(for: [expectation(for: NSPredicate(format: "value == 'expanded'"), evaluatedWith: working)], timeout: 5)
            }
            scrollSidebar(app, to: idle)
            XCTAssertTrue(idle.waitForExistence(timeout: 10), "no idle Antigravity row under Working in the sidebar")
            assertReadsIdle(app, idle)
            attachScreen("idle antigravity row dark")
            appearance(app, "Light")
            scrollSidebar(app, to: idle)
            attachScreen("idle antigravity row light")
            appearance(app, "System")
            if folded {
                scrollSidebar(app, to: working, up: false)
                working.tap()
            }
            closeTab(app)
            XCUIDevice.shared.orientation = .portrait
            return
        }

        // The Agents tab: under Working, reading Idle, with nothing to resolve or reply to, and no badge for it.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.showTab("Agents")
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 5))
        app.setWorkingAgents(expanded: true)
        app.revealAgent(idle)
        XCTAssertTrue(idle.waitForExistence(timeout: 10), "no idle Antigravity row under Working")
        assertReadsIdle(app, idle)
        XCTAssertEqual(badge(app), badgeBefore, "the idle agent changed the Agents tab's badge")
        attachScreen("idle antigravity row dark")
        assertNoResolveOrReply(app, on: idle)
        app.showTab("Settings")
        chooseAppearance(app, "Light")
        app.showTab("Agents")
        app.revealAgent(idle)
        XCTAssertTrue(idle.exists, "the idle row left the list")
        attachScreen("idle antigravity row light")
        app.showTab("Settings")
        chooseAppearance(app, "System")
        app.showTab("Agents")
        // The daemon looked at the pane's program a few times since: still idle, still no banner or badge.
        XCTAssertFalse(banner.exists, "a banner for an idle agent")
        XCTAssertEqual(badge(app), badgeBefore, "the idle agent changed the Agents tab's badge")

        // Close the Tab (which ends the program), and fold Working again for later tests.
        app.revealAgent(idle)
        idle.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        closeTab(app)
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 10))
        XCTAssertTrue(idle.waitForNonExistence(timeout: 10), "the closed Tab's row is still listed")
        app.setWorkingAgents(expanded: false)
    }

    /// A hook-reported Antigravity waits on what its program printed (OSC 7501 `blocked`): the daemon flags the
    /// text as the pane's output, so the row shows it as typed, stars and backticks included. Then the program
    /// says `idle` (the user answered there, and no turn started): the wait is over with no `running` at all, the
    /// row leaves Needs you for Working and reads "Idle", and Resolve and the badge go.
    func testFlaggedWaitAsTypedThenIdle() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("the iPhone's Agents tab") }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()
        executionTimeAllowance = 360
        let actions = app.buttons["Pane actions"].firstMatch
        let badgeBefore = badgeCount(app)
        newPane(app)

        // The program waits for this file before it says idle, so the test decides when the wait ends.
        let go = "/tmp/cki-ios-idle-go-\(Int.random(in: 1000...9999))"
        try? FileManager.default.removeItem(atPath: go)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: go) }
        let message = Data(Self.ask.utf8).base64EncodedString()
        XCTAssertFalse(message.contains("="), "the ask's base64 is padded")
        // The hook's report first (Antigravity's hooks have none for a wait), then the program's own blocked.
        app.typeText("sh -c '/tmp/cki-ios-bin/clothod report running --agent antigravity --session ios-idle-wait; sleep 1; "
                     + "printf \"\\033]7501;state=blocked:app=antigravity:msg=\(message)\\007\"; "
                     + "until [ -e \(go) ]; do sleep 0.2; done; "
                     + "printf \"\\033]7501;state=idle:app=antigravity\\007\"; sleep 300'\n")

        // In the pane: the wait docks the agent bar, with Resolve.
        let agentBar = app.descendants(matching: .any)["paneAgentBar"]
        XCTAssertTrue(agentBar.waitForExistence(timeout: 15), "no agent bar for the wait (a clothod before 0.1.38?)")
        XCTAssertTrue(app.buttons["paneBarResolve"].exists, "no Resolve in the wait's agent bar")
        // The app's own banner covers the navigation bar for a moment: let it go.
        if banner.waitForExistence(timeout: 4) { _ = banner.waitForNonExistence(timeout: 15) }
        // The briefing during the wait: the turn in progress shows the ask as typed, stars and backticks
        // included (drawn as Markdown it read "Run cargo test in tests?").
        let waitModes = app.segmentedControls["paneModeToggle"]
        XCTAssertTrue(waitModes.waitForExistence(timeout: 5), "no Briefing and Terminal choice on the waiting agent's pane")
        waitModes.buttons["Briefing"].tap()
        let cards = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'briefingTurnCard-'"))
        let askAsTyped = cards.staticTexts.matching(NSPredicate(format: "label == %@", Self.ask)).firstMatch
        XCTAssertTrue(askAsTyped.waitForExistence(timeout: 10),
                      "the briefing's turn card doesn't show the wait's text as typed: \(cards.firstMatch.exists ? cards.firstMatch.debugDescription : "no turn card")")
        appearance(app, "Light")
        XCTAssertTrue(askAsTyped.waitForExistence(timeout: 5), "the ask left the briefing in light")
        attachScreen("flagged wait pane light")
        appearance(app, "Dark")
        attachScreen("flagged wait pane dark")
        waitModes.buttons["Terminal"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.showTab("Agents")
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 5))

        // Needs you: the text as typed.
        let typed = NSPredicate(format: "label CONTAINS %@", Self.ask)
        let waiting = app.buttons.matching(identifier: "needsYouAgent").matching(typed).firstMatch
        app.revealAgent(waiting)
        XCTAssertTrue(waiting.waitForExistence(timeout: 10), "no row under Needs you with the wait's text as typed: \(Self.ask)")
        XCTAssertTrue(waiting.label.contains("· Antigravity · Needs you"), waiting.label)
        XCTAssertEqual(badgeCount(app), badgeBefore + 1, "the wait isn't in the Agents tab's badge")
        // "Workspace 7 ›": the row's place, which stays when its group changes.
        let place = (waiting.label.components(separatedBy: " ›").first ?? "") + " ›"
        app.showTab("Settings")
        chooseAppearance(app, "Light")
        app.showTab("Agents")
        app.revealAgent(waiting)
        attachScreen("waiting row markdown characters light")
        app.showTab("Settings")
        chooseAppearance(app, "Dark")
        app.showTab("Agents")
        app.revealAgent(waiting)
        XCTAssertTrue(waiting.exists, "the waiting row left Needs you by itself")
        attachScreen("waiting row markdown characters dark")
        app.showTab("Settings")
        chooseAppearance(app, "System")
        app.showTab("Agents")

        // The program says idle. Nothing reported `running` or `working` in between.
        XCTAssertTrue(FileManager.default.createFile(atPath: go, contents: nil), "couldn't write \(go)")
        XCTAssertTrue(waiting.waitForNonExistence(timeout: 15), "the wait is still under Needs you after the program's idle")
        app.setWorkingAgents(expanded: true)
        let idle = app.buttons.matching(NSPredicate(format: "identifier == 'quietAgent' AND label BEGINSWITH %@ AND label CONTAINS '· Antigravity · Idle'", place)).firstMatch
        app.revealAgent(idle)
        XCTAssertTrue(idle.waitForExistence(timeout: 10), "no idle row of \(place) under Working after the wait ended")
        assertReadsIdle(app, idle)
        XCTAssertFalse(idle.label.contains("Needs you"), idle.label)
        XCTAssertEqual(badgeCount(app), badgeBefore, "the ended wait is still in the Agents tab's badge")
        attachScreen("wait ended in idle")
        // The daemon looks at a pane's program once a second: still idle after a few looks.
        sleep(4)
        XCTAssertTrue(idle.exists, "the idle row left Working while its program runs")
        XCTAssertFalse(waiting.exists, "the ended wait came back to Needs you")

        // Its pane: no agent bar and no Resolve, in the terminal and in the briefing, whose header says Idle.
        idle.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        XCTAssertFalse(agentBar.waitForExistence(timeout: 2), "the agent bar is still docked after the wait ended")
        XCTAssertFalse(app.buttons["paneBarResolve"].exists, "Resolve under the pane after the wait ended")
        let modes = app.segmentedControls["paneModeToggle"]
        XCTAssertTrue(modes.waitForExistence(timeout: 5), "no Briefing and Terminal choice on the agent's pane")
        modes.buttons["Briefing"].tap()
        let briefing = app.descendants(matching: .any)["paneBriefingView"]
        XCTAssertTrue(briefing.waitForExistence(timeout: 5), "no briefing for the idle agent")
        XCTAssertTrue(briefing.staticTexts["Idle"].waitForExistence(timeout: 5), "the pane's header doesn't say Idle after the wait ended")
        // The turn the wait was in has nothing to show (no prompt, no reply): no card reading only "Turn 1" and a duration.
        sleep(2)
        let emptyCard = briefing.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Turn '")).firstMatch
        XCTAssertFalse(emptyCard.exists, "a turn card with nothing in it under the Idle header: \(emptyCard.exists ? emptyCard.label : "")")
        XCTAssertFalse(app.buttons["briefingResolve"].exists, "Resolve in the composer after the wait ended")
        XCTAssertFalse(app.buttons["paneBarResolve"].exists, "Resolve under the briefing after the wait ended")
        attachScreen("wait ended in idle, pane")

        // Close the Tab (which ends the program), and fold Working again for later tests.
        closeTab(app)
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 10))
        app.setWorkingAgents(expanded: false)
    }

    /// The "Local Mac (dev)" daemon's own shell finds no agent CLI: a test pane can't start a real `agy`,
    /// `claude`, `codex` or `copilot`. (build.sh checks a model of that shell; this asks the shell itself.) The
    /// shell writes what it found to a file on the Mac, where the daemon and the simulator both are: the
    /// terminal's own text isn't readable from a UI test.
    func testNoAgentCLIOnATestPanesPath() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad { XCUIDevice.shared.orientation = .landscapeLeft }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()
        newPane(app)
        let file = "/tmp/cki-ios-path-proof-\(Int.random(in: 1000...9999))"
        let leftovers = [file, file + ".tmp"]
        for path in leftovers { try? FileManager.default.removeItem(atPath: path) }
        addTeardownBlock { for path in leftovers { try? FileManager.default.removeItem(atPath: path) } }
        app.typeText("clear; { command -v agy claude codex copilot; echo resolved=$?; } > \(file).tmp 2>&1; mv \(file).tmp \(file); cat \(file)\n")
        var found: String?
        let deadline = Date().addingTimeInterval(15)
        while found == nil, Date() < deadline {
            found = try? String(contentsOfFile: file, encoding: .utf8)
            if found == nil { usleep(200_000) }
        }
        sleep(1)
        attachScreen("no agent CLI on a test pane's PATH")
        let lines = (found ?? "").split(separator: "\n").map(String.init)
        XCTAssertNotNil(found, "the pane's shell never wrote \(file)")
        // No path before it, and `command -v` found none of the four.
        XCTAssertEqual(lines, ["resolved=1"], "a test pane's shell resolves an agent CLI")
        closeTab(app)
        if pad { XCUIDevice.shared.orientation = .portrait }
    }

    // MARK: What idle looks like

    /// The row says Idle after its agent's name and never Done. Its identifier (`quietAgent`) is Working's.
    private func assertReadsIdle(_ app: XCUIApplication, _ row: XCUIElement) {
        XCTAssertEqual(row.identifier, "quietAgent", "an idle agent isn't under Working")
        XCTAssertTrue(row.label.contains("· Idle"), row.label)
        XCTAssertFalse(row.label.contains("Done"), row.label)
        // No Resolve or Reply button on the row's card (a Needs you or Done card has them right under its text).
        let inline = app.buttons.matching(NSPredicate(format: "identifier IN {'resolveAgent', 'replyAgent'}")).allElementsBoundByIndex
        let card = row.frame
        let onCard = inline.filter { $0.frame.minY >= card.minY && $0.frame.minY < card.maxY + 30 }
        XCTAssertTrue(onCard.isEmpty, "Resolve or Reply on an idle agent's row")
    }

    /// No Resolve in the swipe from the trailing edge (where Mute is), and no Reply in the one from the leading
    /// edge (beside Pin). Each swipe is taken back the way it came, which puts its actions away.
    private func assertNoResolveOrReply(_ app: XCUIApplication, on row: XCUIElement) {
        let resolve = app.buttons.matching(NSPredicate(format: "label == 'Resolve' AND identifier != 'resolveAgent'")).firstMatch
        let reply = app.buttons.matching(NSPredicate(format: "label == 'Reply' AND identifier != 'replyAgent'")).firstMatch
        let mute = app.buttons["Mute"].firstMatch
        let pin = app.buttons["Pin"].firstMatch
        row.swipeLeft()
        XCTAssertTrue(mute.waitForExistence(timeout: 3), "the trailing swipe showed no actions")
        XCTAssertFalse(resolve.exists, "Resolve in the swipe of an idle agent's row")
        row.swipeRight()
        _ = mute.waitForNonExistence(timeout: 2)
        row.swipeRight()
        XCTAssertTrue(pin.waitForExistence(timeout: 3), "the leading swipe showed no actions")
        XCTAssertFalse(reply.exists, "Reply in the swipe of an idle agent's row")
        row.swipeLeft()
        _ = pin.waitForNonExistence(timeout: 2)
    }

    /// The system's banner for one of the app's notifications.
    private var banner: XCUIElement {
        XCUIApplication(bundleIdentifier: "com.apple.springboard").descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'NotificationShortLookView'")).firstMatch
    }

    /// The Agents tab's badge as the tab bar says it; empty without one.
    private func badge(_ app: XCUIApplication) -> String {
        let tab = app.tabBars.buttons["Agents"]
        XCTAssertTrue(tab.waitForExistence(timeout: 30), "no Agents tab")
        return tab.value as? String ?? ""
    }

    /// The badge's count; 0 without a badge.
    private func badgeCount(_ app: XCUIApplication) -> Int {
        Int(badge(app).components(separatedBy: CharacterSet.decimalDigits.inverted).first { !$0.isEmpty } ?? "") ?? 0
    }

    // MARK: Panes

    /// A new Workspace, with its pane open and taking keys: from Machines on the iPhone, from the sidebar's
    /// Overview on the iPad (as IPadUITests does it).
    private func newPane(_ app: XCUIApplication) {
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        let actions = app.buttons["Pane actions"].firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad {
            let overview = app.buttons.containing(.staticText, identifier: "Overview").firstMatch
            XCTAssertTrue(overview.waitForExistence(timeout: 30), "no Overview in the sidebar")
            hideKeyboard(app)
            scrollSidebar(app, to: overview)
            overview.tap()
            XCTAssertTrue(newWorkspace.waitForExistence(timeout: 15), "Overview didn't show the machine")
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 15)
            XCTAssertTrue(actions.waitForNonExistence(timeout: 10), "a pane is still showing beside the Overview")
        } else {
            XCTAssertTrue(app.navigationBars["Machines"].waitForExistence(timeout: 30), "UI tests start on Machines")
            XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
            wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        }
        newWorkspace.tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 30), "the new Workspace's pane didn't open")
        sleep(2)
    }

    /// Light, Dark or System from the open pane's menu, as on either device (the iPad has no Settings tab).
    private func appearance(_ app: XCUIApplication, _ choice: String) {
        openMenu(app, item: "Appearance")
        let item = app.buttons[choice].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no \(choice) under Appearance")
        item.tap()
        XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 10))
        sleep(1)
    }

    /// Closes the open pane's Tab, which takes the pane's menu button with it; a menu tap that didn't take is
    /// tried again.
    private func closeTab(_ app: XCUIApplication) {
        let actions = app.buttons["Pane actions"].firstMatch
        for _ in 1...3 {
            openMenu(app, item: "Close tab")
            if actions.waitForNonExistence(timeout: 10) { break }
        }
        XCTAssertFalse(actions.exists, "Close tab didn't close the Tab")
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

    // MARK: The iPad's sidebar (as IPadUITests does it)

    /// Puts the software keyboard away, if it is up (KeyBar's "key.hideKeyboard").
    private func hideKeyboard(_ app: XCUIApplication) {
        let hide = app.buttons.matching(identifier: "key.hideKeyboard").firstMatch
        guard hide.exists, hide.isHittable else { return }
        hide.tap()
        _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
    }

    /// Swipes the sidebar until the element is there to tap (rows off screen aren't in the list), first one way
    /// and then back the other.
    private func scrollSidebar(_ app: XCUIApplication, to element: XCUIElement, up: Bool = true, swipes: Int = 8) {
        for (direction, count) in [(up, swipes), (!up, 2 * swipes)] {
            for _ in 0..<count {
                if element.exists && element.isHittable { return }
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: direction ? 0.7 : 0.3))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: direction ? 0.3 : 0.7))
                from.press(forDuration: 0.05, thenDragTo: to)
            }
        }
    }
}
