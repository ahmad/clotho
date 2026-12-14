import XCTest

/// Answering the question an Antigravity agent's picker shows (`agent.answer`, clothod 0.1.40), from the Pane's
/// bar, the triage deck and the Briefing. The Agents row only shows the question and opens the Pane.
///
/// Most tests use made-up agents (`-FakeAgents YES -FakeAgentAnswer <scenario>`, DEBUG builds): every Pane without
/// an agent gets a hook-reported Antigravity that asks with its picker, and answers go to a made-up sender that
/// shows what it was told as `fakeAnswerLog` ("sent 2: option 1"). They run against any clothod, the released one
/// included, since nothing reaches the daemon.
///
/// The end-to-end tests (`testEndToEnd…`) answer through the Mac's dev clothod: a stand-in for `agy`
/// (`scripts/fake-agy`, which `build.sh test` copies to `/tmp/cki-ios-agy`) runs in a Pane, reports the question
/// through clothod's own hook and draws the picker; the option tapped on the phone must arrive there as its key.
/// They skip unless `build.sh` found `agent.answer` in the tested clothod (`/tmp/cki-ios-agy/has-answer`).
///
/// Each test uses a Pane of its own: a Pane's attention rises at most three times in 20 s.
final class AgentAnswerUITests: XCTestCase {
    /// What the made-up `options` scenario asks: the question the user's agy asked.
    private static let question = "Which test option would you like to pick?"
    private static let titles = ["Option A – everything looks good", "Option B – testing another choice", "Option C – just checking the layout"]
    /// What the stand-in's `ask.json` asks (the picker page of clothod's and the Mac's own tests).
    private static let standInQuestion = "Which database should the notes app use?"
    private static let standInTitles = ["SQLite", "PostgreSQL", "Plain JSON files"]
    private static let answered = "Answered. Waiting for Antigravity."
    private static let inTheTerminal = "Answer in the terminal"
    private static let notShowing = "The question isn't on the Pane's screen right now. Try again once it is, or answer it in the terminal."
    private static let changed = "This question was already answered or is gone."
    private static let writeInRefused = "The Write-in can't be sent from here. Type it in the terminal."
    private static let standIn = "/tmp/cki-ios-agy"

    override func setUpWithError() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("the iPhone's surfaces (the iPad's are in IPadUITests)") }
    }

    // MARK: Made-up agents: answering

    /// The Agents row stays a row: the question is its summary, with nothing to answer it there (no option, no
    /// Write-in field, no Skip Question) and nothing to Allow, Deny or Reply. A tap on the row opens the Pane,
    /// whose bar has the three options in the picker's order, the first tagged Recommended, none over another,
    /// the Write-in field one line tall, and Skip Question. A tap on the second option is one send; the bar then
    /// says the answer went and offers nothing more. Screenshots in light and in dark.
    func testAgentsRowOpensThePaneToAnswer() throws {
        executionTimeAllowance = 360
        let app = launch(scenario: "options")
        newPane(app)
        leavePane(app)
        app.showTab("Agents")
        XCTAssertTrue(app.navigationBars["Agents"].waitForExistence(timeout: 5))

        let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "no Antigravity row under Needs you")
        XCTAssertTrue(row.label.contains(Self.question), "the row doesn't ask the question: \(row.label)")
        XCTAssertEqual(answerParts(app).count, 0, "answer controls in the Agents row")
        let decide = app.buttons.matching(NSPredicate(format: "identifier IN {'allowRequest', 'denyRequest', 'denyWithReason'}"))
        XCTAssertEqual(decide.count, 0, "Allow or Deny on a row that asks with the picker")
        XCTAssertEqual(app.buttons.matching(identifier: "replyAgent").count, 0, "Reply on a row that asks with the picker")
        cardShots(app, "answer options row", showing: row)

        // The row opens the Pane, where the question is answered.
        app.revealAgent(row)
        row.tap()
        XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 10), "the row didn't open its Pane")
        hideKeyboard(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")
        let options = (1...3).map { optionButton(app, $0) }
        for (index, option) in options.enumerated() {
            revealInBar(app, option)
            XCTAssertTrue(option.exists, "no button for option \(index + 1) in the bar")
            XCTAssertTrue(option.label.contains(Self.titles[index]), "option \(index + 1) reads \(option.label)")
            XCTAssertGreaterThanOrEqual(option.frame.height, 43.5, "option \(index + 1) is too small to tap")
        }
        XCTAssertTrue(options[0].label.contains("Recommended"), "option 1 doesn't say Recommended: \(options[0].label)")
        XCTAssertFalse(options[1].label.contains("Recommended"), options[1].label)
        assertInOrder(app, options: 3)
        let prompt = element(app, "answerPrompt")
        XCTAssertTrue(prompt.exists && text(of: prompt).contains(Self.question), "the bar doesn't ask the question: \(text(of: prompt))")
        let field = element(app, "answerWriteInField")
        revealInBar(app, field)
        XCTAssertTrue(field.exists, "no Write-in field in the bar")
        XCTAssertLessThanOrEqual(field.frame.height, 60, "the Write-in field is \(field.frame.height) pt tall")
        let skip = app.buttons.matching(identifier: "answerSkip").firstMatch
        XCTAssertTrue(skip.exists, "no Skip Question in the bar")
        XCTAssertEqual(skip.label, "Skip Question")
        XCTAssertFalse(app.buttons["paneBarReply"].exists, "Reply in the bar of an agent that asks with its picker")
        XCTAssertNil(sends(app), "something was sent before any tap: \(sends(app)?.last ?? "")")
        paneShots(app, "answer options bar")

        // One tap, one send.
        revealInBar(app, options[1])
        XCTAssertTrue(waitEnabled(options[1]), "option 2 never took a tap")
        options[1].tap()
        XCTAssertTrue(waitForSend(app, count: 1), "the tap sent nothing")
        XCTAssertEqual(sends(app)?.last, "option 2")
        let note = element(app, "answerNote")
        XCTAssertTrue(waitForText(note, Self.answered), "the bar doesn't say the answer went: \(text(of: note))")
        XCTAssertEqual(enabledAnswerControls(app), [], "an answered question still takes an answer")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 1, "more than one send for one tap")
        attachScreen("answer options bar answered")
        closeTab(app)
    }

    /// At an accessibility text size, on the triage deck's card and in the Pane's bar: every option of the long
    /// question is as tall as its wrapped words, so none lies over the next or over the question, and the
    /// Write-in field stays one line tall. The Agents rows hold no answer controls at that size either.
    /// (The Panes are made and closed at the usual size: the Pane's menu is long at the large one.)
    func testNothingOverlapsAtALargeTextSize() throws {
        executionTimeAllowance = 480
        var app = launch(scenario: "long")
        newPane(app)
        // A second Pane: the deck is offered once two agents need the user.
        openMenu(app, item: "Split right")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '2 '")).firstMatch.waitForExistence(timeout: 10),
                      "Split right didn't make a second Pane")
        app.terminate()

        app = launch(scenario: "long", extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        // The app may come back on the Pane.
        if app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 5) { leavePane(app) }
        app.showTab("Agents")
        let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "no Antigravity row under Needs you at the large size")
        XCTAssertEqual(answerParts(app).count, 0, "answer controls in the Agents rows")
        attachScreen("answer long rows, large text")

        let triage = app.buttons["triageDeckButton"]
        XCTAssertTrue(triage.waitForExistence(timeout: 15), "no Triage button with two agents asking")
        triage.tap()
        let deck = element(app, "agentTriageDeck")
        XCTAssertTrue(deck.waitForExistence(timeout: 5), "the triage deck didn't open")
        let prompt = deck.descendants(matching: .any).matching(identifier: "answerPrompt").firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), "the deck's card has no question")
        attachScreen("answer long deck, large text")
        var above = prompt
        for index in 1...6 {
            let option = deck.buttons.matching(identifier: "answerOption-\(index)").firstMatch
            XCTAssertTrue(option.exists, "no option \(index) on the deck's card")
            guard option.exists, above.exists else { continue }
            XCTAssertGreaterThan(option.frame.height, 44.5, "a 120-character option on one line on the deck")
            XCTAssertGreaterThanOrEqual(option.frame.minY, above.frame.maxY - 0.5,
                                        "option \(index) on the deck (\(option.frame)) lies over what is above it (\(above.frame))")
            above = option
        }
        let deckField = deck.descendants(matching: .any).matching(identifier: "answerWriteInField").firstMatch
        XCTAssertTrue(deckField.exists, "no Write-in field on the deck's card")
        if deckField.exists {
            XCTAssertLessThanOrEqual(deckField.frame.height, 90, "the deck's Write-in field is \(deckField.frame.height) pt tall")
            XCTAssertGreaterThanOrEqual(deckField.frame.minY, above.frame.maxY - 0.5, "the Write-in field lies over the last option")
        }
        XCTAssertNil(sends(app), "something was sent: \(sends(app)?.last ?? "")")
        let done = app.buttons["triageDeckDone"]
        if done.waitForExistence(timeout: 3) { done.tap() }
        XCTAssertTrue(deck.waitForNonExistence(timeout: 5), "the deck is still open")

        // The row opens the Pane: the same in its bar.
        app.revealAgent(row)
        row.tap()
        XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 10), "the row didn't open its Pane")
        hideKeyboard(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")
        assertInOrder(app, options: 6)
        let field = element(app, "answerWriteInField")
        revealInBar(app, field)
        XCTAssertTrue(field.exists, "no Write-in field in the bar")
        XCTAssertLessThanOrEqual(field.frame.height, 90, "the Write-in field is \(field.frame.height) pt tall")
        attachScreen("answer long bar, large text")
        XCTAssertNil(sends(app), "something was sent: \(sends(app)?.last ?? "")")
        app.terminate()

        app = launch(scenario: "long")
        if app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 5) { leavePane(app) }
        closeNewestWorkspace(app)
    }

    /// The Pane's bar: a Write-in typed into the field and sent with its button is one send, with that text.
    func testWriteInFromThePaneBar() throws {
        let app = launch(scenario: "options")
        newPane(app)
        let bar = element(app, "paneAgentBar")
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "no bar under the Pane for the question")
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 5), "the Pane's bar has no answer panel")
        XCTAssertFalse(app.buttons["paneBarReply"].exists, "Reply in the bar of an agent that asks with its picker")

        let field = element(app, "answerWriteInField")
        revealInBar(app, field)
        XCTAssertTrue(field.exists, "no Write-in field in the Pane's bar")
        XCTAssertTrue(waitEnabled(field), "the Write-in field never took the keyboard")
        field.tap()
        field.typeText("staging42")
        let send = app.buttons.matching(identifier: "answerWriteInSend").firstMatch
        revealInBar(app, send)
        XCTAssertTrue(send.exists, "no Send for the Write-in")
        XCTAssertTrue(waitEnabled(send), "Send stays off with a Write-in typed")
        XCTAssertNil(sends(app), "typing sent something: \(sends(app)?.last ?? "")")
        attachScreen("answer write-in typed")
        send.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "Send sent nothing")
        XCTAssertEqual(sends(app)?.last, "text staging42")
        let note = element(app, "answerNote")
        XCTAssertTrue(waitForText(note, Self.answered), "the bar doesn't say the answer went: \(text(of: note))")
        XCTAssertEqual(enabledAnswerControls(app), [], "an answered question still takes an answer")
        attachScreen("answer write-in sent")
        closeTab(app)
    }

    /// The Write-in field stops at the longest answer the daemon takes (512), and says so once it is near it.
    func testWriteInStopsAtTheLimit() throws {
        executionTimeAllowance = 300
        let app = launch(scenario: "options")
        newPane(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")
        let field = element(app, "answerWriteInField")
        revealInBar(app, field)
        XCTAssertTrue(waitEnabled(field), "the Write-in field never took the keyboard")
        field.tap()
        // Digits: nothing for autocorrection to change.
        let typed = String(repeating: "0123456789", count: 52)
        field.typeText(typed)
        let held = (field.value as? String) ?? ""
        XCTAssertEqual(held.unicodeScalars.count, 512, "520 characters typed, the field holds \(held.unicodeScalars.count)")
        XCTAssertEqual(held, String(typed.prefix(512)), "the field kept something other than the first 512 characters")
        let count = element(app, "answerWriteInCount")
        revealInBar(app, count)
        XCTAssertTrue(count.exists, "no count beside a Write-in at its limit")
        XCTAssertTrue(text(of: count).contains("512"), "the count reads \(text(of: count))")
        attachScreen("answer write-in at the limit")

        let send = app.buttons.matching(identifier: "answerWriteInSend").firstMatch
        revealInBar(app, send)
        XCTAssertTrue(waitEnabled(send), "Send stays off with a Write-in at the limit")
        send.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "Send sent nothing")
        let sent = sends(app)?.last ?? ""
        XCTAssertTrue(sent.hasPrefix("text "), "a Write-in was sent as \(sent.prefix(40))")
        XCTAssertEqual(sent.dropFirst(5).unicodeScalars.count, 512, "the Write-in sent isn't the 512 the field held")
        closeTab(app)
    }

    /// The triage deck: the deck's own Skip only moves to the next card and sends nothing; the question's Skip
    /// Question sends a skip.
    func testSkipQuestionOnTheTriageDeck() throws {
        let app = launch(scenario: "options")
        newPane(app)
        // A second Pane: the deck is offered once two agents need the user.
        openMenu(app, item: "Split right")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '2 '")).firstMatch.waitForExistence(timeout: 10),
                      "Split right didn't make a second Pane")
        leavePane(app)
        app.showTab("Agents")
        let triage = app.buttons["triageDeckButton"]
        XCTAssertTrue(triage.waitForExistence(timeout: 15), "no Triage button with two agents asking")
        triage.tap()
        let deck = element(app, "agentTriageDeck")
        XCTAssertTrue(deck.waitForExistence(timeout: 5), "the triage deck didn't open")
        let panel = deck.descendants(matching: .any).matching(identifier: "agentAnswerPanel").firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 5), "the deck's card has no answer panel")
        let deckSkip = deck.buttons["triageDeckSkip"]
        let questionSkip = deck.buttons.matching(identifier: "answerSkip").firstMatch
        XCTAssertTrue(deckSkip.exists, "no Skip on the deck")
        XCTAssertTrue(questionSkip.exists, "no Skip Question on the deck's card")
        XCTAssertEqual(questionSkip.label, "Skip Question")
        XCTAssertEqual(deck.buttons.matching(identifier: "triageDeckReply").count, 0, "Reply on a card that asks with the picker")
        attachScreen("answer deck")

        // The deck's Skip: the next card, and nothing sent.
        deckSkip.tap()
        sleep(1)
        XCTAssertNil(sends(app), "the deck's Skip sent \(sends(app)?.last ?? "")")
        XCTAssertTrue(panel.waitForExistence(timeout: 5), "no card after the deck's Skip")

        // Skip Question: one skip.
        XCTAssertTrue(waitEnabled(questionSkip), "Skip Question never took a tap")
        questionSkip.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "Skip Question sent nothing")
        XCTAssertEqual(sends(app)?.last, "skip")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 1, "more than one send for one tap")
        attachScreen("answer deck skipped")

        let done = app.buttons["triageDeckDone"]
        if done.waitForExistence(timeout: 3) { done.tap() }
        XCTAssertTrue(deck.waitForNonExistence(timeout: 5), "the deck is still open")
        closeNewestWorkspace(app)
    }

    // MARK: Made-up agents: nothing to press

    /// Questions that can't be answered from here (no `question` from the daemon, multi-select, the agent running
    /// another tool, a machine without `agent.answer`): the options are there to read, the note says where to
    /// answer, and nothing takes a tap. The Agents row of a waiting one has no answer controls either. Screenshots
    /// of the first in light and in dark.
    func testViewOnlyQuestions() throws {
        executionTimeAllowance = 600
        for scenario in ["viewonly", "multi", "running", "offline"] {
            let app = launch(scenario: scenario)
            newPane(app)
            hideKeyboard(app)
            let bar = element(app, "paneAgentBar")
            XCTAssertTrue(bar.waitForExistence(timeout: 15), "\(scenario): no bar under the Pane for the question")
            // The question itself: with nothing else in the bar (a running agent has no Resolve), the panel's own
            // identifier folds into the bar's.
            XCTAssertTrue(element(app, "answerPrompt").waitForExistence(timeout: 5), "\(scenario): the Pane's bar has no answer panel")
            for index in 1...3 {
                let option = element(app, "answerOption-\(index)")
                revealInBar(app, option)
                XCTAssertTrue(option.exists, "\(scenario): option \(index) isn't there to read")
                XCTAssertFalse(text(of: option).isEmpty, "\(scenario): option \(index) reads nothing")
            }
            let note = element(app, "answerNote")
            revealInBar(app, note)
            XCTAssertTrue(waitForText(note, Self.inTheTerminal), "\(scenario): the note reads \(text(of: note))")
            // Past any settle: still nothing to press.
            sleep(1)
            XCTAssertEqual(enabledAnswerControls(app), [], "\(scenario): a view-only question takes an answer")
            XCTAssertNil(sends(app), "\(scenario): something was sent: \(sends(app)?.last ?? "")")
            if scenario == "viewonly" {
                paneShots(app, "answer view-only bar")
            } else {
                attachScreen("answer \(scenario) bar")
            }

            // The Agents row of a waiting one: the question, and nothing of the panel. The row opens the Pane.
            if scenario == "viewonly" || scenario == "multi" {
                leavePane(app)
                app.showTab("Agents")
                let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 15), "\(scenario): no Antigravity row under Needs you")
                XCTAssertEqual(answerParts(app).count, 0, "\(scenario): answer controls in the Agents row")
                attachScreen("answer \(scenario) row")
                app.revealAgent(row)
                row.tap()
                XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 10), "\(scenario): the row didn't open its Pane")
                XCTAssertNil(sends(app), "\(scenario): opening the Pane sent \(sends(app)?.last ?? "")")
            }
            closeTab(app)
            app.terminate()
        }
    }

    /// A long question with six long options, of the picker's eight: all of every option can be read by
    /// scrolling the Pane's bar, and a line says how many more the terminal has. Screenshots in light and dark.
    func testLongQuestionShowsEveryOption() throws {
        executionTimeAllowance = 360
        let app = launch(scenario: "long")
        newPane(app)
        hideKeyboard(app)
        let bar = element(app, "paneAgentBar")
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "no bar under the Pane for the question")
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 5), "the Pane's bar has no answer panel")
        let prompt = element(app, "answerPrompt")
        revealInBar(app, prompt)
        XCTAssertTrue(prompt.exists, "no question in the bar")
        XCTAssertGreaterThanOrEqual(text(of: prompt).count, 290, "the question was cut: \(text(of: prompt))")
        XCTAssertGreaterThan(prompt.frame.height, 40, "a 300-character question on one line")
        paneShots(app, "answer long bar")

        for index in 1...6 {
            let option = element(app, "answerOption-\(index)")
            revealInBar(app, option)
            XCTAssertTrue(option.exists, "no option \(index)")
            XCTAssertTrue(isShown(option, in: scrolled(app)), "option \(index) can't be scrolled into the bar: it is at \(option.frame), the panel at \(scrolled(app).frame)")
            if index == 4 { attachScreen("answer long bar, middle") }
            let label = text(of: option)
            XCTAssertTrue(label.contains("Option \(index) is a long one"), "option \(index) reads \(label)")
            XCTAssertGreaterThanOrEqual(label.count, 110, "option \(index) was cut: \(label)")
            // Wrapped, not cut to a line: three lines or so at the phone's width.
            XCTAssertGreaterThan(option.frame.height, 44.5, "a 120-character option on one line")
            XCTAssertLessThanOrEqual(option.frame.maxX, bar.frame.maxX + 0.5, "option \(index) runs off the bar")
        }
        assertInOrder(app, options: 6)
        XCTAssertFalse(element(app, "answerOption-7").exists, "an option the agent never listed")
        let more = element(app, "answerMoreOptions")
        revealInBar(app, more)
        XCTAssertTrue(more.exists, "nothing says the picker has more options")
        XCTAssertEqual(text(of: more), "2 more options in the terminal")
        paneShots(app, "answer long bar, end")
        XCTAssertNil(sends(app), "something was sent: \(sends(app)?.last ?? "")")
        closeTab(app)
    }

    // MARK: Made-up agents: refusals

    /// `not_showing`: the bar says the question isn't on the Pane's screen. Nothing is sent again by itself; the
    /// same button takes a tap again, and that tap is a second send. Screenshots in light and in dark.
    func testRefusedWhileThePickerIsNotShowing() throws {
        executionTimeAllowance = 360
        let app = launch(scenario: "refuse-not_showing")
        newPane(app)
        hideKeyboard(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")
        let option = optionButton(app, 1)
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option), "option 1 never took a tap")
        // Nothing goes without a tap.
        sleep(2)
        XCTAssertNil(sends(app), "something was sent before any tap: \(sends(app)?.last ?? "")")

        option.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "the tap sent nothing")
        XCTAssertEqual(sends(app)?.last, "option 1")
        let note = element(app, "answerNote")
        XCTAssertTrue(waitForText(note, Self.notShowing), "the bar doesn't say why the answer didn't go: \(text(of: note))")
        // Not sent again for the user.
        sleep(2)
        XCTAssertEqual(sends(app)?.count, 1, "a refused answer was sent again by itself")
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option), "the refused option takes no second tap")
        XCTAssertTrue(waitEnabled(app.buttons.matching(identifier: "answerSkip").firstMatch), "Skip Question went off after not_showing")
        revealInBar(app, note)
        paneShots(app, "answer refused bar")

        // A second tap is a second send, refused again.
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option), "the refused option takes no second tap")
        option.tap()
        XCTAssertTrue(waitForSend(app, count: 2), "the second tap sent nothing")
        XCTAssertEqual(sends(app)?.last, "option 1")
        XCTAssertTrue(waitForText(note, Self.notShowing), "the bar dropped the refusal: \(text(of: note))")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 2, "one tap, one send")
        closeTab(app)
    }

    /// `unsupported` for a Write-in: the field goes off and says the Write-in can't go from here, while the
    /// options and Skip Question still take a tap.
    func testRefusedWriteInKeepsOptionsAndSkip() throws {
        let app = launch(scenario: "refuse-unsupported")
        newPane(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")
        let field = element(app, "answerWriteInField")
        revealInBar(app, field)
        XCTAssertTrue(waitEnabled(field), "the Write-in field never took the keyboard")
        field.tap()
        field.typeText("staging42")
        let send = app.buttons.matching(identifier: "answerWriteInSend").firstMatch
        revealInBar(app, send)
        XCTAssertTrue(waitEnabled(send), "Send stays off with a Write-in typed")
        send.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "Send sent nothing")
        XCTAssertEqual(sends(app)?.last, "text staging42")

        hideKeyboard(app)
        let note = element(app, "answerNote")
        revealInBar(app, note)
        XCTAssertTrue(waitForText(note, Self.writeInRefused), "the bar doesn't say the Write-in can't go: \(text(of: note))")
        revealInBar(app, field)
        XCTAssertTrue(field.exists, "the refused Write-in field left the bar")
        XCTAssertFalse(field.isEnabled, "the refused Write-in field still takes text")
        if send.exists { XCTAssertFalse(send.isEnabled, "Send is on for a refused Write-in") }
        for index in 1...3 {
            let option = optionButton(app, index)
            revealInBar(app, option)
            XCTAssertTrue(option.exists && option.isEnabled, "option \(index) went off with the Write-in")
        }
        let skip = app.buttons.matching(identifier: "answerSkip").firstMatch
        revealInBar(app, skip)
        XCTAssertTrue(skip.exists && skip.isEnabled, "Skip Question went off with the Write-in")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 1, "a refused Write-in was sent again by itself")
        revealInBar(app, note)
        attachScreen("answer write-in refused")
        closeTab(app)
    }

    /// `stale`: the question was answered elsewhere or is gone. The bar says so and nothing takes a tap.
    func testRefusedStaleTurnsEverythingOff() throws {
        let app = launch(scenario: "refuse-stale")
        newPane(app)
        hideKeyboard(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")
        let option = optionButton(app, 2)
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option), "option 2 never took a tap")
        option.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "the tap sent nothing")
        let note = element(app, "answerNote")
        revealInBar(app, note)
        XCTAssertTrue(waitForText(note, Self.changed), "the bar doesn't say the question is gone: \(text(of: note))")
        XCTAssertEqual(enabledAnswerControls(app), [], "a question that is gone still takes an answer")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 1, "a refused answer was sent again by itself")
        attachScreen("answer stale")
        closeTab(app)
    }

    // MARK: Made-up agents: the settle

    /// A question that just appeared takes no tap for a moment (`-AnswerSettle` makes it long enough to see): the
    /// option is there and off, a tap on it sends nothing, and once it is on, one tap is one send.
    func testNothingIsSentDuringTheSettle() throws {
        let settle = 6
        let app = launch(scenario: "options", extra: ["-AnswerSettle", "\(settle)"])
        newPane(app)
        let option = optionButton(app, 2)
        XCTAssertTrue(option.waitForExistence(timeout: 15), "no option in the Pane's bar")
        let seen = Date()
        XCTAssertFalse(option.isEnabled, "a question that just appeared takes a tap")
        // A tap where the button is, as a finger does it: `tap()` on the element may wait for it.
        option.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let tappedAfter = Date().timeIntervalSince(seen)
        sleep(1)
        XCTAssertNil(sends(app), "a tap \(tappedAfter) s into a \(settle) s settle sent \(sends(app)?.last ?? "")")
        XCTAssertLessThan(tappedAfter, Double(settle) - 1, "the test was too slow to tap inside the settle")
        attachScreen("answer settling")

        XCTAssertTrue(waitEnabled(option, timeout: TimeInterval(settle + 10)), "the option never came on after the settle")
        XCTAssertNil(sends(app), "something was sent when the settle ended: \(sends(app)?.last ?? "")")
        option.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "the tap after the settle sent nothing")
        XCTAssertEqual(sends(app)?.last, "option 2")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 1, "one tap, one send")
        closeTab(app)
    }

    // MARK: Made-up agents: no question

    /// An Antigravity agent that asks nothing with its picker (what an older daemon's agents all look like,
    /// `-FakeAgentKind antigravity` without `-FakeAgentAnswer`): its card and its Pane's bar are as they were,
    /// with no answer panel.
    func testNoPanelWithoutAPickerQuestion() throws {
        let app = launch(["-UITesting", "-FakeAgents", "YES", "-FakeAgentKind", "antigravity"])
        newPane(app)
        // Five Panes: one in each state, so one waits and one failed under Needs you.
        for (index, direction) in ["Split right", "Split down", "Split right", "Split down"].enumerated() {
            openMenu(app, item: direction)
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(index + 2) ")).firstMatch.waitForExistence(timeout: 10),
                          "\(direction) didn't make Pane \(index + 2)")
        }
        XCTAssertFalse(element(app, "agentAnswerPanel").exists, "an answer panel in the Pane of an agent that asks nothing")
        leavePane(app)
        app.showTab("Agents")
        let row = app.buttons.matching(identifier: "needsYouAgent").matching(NSPredicate(format: "label CONTAINS %@", "· Antigravity ·")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "no Antigravity row under Needs you")
        XCTAssertEqual(answerParts(app).count, 0, "answer controls on the card of an agent that asks nothing")
        XCTAssertTrue(app.buttons["resolveAgent"].firstMatch.exists, "the card lost Resolve")
        attachScreen("answer none, card as before")
        closeNewestWorkspace(app)
    }

    // MARK: End to end

    /// Through the Mac's dev clothod: the stand-in `agy` reports the question by its hook, says it is blocked and
    /// draws its picker. The Pane's bar offers the three options; a tap on the second is one `agent.answer`, the
    /// stand-in receives exactly that option's key, and the bar and the Briefing say the answer went.
    func testEndToEndOptionReachesThePicker() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.standIn + "/has-answer"),
                          "this clothod has no agent.answer (build.sh wrote no \(Self.standIn)/has-answer): test a dist built from main")
        executionTimeAllowance = 360
        let app = launch(["-UITesting"])
        newPane(app)
        let tag = try ask(app)

        // The picker, with agy's keyboard modes. It is drawn again when the Pane changes size, so putting the
        // keyboard away leaves its whole list on the Pane's screen.
        typeLine(app, "?pick kitty paste")
        XCTAssertTrue(waitForStandIn(tag, "pick pick"), "the stand-in never drew its picker: \(standInLog())")
        hideKeyboard(app)
        sleep(1)
        XCTAssertEqual(keys(), "", "something reached the picker before any tap")
        attachScreen("answer e2e picker")

        let option = optionButton(app, 2)
        let note = element(app, "answerNote")
        // One tap sends once. Should the daemon not have the picker on its screen yet it refuses with
        // not_showing and types nothing; the user taps again, which is a new send.
        var taps = 0
        for _ in 1...10 {
            revealInBar(app, option)
            XCTAssertTrue(waitEnabled(option, timeout: 15), "option 2 never took a tap")
            option.tap()
            taps += 1
            sleep(1)
            let deadline = Date().addingTimeInterval(8)
            var again = false
            while Date() < deadline {
                if text(of: note) == Self.answered || !keys().isEmpty { break }
                if text(of: note) == Self.notShowing, option.exists, option.isEnabled {
                    again = true
                    break
                }
                usleep(200_000)
            }
            if !again { break }
            XCTAssertEqual(keys(), "", "a refused answer typed something")
        }
        XCTAssertTrue(waitFor(timeout: 10) { !self.keys().isEmpty }, "no key reached the picker after \(taps) tap(s): \(text(of: note))")
        XCTAssertTrue(waitForText(note, Self.answered), "the bar doesn't say the answer went: \(text(of: note))")
        XCTAssertEqual(enabledAnswerControls(app), [], "an answered question still takes an answer")
        // Exactly option 2's key: no Enter, no text, no second write.
        sleep(1)
        XCTAssertEqual(keys(), "2", "the picker got something other than option 2's key")
        attachScreen("answer e2e answered")

        // The Briefing shows the same question, answered, with nothing to press.
        let modes = app.segmentedControls["paneModeToggle"]
        XCTAssertTrue(modes.waitForExistence(timeout: 5), "no Briefing and Terminal choice on the agent's Pane")
        modes.buttons["Briefing"].tap()
        XCTAssertTrue(element(app, "paneBriefingView").waitForExistence(timeout: 5), "no Briefing")
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 5), "the Briefing has no answer panel")
        let briefingNote = element(app, "answerNote")
        XCTAssertTrue(waitForText(briefingNote, Self.answered), "the Briefing doesn't say the answer went: \(text(of: briefingNote))")
        XCTAssertEqual(enabledAnswerControls(app), [], "the Briefing takes a second answer")
        attachScreen("answer e2e briefing")
        XCTAssertEqual(keys(), "2", "showing the Briefing typed into the picker")
        modes.buttons["Terminal"].tap()
        XCTAssertTrue(element(app, "paneBriefingView").waitForNonExistence(timeout: 5))

        // Closing the Tab ends the stand-in.
        closeTab(app)
    }

    /// Through the Mac's dev clothod, before the picker is drawn: the daemon refuses the answer, the bar says
    /// the question isn't on the Pane's screen, nothing is typed, and the option takes a tap again.
    func testEndToEndAnswerBeforeThePickerShows() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.standIn + "/has-answer"),
                          "this clothod has no agent.answer (build.sh wrote no \(Self.standIn)/has-answer): test a dist built from main")
        let app = launch(["-UITesting"])
        newPane(app)
        _ = try ask(app)
        hideKeyboard(app)

        // The stand-in still takes lines: no picker on the Pane's screen.
        let option = optionButton(app, 1)
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option, timeout: 15), "option 1 never took a tap")
        option.tap()
        let note = element(app, "answerNote")
        revealInBar(app, note)
        XCTAssertTrue(waitForText(note, Self.notShowing), "the bar doesn't say the question isn't on screen: \(text(of: note))")
        sleep(1)
        XCTAssertEqual(keys(), "", "a refused answer reached the stand-in")
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option), "the refused option takes no second tap")
        attachScreen("answer e2e not showing")
        closeTab(app)
    }

    /// Starts the stand-in in the Pane on screen and has it ask: its hook reports the question, then its own
    /// `blocked` says the picker is up. Returns the tag its notes carry, once the bar offers the three options.
    private func ask(_ app: XCUIApplication) throws -> String {
        let tag = "t\(Int.random(in: 100_000...999_999))"
        typeLine(app, "clear; \(Self.standIn)/agy \(tag)")
        XCTAssertTrue(waitForStandIn(tag, "ready"), "the stand-in didn't start: \(standInLog())")
        typeLine(app, "!ask")
        XCTAssertTrue(waitForStandIn(tag, "line !ask"), "the stand-in's hook didn't run: \(standInLog())")
        let blocked = "7501;state=blocked:kind=permission:app=antigravity:msg=" + Data(Self.standInQuestion.utf8).base64EncodedString()
        typeLine(app, blocked)
        XCTAssertTrue(waitForStandIn(tag, "line " + blocked), "the stand-in didn't say blocked: \(standInLog())")

        let bar = element(app, "paneAgentBar")
        XCTAssertTrue(bar.waitForExistence(timeout: 20), "no bar under the Pane for the question")
        // The app's own banner for the wait covers the navigation bar for a moment: let it go.
        let banner = XCUIApplication(bundleIdentifier: "com.apple.springboard").descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'NotificationShortLookView'")).firstMatch
        if banner.waitForExistence(timeout: 3) { _ = banner.waitForNonExistence(timeout: 15) }
        for index in 1...3 {
            let option = optionButton(app, index)
            XCTAssertTrue(option.waitForExistence(timeout: 20), "the bar doesn't offer option \(index)")
            XCTAssertTrue(option.label.contains(Self.standInTitles[index - 1]), "option \(index) reads \(option.label)")
        }
        XCTAssertTrue(optionButton(app, 1).label.contains("Recommended"), "option 1 doesn't say Recommended")
        XCTAssertFalse(element(app, "fakeAnswerLog").exists, "the made-up sender is on in a run without made-up agents")
        XCTAssertEqual(keys(), "", "something reached the stand-in before any tap")
        return tag
    }

    /// Types a line into the Pane's terminal, giving it the keyboard first if a field or nothing has it.
    private func typeLine(_ app: XCUIApplication, _ line: String) {
        if !app.buttons["key.hideKeyboard"].waitForExistence(timeout: 2) {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            _ = app.buttons["key.hideKeyboard"].waitForExistence(timeout: 3)
        }
        app.typeText(line + "\n")
    }

    /// What the stand-in noted (`agy.log`): the runner reads the Mac's `/tmp`, where the daemon and the
    /// simulator both are. A Pane's own text isn't readable from a UI test.
    private func standInLog() -> String {
        (try? String(contentsOfFile: Self.standIn + "/agy.log", encoding: .utf8)) ?? ""
    }

    private func waitForStandIn(_ tag: String, _ step: String, timeout: TimeInterval = 20) -> Bool {
        waitFor(timeout: timeout) { self.standInLog().components(separatedBy: "\n").contains("\(tag) \(step)") }
    }

    /// Every byte the stand-in's picker was sent.
    private func keys() -> String {
        String(decoding: (try? Data(contentsOf: URL(fileURLWithPath: Self.standIn + "/agy.keys"))) ?? Data(), as: UTF8.self)
    }

    // MARK: Launching and Panes

    private func launch(scenario: String, extra: [String] = []) -> XCUIApplication {
        launch(["-UITesting", "-FakeAgents", "YES", "-FakeAgentAnswer", scenario] + extra)
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        return app
    }

    /// A new Workspace from Machines, with its Pane open and taking keys.
    private func newPane(_ app: XCUIApplication) {
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        let actions = app.buttons["Pane actions"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30), "no New Workspace")
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        newWorkspace.tapWhenSettled()
        if !actions.waitForExistence(timeout: 10), newWorkspace.exists { newWorkspace.tapWhenSettled() }
        XCTAssertTrue(actions.waitForExistence(timeout: 30), "New Workspace didn't open a Pane")
        _ = app.buttons["key.hideKeyboard"].waitForExistence(timeout: 3)
    }

    /// Back from the Pane to the list it was opened from.
    private func leavePane(_ app: XCUIApplication) {
        hideKeyboard(app)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForNonExistence(timeout: 10), "the Pane is still showing")
    }

    /// Closes the Tab of the Pane on screen; a menu tap that didn't take is tried again.
    private func closeTab(_ app: XCUIApplication) {
        let actions = app.buttons["Pane actions"].firstMatch
        hideKeyboard(app)
        for _ in 1...3 {
            openMenu(app, item: "Close tab")
            if actions.waitForNonExistence(timeout: 10) { break }
        }
        XCTAssertFalse(actions.exists, "Close tab didn't close the Tab")
    }

    /// Closes the Tab this test made, from Machines: its Workspace is the newest.
    private func closeNewestWorkspace(_ app: XCUIApplication) {
        app.showTab("Machines")
        app.newestWorkspaceRow().tap()
        XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 15), "couldn't reopen the test's Workspace to close it")
        closeTab(app)
    }

    /// Opens the Pane actions menu and taps one of its items.
    private func openMenu(_ app: XCUIApplication, item name: String) {
        let actions = app.buttons["Pane actions"].firstMatch
        let item = app.buttons[name].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 15), "no Pane actions button for \(name)")
        actions.tap()
        // The first tap can be lost while the Pane is still coming in.
        if !item.waitForExistence(timeout: 5) { actions.tap() }
        item.tapWhenSettled()
    }

    /// Puts the software keyboard away, if it is up (KeyBar's "key.hideKeyboard").
    private func hideKeyboard(_ app: XCUIApplication) {
        let hide = app.buttons.matching(identifier: "key.hideKeyboard").firstMatch
        guard hide.exists, hide.isHittable else { return }
        hide.tap()
        _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
    }

    // MARK: The panel

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// An option that takes a tap. A view-only option is plain text with the same identifier, and no button.
    private func optionButton(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        app.buttons.matching(identifier: "answerOption-\(index)").firstMatch
    }

    /// What an element says: its label, or its value where the text is there (a field).
    private func text(of element: XCUIElement) -> String {
        guard element.exists else { return "" }
        if !element.label.isEmpty { return element.label }
        return (element.value as? String) ?? ""
    }

    /// What the made-up sender was told, from `fakeAnswerLog` ("sent 2: option 1"): how many sends so far and
    /// the last one. Nil while nothing was sent.
    private func sends(_ app: XCUIApplication) -> (count: Int, last: String)? {
        let log = text(of: element(app, "fakeAnswerLog"))
        guard log.hasPrefix("sent "), let colon = log.range(of: ": ") else { return nil }
        guard let count = Int(log[log.index(log.startIndex, offsetBy: 5)..<colon.lowerBound]) else { return nil }
        return (count, String(log[colon.upperBound...]))
    }

    private func waitForSend(_ app: XCUIApplication, count: Int, timeout: TimeInterval = 10) -> Bool {
        waitFor(timeout: timeout) { (self.sends(app)?.count ?? 0) >= count }
    }

    private func waitForText(_ element: XCUIElement, _ wanted: String, timeout: TimeInterval = 10) -> Bool {
        waitFor(timeout: timeout) { self.text(of: element) == wanted }
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        waitFor(timeout: timeout) { element.exists && element.isEnabled }
    }

    private func waitFor(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if condition() { return true }
            if Date() > deadline { return false }
            usleep(200_000)
        }
    }

    /// The answer controls on screen that would take a tap or text: option buttons, Skip Question, the Write-in
    /// field and its Send. Empty for a question that is only shown.
    private func enabledAnswerControls(_ app: XCUIApplication) -> [String] {
        let buttons = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'answerOption-' OR identifier IN {'answerSkip', 'answerWriteInSend'}"))
        var found = buttons.allElementsBoundByIndex.filter { $0.exists && $0.isEnabled }.map(\.identifier)
        for field in [app.textFields.matching(identifier: "answerWriteInField").firstMatch,
                      app.textViews.matching(identifier: "answerWriteInField").firstMatch] where field.exists && field.isEnabled {
            found.append("answerWriteInField")
        }
        return found
    }

    /// Everything the answer panel draws, wherever it is on screen.
    private func answerParts(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'answerOption-' OR identifier IN {'agentAnswerPanel', 'answerPrompt', 'answerWriteInField', "
                + "'answerWriteInSend', 'answerSkip', 'answerNote', 'answerMoreOptions', 'answerOpenPane', 'fakeAnswerLog'}"))
    }

    /// In the Pane's bar: the question, then options 1 to `count`, each below the one before with no part of
    /// one over another (a wrapped option whose button stayed one line tall would spill onto the next).
    private func assertInOrder(_ app: XCUIApplication, options count: Int) {
        var above = element(app, "answerPrompt")
        for index in 1...count {
            let option = element(app, "answerOption-\(index)")
            revealInBar(app, option)
            XCTAssertTrue(option.exists, "no option \(index)")
            guard option.exists, above.exists else { continue }
            XCTAssertGreaterThanOrEqual(option.frame.minY, above.frame.maxY - 0.5,
                                        "option \(index) (\(option.frame)) lies over what is above it (\(above.frame))")
            above = option
        }
    }

    /// Whether the element's middle is inside `container`'s frame (the Pane's bar scrolls its panel).
    private func isShown(_ element: XCUIElement, in container: XCUIElement) -> Bool {
        guard element.exists, container.exists, !element.frame.isEmpty else { return false }
        return container.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
    }

    /// Scrolls the Pane's bar until the element's middle is in it, towards where the element is. Frames, not
    /// `isHittable`, which records a failure for an element scrolled out of view. Each drag is short, slow and
    /// held at its end, so the panel doesn't coast past an option a few lines tall. Nothing is dragged for an
    /// element that isn't there or is already in view: a drag on a panel that fits would be a press on
    /// whatever is under it.
    private func revealInBar(_ app: XCUIApplication, _ target: XCUIElement) {
        let bar = element(app, "paneAgentBar")
        guard bar.waitForExistence(timeout: 5), target.waitForExistence(timeout: 3) else { return }
        for _ in 0..<24 {
            let area = scrolled(app)
            if isShown(target, in: area) { return }
            let away = target.frame.midY - area.frame.midY
            let step = max(-100, min(100, away))
            let middle = area.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            middle.withOffset(CGVector(dx: 0, dy: step / 2))
                .press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -step / 2)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }

    /// What scrolls in the Pane's bar: the answer panel, or the bar itself where the panel is all it holds.
    private func scrolled(_ app: XCUIApplication) -> XCUIElement {
        let panel = element(app, "agentAnswerPanel")
        return panel.exists ? panel : element(app, "paneAgentBar")
    }

    // MARK: Screenshots

    /// The Pane on screen in light and in dark (its menu's Appearance, as AppearanceUITests does it), then back
    /// to the system's appearance for later tests.
    private func paneShots(_ app: XCUIApplication, _ name: String) {
        for choice in ["Light", "Dark"] {
            appearance(app, choice)
            hideKeyboard(app)
            attachScreen("\(name) \(choice.lowercased())")
        }
        appearance(app, "System")
        hideKeyboard(app)
    }

    private func appearance(_ app: XCUIApplication, _ choice: String) {
        openMenu(app, item: "Appearance")
        let item = app.buttons[choice].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no \(choice) under Appearance")
        item.tap()
        XCTAssertTrue(app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 10))
        sleep(1)
    }

    /// The Agents list in light and in dark (from Settings, as AgentKindsUITests does it) with `element` scrolled
    /// into view, then back to the system's appearance. Ends on the Agents tab.
    private func cardShots(_ app: XCUIApplication, _ name: String, showing element: XCUIElement) {
        for choice in ["Light", "Dark"] {
            app.showTab("Settings")
            chooseAppearance(app, choice)
            app.showTab("Agents")
            app.revealAgent(element)
            XCTAssertTrue(element.exists, "\(name): the row left the list in \(choice.lowercased())")
            attachScreen("\(name) \(choice.lowercased())")
        }
        app.showTab("Settings")
        chooseAppearance(app, "System")
        app.showTab("Agents")
        app.revealAgent(element)
    }
}
