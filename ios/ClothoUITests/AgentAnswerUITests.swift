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
/// With `agent.answer.steps` (clothod 0.1.41) a call of several questions, and a multi-select question, are answered
/// a step at a time: the `steps…` scenarios (made up, on a machine with the feature) walk the user's own two
/// questions, and `testEndToEndTwoQuestionsAnsweredFromTheApp` answers them through the stand-in's own picker (`?quiz`,
/// clothod's, `scripts/fake-agy/quiz.sh`). It skips unless the tested clothod has `agent.answer.steps`
/// (`/tmp/cki-ios-agy/has-steps`). The `multi` and `several` scenarios stay on a machine without it, and show the same
/// questions as before the feature: view-only.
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

    /// What the `steps` scenarios and the stand-in's `askquiz.json` ask: the user's own two questions (clothod's
    /// `pre_ask_user` fixture), a single-select and then a multi-select.
    private static let stepsQuestion = "What editor theme do you prefer?"
    private static let stepsTitles = ["Dark", "Light", "High contrast"]
    private static let stepsQuestion2 = "Which languages do you use most?"
    private static let stepsTitles2 = ["Rust", "Swift", "Go", "Python"]
    /// The words of `AgentAnswerPolicy` (ClothoKit) for a call of several questions.
    private static let awaitingNext = "Answer sent. The next question shows here once it's up in the terminal."
    private static let allSent = "All answers sent. Waiting for Antigravity."
    private static let submitsAll = "Last question: your answer submits all answers."
    private static let writeInInTerminal = "To write your own answer, type it in the terminal."
    private static let skipOnly = "Finish this one in the terminal: an option is already ticked there, or the Pane is too short to show them all. Untick it there to answer here, or skip."
    private static let catchingUp = "The terminal was still catching up. Try again."
    private static let movedOn = "The question changed in the terminal. Waiting for what it shows now…"
    private static let sending = "Sending your answer…"
    private static let pageNotShowing = "This question is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller."
    private static let notListed = "Question 5 of 5 is in the terminal. Only the first 4 questions can be answered from here."
    private static let notAnswerable = "This question can't be answered from here. Answer it in the terminal."
    private static let answeredFromHere = "You already answered question 1 from here. To change it, use the terminal."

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

    /// The Write-in's keyboard: the field keeps it while its answer is on its way and after it went (taking no typing,
    /// the terminal's key bar not up), and the Pane's terminal gets it as soon as the panel takes no more typing for
    /// good: when the question ends after the answer (`ends`: the agent runs on and the panel goes), when the next step
    /// shows (`steps`: question 2 has no Write-in), and when a refusal ends the question (`refuse-stale`). The Pane
    /// was made on the phone, so its terminal takes typing.
    func testTheWriteInsKeyboardGoesToTheTerminal() throws {
        executionTimeAllowance = 720
        for scenario in ["ends", "steps", "refuse-stale"] {
            let app = launch(scenario: scenario, extra: ["-FakeStepGap", "3"])
            newPane(app)
            let keyBar = app.buttons.matching(identifier: "key.hideKeyboard").firstMatch
            XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "\(scenario): the Pane's bar has no answer panel")
            let field = element(app, "answerWriteInField")
            revealInBar(app, field)
            XCTAssertTrue(waitEnabled(field), "\(scenario): the Write-in field never took the keyboard")
            field.tap()
            field.typeText("staging42")
            XCTAssertTrue(hasKeyboard(field), "\(scenario): the Write-in field doesn't have the keyboard")
            XCTAssertFalse(keyBar.exists, "\(scenario): the terminal's key bar is up while the Write-in has the keyboard")
            let send = app.buttons.matching(identifier: "answerWriteInSend").firstMatch
            revealInBar(app, send)
            XCTAssertTrue(waitEnabled(send), "\(scenario): Send stays off with a Write-in typed")
            send.tap()
            XCTAssertTrue(waitForSend(app, count: 1), "\(scenario): Send sent nothing")
            XCTAssertEqual(sends(app)?.last, scenario == "steps" ? "text staging42 #1" : "text staging42")
            let note = element(app, "answerNote")
            switch scenario {
            case "refuse-stale":
                // The question is over at once: nothing to wait for.
                XCTAssertTrue(waitForText(note, Self.changed), "\(scenario): the bar doesn't say the question is gone: \(text(of: note))")
            default:
                // Sent, and the panel is waiting: the field keeps the keyboard and takes no typing.
                let waiting = scenario == "ends" ? Self.answered : Self.awaitingNext
                XCTAssertTrue(waitForText(note, waiting, timeout: 5), "\(scenario): the bar doesn't say the answer went: \(text(of: note))")
                XCTAssertTrue(hasKeyboard(field), "\(scenario): the field gave up the keyboard before the panel was done with it")
                XCTAssertFalse(field.isEnabled, "\(scenario): the field takes typing after its answer went")
                XCTAssertFalse(keyBar.exists, "\(scenario): the terminal's key bar came up before the panel was done")
                attachScreen("answer write-in \(scenario), sent, the field keeps the keyboard")
                if scenario == "ends" {
                    XCTAssertTrue(element(app, "agentAnswerPanel").waitForNonExistence(timeout: 15), "\(scenario): the question never ended")
                } else {
                    XCTAssertTrue(waitForText(element(app, "answerPosition"), "Question 2 of 2", timeout: 15), "\(scenario): question 2 never came")
                }
            }
            XCTAssertTrue(keyBar.waitForExistence(timeout: 5), "\(scenario): the terminal didn't get the keyboard")
            XCTAssertFalse(field.exists && hasKeyboard(field), "\(scenario): the Write-in field still has the keyboard")
            attachScreen("answer write-in \(scenario), the terminal has the keyboard")
            closeTab(app)
            app.terminate()
        }
    }

    /// Whether the element has the keyboard.
    private func hasKeyboard(_ element: XCUIElement) -> Bool {
        element.exists && (element.value(forKey: "hasKeyboardFocus") as? Bool ?? false)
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

    // MARK: Made-up agents: a step at a time (`agent.answer.steps`)

    /// The user's own two questions, answered from the Pane's bar a step at a time. Question 1 of 2 (single-select):
    /// its three options, the Write-in and Skip Question; a tap on option 1 is one send for step 1, and until the next
    /// question is up the bar says so and nothing takes a tap. Question 2 of 2 (multi-select): boxes to tick, no
    /// Write-in (the bar says to type one in the terminal), and Submit All Answers, off until a box is ticked. A tick
    /// sends nothing; Submit sends the ticked options together, for step 2. Screenshots of both questions in light and
    /// in dark.
    func testStepsSingleThenMultiSubmitAll() throws {
        executionTimeAllowance = 480
        let app = launch(scenario: "steps", extra: ["-FakeStepGap", "3"])
        newPane(app)
        hideKeyboard(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")

        // Question 1 of 2.
        let position = element(app, "answerPosition")
        XCTAssertTrue(waitForText(position, "Question 1 of 2", timeout: 15), "the bar doesn't say which question: \(text(of: position))")
        let prompt = element(app, "answerPrompt")
        XCTAssertEqual(text(of: prompt), Self.stepsQuestion)
        for index in 1...3 {
            let option = optionButton(app, index)
            revealInBar(app, option)
            XCTAssertTrue(option.exists, "no button for option \(index) of question 1")
            XCTAssertTrue(option.label.contains(Self.stepsTitles[index - 1]), "option \(index) reads \(option.label)")
            XCTAssertGreaterThanOrEqual(option.frame.height, 43.5, "option \(index) is too small to tap")
        }
        XCTAssertTrue(optionButton(app, 1).label.contains("Recommended"), "option 1 doesn't say Recommended")
        XCTAssertFalse(optionButton(app, 4).exists, "a fourth option on a question of three")
        assertInOrder(app, options: 3)
        let field = element(app, "answerWriteInField")
        revealInBar(app, field)
        XCTAssertTrue(field.exists, "no Write-in field on question 1")
        let skip = app.buttons.matching(identifier: "answerSkip").firstMatch
        revealInBar(app, skip)
        XCTAssertEqual(skip.label, "Skip Question")
        XCTAssertFalse(app.buttons["answerSubmit"].exists, "Submit on a single-select question")
        XCTAssertFalse(element(app, "answerSubmitsAll").exists, "question 1 of 2 says it submits all answers")
        XCTAssertNil(sends(app), "something was sent before any tap: \(sends(app)?.last ?? "")")
        paneShots(app, "answer steps question 1 of 2")

        // One tap: step 1's answer, and nothing to press until question 2 is up. The answer going moves nothing
        // that can be pressed: question 1's options, its Write-in and Skip stay where they were, off.
        let first = optionButton(app, 1)
        revealInBar(app, first)
        XCTAssertTrue(waitEnabled(first), "option 1 never took a tap")
        let bar = element(app, "paneAgentBar")
        let before = AnswerLayoutProbe.reachable(AnswerLayoutProbe.frames(bar))
        first.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "the tap sent nothing")
        XCTAssertEqual(sends(app)?.last, "option 1 #1")
        let note = element(app, "answerNote")
        XCTAssertTrue(waitForText(note, Self.awaitingNext, timeout: 5), "the bar doesn't say question 2 is coming: \(text(of: note))")
        assertSameFrames(before, AnswerLayoutProbe.frames(bar), "answer sent, between the questions")
        XCTAssertEqual(enabledAnswerControls(app), [], "something takes a tap between the questions")
        attachScreen("answer steps between the questions")

        // Question 2 of 2.
        XCTAssertTrue(waitForText(position, "Question 2 of 2", timeout: 15), "question 2 never came: \(text(of: position))")
        XCTAssertEqual(sends(app)?.count, 1, "more than one send for one tap")
        XCTAssertEqual(text(of: prompt), Self.stepsQuestion2)
        assertFitsSideways(app, position: position)
        let caption = element(app, "answerSubmitsAll")
        revealInBar(app, caption)
        XCTAssertEqual(text(of: caption), Self.submitsAll)
        XCTAssertFalse(element(app, "answerWriteInField").exists, "a Write-in field on a multi-select question")
        // On arrival, unscrolled: Submit and Skip are in view under the options that scroll, not below the fold.
        for action in ["answerSubmit", "answerSkip"] {
            let button = app.buttons.matching(identifier: action).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 5), "no \(action) on question 2")
            XCTAssertTrue(isPinned(app, button), "\(action) isn't in view under question 2's options: it is at \(button.frame), the panel at \(element(app, "agentAnswerPanel").frame), its options at \(scrolled(app).frame)")
        }
        let inTerminal = element(app, "answerWriteInTerminal")
        revealInBar(app, inTerminal)
        XCTAssertEqual(text(of: inTerminal), Self.writeInInTerminal)
        for index in 1...4 {
            let option = optionButton(app, index)
            revealInBar(app, option)
            XCTAssertTrue(option.exists, "no box for option \(index) of question 2")
            XCTAssertTrue(option.label.contains(Self.stepsTitles2[index - 1]), "option \(index) reads \(option.label)")
            XCTAssertEqual(option.value as? String, "unchecked", "option \(index) starts ticked")
            XCTAssertFalse(option.isSelected, "option \(index) starts selected")
        }
        let submit = app.buttons.matching(identifier: "answerSubmit").firstMatch
        revealInBar(app, submit)
        XCTAssertTrue(submit.exists, "no Submit on the multi-select question")
        XCTAssertEqual(submit.label, "Submit All Answers")
        // Past the settle: still off, with nothing ticked.
        XCTAssertTrue(waitEnabled(optionButton(app, 2)), "option 2 never took a tap")
        XCTAssertFalse(submit.isEnabled, "Submit All Answers is on with nothing ticked")

        // Ticks send nothing.
        for index in [2, 3] {
            let option = optionButton(app, index)
            revealInBar(app, option)
            XCTAssertTrue(waitEnabled(option), "option \(index) never took a tick")
            option.tap()
            XCTAssertTrue(waitFor(timeout: 5) { option.value as? String == "checked" }, "option \(index) didn't tick: \(option.value ?? "")")
            XCTAssertTrue(option.isSelected, "a ticked option doesn't say it is selected")
        }
        XCTAssertEqual(optionButton(app, 1).value as? String, "unchecked")
        XCTAssertEqual(optionButton(app, 4).value as? String, "unchecked")
        XCTAssertEqual(sends(app)?.count, 1, "a tick sent something: \(sends(app)?.last ?? "")")
        revealInBar(app, submit)
        XCTAssertTrue(waitEnabled(submit), "Submit All Answers stays off with two options ticked")
        paneShots(app, "answer steps question 2 of 2 ticked")
        for index in [2, 3] {
            XCTAssertEqual(optionButton(app, index).value as? String, "checked", "option \(index) lost its tick to the appearance")
        }

        // Submit: both ticked options in one send, for step 2, and then nothing more.
        revealInBar(app, submit)
        XCTAssertTrue(waitEnabled(submit), "Submit All Answers went off")
        submit.tap()
        XCTAssertTrue(waitForSend(app, count: 2), "Submit sent nothing")
        XCTAssertEqual(sends(app)?.last, "options 2,3 #2")
        XCTAssertTrue(waitForText(note, Self.allSent, timeout: 10), "the bar doesn't say all answers went: \(text(of: note))")
        XCTAssertEqual(enabledAnswerControls(app), [], "an answered call still takes an answer")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 2, "more than one send for one tap")
        attachScreen("answer steps all sent")
        closeTab(app)
    }

    /// The same two questions on the triage deck's card: options, Submit and Skip Question at least 44 pt tall, no
    /// Open Pane between the questions (the answer went from here), and the same sends.
    func testStepsOnTheTriageDeck() throws {
        executionTimeAllowance = 480
        let app = launch(scenario: "steps", extra: ["-FakeStepGap", "2"])
        newPane(app)
        // A second Pane: the deck is offered once two agents need the user.
        splitRight(app)
        let deck = openDeck(app)
        let position = part(deck, "answerPosition")
        XCTAssertTrue(waitForText(position, "Question 1 of 2", timeout: 10), "the card doesn't say which question: \(text(of: position))")
        for index in 1...3 {
            let option = deck.buttons.matching(identifier: "answerOption-\(index)").firstMatch
            XCTAssertTrue(option.exists, "no button for option \(index) on the card")
            XCTAssertGreaterThanOrEqual(option.frame.height, 43.5, "option \(index) on the card is too small to tap")
        }
        let skip = deck.buttons.matching(identifier: "answerSkip").firstMatch
        XCTAssertTrue(skip.exists, "no Skip Question on the card")
        XCTAssertGreaterThanOrEqual(skip.frame.height, 43.5, "Skip Question on the card is too small to tap")
        XCTAssertFalse(part(deck, "answerOpenPane").exists, "Open Pane on a question the card can answer")
        attachScreen("answer steps deck question 1 of 2")

        let first = deck.buttons.matching(identifier: "answerOption-1").firstMatch
        XCTAssertTrue(waitEnabled(first), "option 1 never took a tap on the card")
        first.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "the tap sent nothing")
        XCTAssertEqual(sends(app)?.last, "option 1 #1")
        let note = part(deck, "answerNote")
        XCTAssertTrue(waitForText(note, Self.awaitingNext, timeout: 5), "the card doesn't say question 2 is coming: \(text(of: note))")
        XCTAssertEqual(enabledAnswerControls(deck), [], "something takes a tap between the questions")
        XCTAssertFalse(part(deck, "answerOpenPane").exists, "Open Pane between the questions")

        XCTAssertTrue(waitForText(position, "Question 2 of 2", timeout: 15), "question 2 never came to the card: \(text(of: position))")
        XCTAssertFalse(part(deck, "answerOpenPane").exists, "Open Pane on a question the card can answer")
        for index in 1...4 {
            let option = deck.buttons.matching(identifier: "answerOption-\(index)").firstMatch
            XCTAssertTrue(option.exists, "no box for option \(index) on the card")
            XCTAssertGreaterThanOrEqual(option.frame.height, 43.5, "option \(index) on the card is too small to tap")
        }
        let submit = deck.buttons.matching(identifier: "answerSubmit").firstMatch
        XCTAssertTrue(submit.exists, "no Submit on the card")
        XCTAssertEqual(submit.label, "Submit All Answers")
        XCTAssertGreaterThanOrEqual(submit.frame.height, 43.5, "Submit on the card is too small to tap")
        XCTAssertGreaterThanOrEqual(skip.frame.height, 43.5, "Skip Question on the card is too small to tap")
        for index in [2, 3] {
            let option = deck.buttons.matching(identifier: "answerOption-\(index)").firstMatch
            XCTAssertTrue(waitEnabled(option), "option \(index) never took a tick on the card")
            option.tap()
            XCTAssertTrue(waitFor(timeout: 5) { option.value as? String == "checked" }, "option \(index) didn't tick on the card")
        }
        XCTAssertEqual(sends(app)?.count, 1, "a tick sent something: \(sends(app)?.last ?? "")")
        XCTAssertTrue(waitEnabled(submit), "Submit All Answers stays off on the card with two options ticked")
        attachScreen("answer steps deck question 2 of 2 ticked")
        submit.tap()
        XCTAssertTrue(waitForSend(app, count: 2), "Submit on the card sent nothing")
        XCTAssertEqual(sends(app)?.last, "options 2,3 #2")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 2, "more than one send for one tap")
        closeDeck(app, deck)
        closeNewestWorkspace(app)
    }

    /// A multi-select question that takes only Skip from here (an option already ticked in the terminal, or a
    /// Pane too short for every option): its options are there to read and take no tap, a line says why, Skip
    /// Question takes a tap and the deck's card offers Open Pane. Skip sends a skip for that step.
    func testStepsSkipOnly() throws {
        executionTimeAllowance = 420
        let app = launch(scenario: "steps-skiponly")
        newPane(app)
        hideKeyboard(app)
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "the Pane's bar has no answer panel")
        XCTAssertTrue(waitForText(element(app, "answerPosition"), "Question 2 of 2", timeout: 10), "the bar doesn't say which question")
        for index in 1...4 {
            let option = element(app, "answerOption-\(index)")
            revealInBar(app, option)
            XCTAssertTrue(option.exists, "option \(index) isn't there to read")
        }
        let why = element(app, "answerSkipOnly")
        revealInBar(app, why)
        XCTAssertEqual(text(of: why), Self.skipOnly)
        XCTAssertFalse(app.buttons["answerSubmit"].exists, "Submit on a question that takes only Skip")
        let skip = app.buttons.matching(identifier: "answerSkip").firstMatch
        revealInBar(app, skip)
        XCTAssertTrue(waitEnabled(skip), "Skip Question never took a tap")
        XCTAssertEqual(enabledAnswerControls(app), ["answerSkip"], "more than Skip takes a tap")
        XCTAssertNil(sends(app), "something was sent before any tap: \(sends(app)?.last ?? "")")
        paneShots(app, "answer steps skip only bar")

        // A second Pane: the deck is offered once two agents need the user.
        splitRight(app)
        let deck = openDeck(app)
        XCTAssertTrue(part(deck, "answerSkipOnly").waitForExistence(timeout: 5), "the card doesn't say why only Skip goes")
        XCTAssertTrue(part(deck, "answerOpenPane").exists, "no Open Pane on a question to finish in the terminal")
        let deckSkip = deck.buttons.matching(identifier: "answerSkip").firstMatch
        XCTAssertTrue(waitEnabled(deckSkip), "Skip Question never took a tap on the card")
        XCTAssertEqual(enabledAnswerControls(deck), ["answerSkip"], "more than Skip takes a tap on the card")
        attachScreen("answer steps skip only deck")
        deckSkip.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "Skip Question sent nothing")
        XCTAssertEqual(sends(app)?.last, "skip #2")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 1, "more than one send for one tap")
        closeDeck(app, deck)
        closeNewestWorkspace(app)
    }

    /// Every way a step is shown without anything to press, on the deck's card: the note says why in the policy's
    /// own words, nothing takes a tap, and Open Pane is there only where the question is answered in the terminal
    /// (not while an answer of ours is on its way or the page is changing). `steps-back`, `steps-stale` and
    /// `steps-slow` get there by a tap on the card. The fifth question of five, past the four listed, has no words
    /// of its own: its position is all the bar shows (screenshots in light and in dark).
    func testStepsViewOnlyReasons() throws {
        executionTimeAllowance = 1200
        let reasons: [(scenario: String, note: String, openPane: Bool)] = [
            ("steps-pagenotshowing", Self.pageNotShowing, true),
            ("steps-notlisted", Self.notListed, true),
            ("steps-notanswerable", Self.notAnswerable, true),
            ("steps-offline", Self.inTheTerminal, true),
            ("steps-back", Self.answeredFromHere, true),
            ("steps-stale", Self.movedOn, false),
            ("steps-slow", Self.sending, false),
        ]
        for (scenario, wanted, openPane) in reasons {
            let app = launch(scenario: scenario, extra: scenario == "steps-stale" ? ["-FakeStepGap", "3"] : [])
            newPane(app)
            hideKeyboard(app)
            XCTAssertTrue(element(app, "agentAnswerPanel").waitForExistence(timeout: 15), "\(scenario): the Pane's bar has no answer panel")
            if scenario == "steps-notlisted" {
                let note = element(app, "answerNote")
                revealInBar(app, note)
                XCTAssertTrue(waitForText(note, wanted), "\(scenario): the bar's note reads \(text(of: note))")
                XCTAssertEqual(text(of: element(app, "answerPosition")), "Question 5 of 5")
                XCTAssertFalse(element(app, "answerPrompt").exists, "\(scenario): a question drawn for one that isn't listed")
                XCTAssertEqual(enabledAnswerControls(app), [], "\(scenario): something takes a tap in the bar")
                paneShots(app, "answer steps not listed bar")
            }
            // A second Pane: the deck is offered once two agents need the user.
            splitRight(app)

            let deck = openDeck(app)
            let note = part(deck, "answerNote")
            let tapped = deck.buttons.matching(identifier: "answerOption-1").firstMatch
            switch scenario {
            case "steps-back":
                // Answer question 1; question 2 shows, and a second later the picker is back on question 1.
                XCTAssertTrue(waitEnabled(tapped), "\(scenario): option 1 never took a tap")
                tapped.tap()
                XCTAssertTrue(waitForSend(app, count: 1), "\(scenario): the tap sent nothing")
                XCTAssertEqual(sends(app)?.last, "option 1 #1")
                // Question 2 shows for a second only: the note says when the picker is back.
                XCTAssertTrue(waitForText(note, wanted, timeout: 15), "\(scenario): the picker never went back: \(text(of: note))")
                XCTAssertEqual(text(of: part(deck, "answerPosition")), "Question 1 of 2")
            case "steps-stale", "steps-slow":
                XCTAssertTrue(waitEnabled(tapped), "\(scenario): option 1 never took a tap")
                tapped.tap()
                XCTAssertTrue(waitForSend(app, count: 1), "\(scenario): the tap sent nothing")
                XCTAssertEqual(sends(app)?.last, "option 1 #1")
            default:
                // Past any settle.
                sleep(1)
            }
            XCTAssertTrue(waitForText(note, wanted, timeout: 5), "\(scenario): the card's note reads \(text(of: note))")
            XCTAssertEqual(enabledAnswerControls(deck), [], "\(scenario): something takes a tap on the card")
            XCTAssertEqual(part(deck, "answerOpenPane").exists, openPane,
                           "\(scenario): Open Pane is \(openPane ? "missing" : "there") for \(wanted)")
            attachScreen("answer \(scenario) deck")
            if scenario == "steps-stale" {
                // Then the question that shows now, to answer.
                XCTAssertTrue(waitForText(part(deck, "answerPosition"), "Question 2 of 2", timeout: 10), "\(scenario): question 2 never came")
                XCTAssertTrue(waitEnabled(deck.buttons.matching(identifier: "answerOption-1").firstMatch),
                              "\(scenario): question 2 takes no tick")
                XCTAssertNotEqual(text(of: note), Self.movedOn, "\(scenario): still waiting for the page")
                XCTAssertFalse(part(deck, "answerOpenPane").exists, "\(scenario): Open Pane on a question the card can answer")
            }
            XCTAssertEqual(sends(app)?.count ?? 0, ["steps-back", "steps-stale", "steps-slow"].contains(scenario) ? 1 : 0,
                           "\(scenario): sends \(sends(app)?.last ?? "")")
            closeDeck(app, deck)
            closeNewestWorkspace(app)
            app.terminate()
        }
    }

    /// `busy` with steps: the screen hadn't caught up with typed input. The app sends once more by itself after a
    /// moment, and only once: with `steps-busy` that second send goes and the bar says the answer went, never that
    /// it failed; with `steps-busy2` it is refused too, the bar says to try again, and the option takes a tap again.
    func testStepsBusy() throws {
        executionTimeAllowance = 420
        var app = launch(scenario: "steps-busy")
        newPane(app)
        hideKeyboard(app)
        var option = optionButton(app, 1)
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option, timeout: 15), "option 1 never took a tap")
        option.tap()
        var note = element(app, "answerNote")
        var seen: Set<String> = []
        XCTAssertTrue(waitFor(timeout: 10) {
            seen.insert(self.text(of: note))
            return self.text(of: note) == Self.awaitingNext
        }, "the bar doesn't say question 2 is coming: \(text(of: note))")
        XCTAssertFalse(seen.contains(Self.catchingUp), "the bar said the answer failed before the app's own second send")
        XCTAssertEqual(sends(app)?.count, 2, "one tap: the refused send and the app's one more")
        XCTAssertEqual(sends(app)?.last, "option 1 #1")
        XCTAssertEqual(enabledAnswerControls(app), [], "something takes a tap between the questions")
        closeTab(app)
        app.terminate()

        app = launch(scenario: "steps-busy2")
        newPane(app)
        hideKeyboard(app)
        option = optionButton(app, 1)
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option, timeout: 15), "option 1 never took a tap")
        option.tap()
        note = element(app, "answerNote")
        XCTAssertTrue(waitForText(note, Self.catchingUp), "the bar doesn't say to try again: \(text(of: note))")
        XCTAssertEqual(sends(app)?.count, 2, "one tap: the refused send and the app's one more")
        XCTAssertEqual(sends(app)?.last, "option 1 #1")
        sleep(2)
        XCTAssertEqual(sends(app)?.count, 2, "sent again by itself more than once")
        revealInBar(app, option)
        XCTAssertTrue(waitEnabled(option), "the refused option takes no second tap")
        revealInBar(app, note)
        attachScreen("answer steps busy")
        option.tap()
        XCTAssertTrue(waitForSend(app, count: 4), "the second tap sent nothing (or not once more)")
        XCTAssertTrue(waitForText(note, Self.catchingUp), "the bar dropped the refusal: \(text(of: note))")
        sleep(1)
        XCTAssertEqual(sends(app)?.count, 4, "one tap, one send and one more")
        closeTab(app)
    }

    /// The rule (`AgentAnswerPanel.body`): between a press and the next step nothing that can be pressed moves, on
    /// every path, and the note saying why a press was refused and Open Pane (where offered) are on screen. Question 2
    /// of `steps-refused` (multi-select, its options scroll upright and sideways): a tick on the lowest box in view, then
    /// Submit All Answers, refused `not_showing`, then pressed again (`assertAPressMovesNothing`). On the Pane's bar
    /// and the Briefing's (which offers Open Pane), upright and sideways, at the usual text size and at Accessibility
    /// L; and sideways at Accessibility XXXL, where the bar draws at Accessibility L and stays within 220 pt. On the
    /// Pane's bar the terminal keeps two lines, and "Fit to phone" lies over nothing above it.
    func testStepsAPressMovesNothingOnQuestion2() throws {
        try pressMovesNothingMatrix(scenario: "steps-refused", single: false)
    }

    /// The same on question 1 of `steps-refused1` (single-select, with the Write-in; it fits without scrolling upright
    /// and scrolls sideways): a press on the lowest option in view, refused, then pressed again.
    func testStepsAPressMovesNothingOnQuestion1() throws {
        try pressMovesNothingMatrix(scenario: "steps-refused1", single: true)
    }

    /// The same on the triage deck's card (which scrolls with the card, and offers Open Pane), for both questions, at
    /// the usual text size and at Accessibility L. The card is filled from the top: what it says under the controls
    /// can't move them, and it says it in a line always as tall.
    func testStepsAPressMovesNothingOnTheDeck() throws {
        executionTimeAllowance = 900
        var app = launch(scenario: "steps-refused")
        newPane(app)
        // A second Pane: the deck is offered once two agents need the user.
        splitRight(app)
        app.terminate()
        let large = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        for (scenario, single) in [("steps-refused1", true), ("steps-refused", false)] {
            for (size, extra) in [("usual text", [String]()), ("large text", large)] {
                app = launch(scenario: scenario, extra: AnswerLayoutProbe.gated + extra)
                if app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 5) { leavePane(app) }
                app.showTab("Agents")
                let triage = app.buttons["triageDeckButton"]
                XCTAssertTrue(triage.waitForExistence(timeout: 15), "no Triage button with two agents asking")
                triage.tap()
                let deck = element(app, "agentTriageDeck")
                XCTAssertTrue(deck.waitForExistence(timeout: 5), "the triage deck didn't open")
                XCTAssertTrue(part(deck, "agentAnswerPanel").waitForExistence(timeout: 5), "the deck's card has no answer panel")
                assertAPressMovesNothing(app, in: deck, single: single, openPane: true, limit: nil,
                                         place: "question \(single ? 1 : 2), the deck's card, \(size)")
                closeDeck(app, deck)
                app.terminate()
            }
        }
        app = launch(scenario: "steps-refused")
        if app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 5) { leavePane(app) }
        closeNewestWorkspace(app)
    }

    /// `assertAPressMovesNothing` on the Pane's bar and the Briefing's, upright and sideways, at the usual text size
    /// and at Accessibility L, each on a new launch (so each starts with nothing sent); and, for question 2, the
    /// Pane's bar sideways at Accessibility XXXL. The Pane is made and closed at the usual size (the Pane's menu is
    /// long at the large one).
    private func pressMovesNothingMatrix(scenario: String, single: Bool) throws {
        executionTimeAllowance = 1500
        var app = launch(scenario: scenario)
        newPane(app)
        app.terminate()
        defer { XCUIDevice.shared.orientation = .portrait }
        let large = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        let largest = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        var paths: [(size: String, extra: [String], sideways: Bool, briefing: Bool)] = []
        for (size, extra) in [("usual text", [String]()), ("large text", large)] {
            for sideways in [false, true] {
                for briefing in [false, true] { paths.append((size, extra, sideways, briefing)) }
            }
        }
        if !single { paths.append(("largest text", largest, true, false)) }
        for path in paths {
            let place = "question \(single ? 1 : 2), \(path.briefing ? "the Briefing's" : "the Pane's") bar, "
                + "\(path.sideways ? "sideways" : "upright"), \(path.size)"
            XCUIDevice.shared.orientation = .portrait
            app = launch(scenario: scenario, extra: ["-FakeAgentBriefing", "YES"] + AnswerLayoutProbe.gated + path.extra)
            reopenNewestPane(app)
            if path.briefing {
                let modes = app.segmentedControls["paneModeToggle"]
                XCTAssertTrue(modes.waitForExistence(timeout: 10), "\(place): no Briefing and Terminal choice")
                modes.buttons["Briefing"].tap()
                XCTAssertTrue(element(app, "paneBriefingView").waitForExistence(timeout: 5), "\(place): no Briefing")
            }
            let window = app.windows.firstMatch
            if path.sideways {
                XCUIDevice.shared.orientation = .landscapeLeft
                XCTAssertTrue(waitFor(timeout: 10) { window.frame.width > window.frame.height }, "\(place): the app didn't turn sideways")
            }
            sleep(1)
            hideKeyboard(app)
            // Sideways the bar stays within 220 pt at every text size. Upright it takes what the terminal leaves (a
            // third of the height, at least), and the terminal keeps its two lines either way.
            let limit: CGFloat? = path.sideways ? 220 : nil
            assertAPressMovesNothing(app, in: element(app, "paneAgentBar"), single: single, openPane: path.briefing,
                                     limit: limit, place: place)
            if !path.briefing { assertTerminalKeepsItsRoom(app, place: place) }
            if !path.sideways, !path.extra.isEmpty {
                let scroll = app.scrollViews.matching(identifier: "answerPanelScroll").firstMatch
                let panel = element(app, "agentAnswerPanel")
                XCTAssertGreaterThanOrEqual(panel.frame.minY, app.navigationBars.firstMatch.frame.maxY - 0.5, "\(place): the panel is under the navigation bar")
                XCTAssertGreaterThanOrEqual(scroll.frame.height, 169.5, "\(place): the options have under their 170 pt: \(scroll.frame)")
            }
            app.terminate()
        }
        XCUIDevice.shared.orientation = .portrait
        app = launch(scenario: scenario)
        if app.buttons["Pane actions"].firstMatch.waitForExistence(timeout: 5) { leavePane(app) }
        closeNewestWorkspace(app)
    }

    /// Each step settles on its own (`-AnswerSettle 2`): question 2's boxes and Submit take no tap for about 2 s
    /// after it shows, though question 1's settle is long over.
    func testStepsSettleRestartsOnEachStep() throws {
        let settle = 2.0
        let app = launch(scenario: "steps", extra: ["-AnswerSettle", "\(Int(settle))"])
        newPane(app)
        hideKeyboard(app)
        let first = optionButton(app, 1)
        revealInBar(app, first)
        XCTAssertTrue(waitEnabled(first, timeout: 15), "option 1 never took a tap")
        first.tap()
        XCTAssertTrue(waitForSend(app, count: 1), "the tap sent nothing")

        let position = element(app, "answerPosition")
        XCTAssertTrue(waitFor(timeout: 15) { self.text(of: position) == "Question 2 of 2" }, "question 2 never came")
        let shown = Date()
        let box = optionButton(app, 2)
        let submit = app.buttons.matching(identifier: "answerSubmit").firstMatch
        XCTAssertTrue(box.exists, "no box for option 2")
        XCTAssertFalse(box.isEnabled, "question 2 takes a tick as soon as it shows")
        XCTAssertFalse(submit.exists && submit.isEnabled, "Submit is on as soon as question 2 shows")
        attachScreen("answer steps question 2 settling")
        XCTAssertTrue(waitEnabled(box, timeout: settle + 10), "question 2's boxes never came on")
        let after = Date().timeIntervalSince(shown)
        XCTAssertGreaterThan(after, settle - 0.8, "question 2 took a tick \(after) s after it showed, inside a \(settle) s settle")
        XCTAssertEqual(sends(app)?.count, 1, "something was sent when the settle ended: \(sends(app)?.last ?? "")")
        closeTab(app)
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

    /// Through the Mac's dev clothod with `agent.answer.steps`: the stand-in reports the user's own call of two
    /// questions by its hook (`!askquiz`), says it is blocked and draws agy's picker for it (`?quiz`, clothod's own).
    /// The app answers it a step at a time, as a user would: question 1 of 2, option 1; then question 2 of 2, options
    /// 2 and 3 ticked and Submit All Answers. The picker gets "1", then "23" and Enter, and reports both answers, and
    /// nothing else reached it.
    func testEndToEndTwoQuestionsAnsweredFromTheApp() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.standIn + "/has-steps"),
                          "this clothod has no agent.answer.steps (build.sh wrote no \(Self.standIn)/has-steps): test a dist built from main")
        executionTimeAllowance = 480
        let result = Self.standIn + "/agy.result"
        try? FileManager.default.removeItem(atPath: result)
        let app = launch(["-UITesting"])
        newPane(app)
        let tag = "t\(Int.random(in: 100_000...999_999))"
        typeLine(app, "clear; \(Self.standIn)/agy \(tag)")
        XCTAssertTrue(waitForStandIn(tag, "ready"), "the stand-in didn't start: \(standInLog())")
        typeLine(app, "!askquiz")
        XCTAssertTrue(waitForStandIn(tag, "line !askquiz"), "the stand-in's hook didn't run: \(standInLog())")
        let blocked = "7501;state=blocked:kind=question:app=antigravity:msg=" + Data(Self.stepsQuestion.utf8).base64EncodedString()
        typeLine(app, blocked)
        XCTAssertTrue(waitForStandIn(tag, "line " + blocked), "the stand-in didn't say blocked: \(standInLog())")
        // The picker, with agy's keyboard modes. It is drawn again when the Pane changes size, so putting the
        // keyboard away leaves the whole page on the Pane's screen, where the daemon reads which question is up.
        typeLine(app, "?quiz kitty paste s3 m4")
        hideKeyboard(app)
        XCTAssertTrue(waitForStandIn(tag, "quiz 1"), "the stand-in never drew question 1: \(standInLog())")
        // The app's own banner for the wait covers the navigation bar for a moment: let it go.
        let banner = XCUIApplication(bundleIdentifier: "com.apple.springboard").descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'NotificationShortLookView'")).firstMatch
        if banner.waitForExistence(timeout: 3) { _ = banner.waitForNonExistence(timeout: 15) }

        // Question 1 of 2.
        let position = element(app, "answerPosition")
        XCTAssertTrue(waitForText(position, "Question 1 of 2", timeout: 30), "the bar doesn't offer question 1 of 2: \(text(of: position))")
        XCTAssertEqual(text(of: element(app, "answerPrompt")), Self.stepsQuestion)
        for index in 1...3 {
            let option = optionButton(app, index)
            XCTAssertTrue(option.waitForExistence(timeout: 10), "the bar doesn't offer option \(index)")
            XCTAssertTrue(option.label.contains(Self.stepsTitles[index - 1]), "option \(index) reads \(option.label)")
        }
        XCTAssertFalse(element(app, "fakeAnswerLog").exists, "the made-up sender is on in a run without made-up agents")
        XCTAssertEqual(keys(), "", "something reached the picker before any tap")
        attachScreen("answer e2e quiz question 1 of 2")
        let note = element(app, "answerNote")
        let first = optionButton(app, 1)
        let taps = tapUntilTaken(app, first, "option 1") { !self.keys().isEmpty }
        XCTAssertTrue(waitFor(timeout: 10) { !self.keys().isEmpty }, "no key reached the picker after \(taps) tap(s): \(text(of: note))")
        XCTAssertEqual(keys(), "1", "the picker got something other than option 1's key")

        // Question 2 of 2, once the picker shows it.
        XCTAssertTrue(waitForStandIn(tag, "quiz 2"), "the stand-in never drew question 2: \(standInLog())")
        XCTAssertTrue(waitForText(position, "Question 2 of 2", timeout: 30), "the bar doesn't offer question 2 of 2: \(text(of: position))")
        XCTAssertEqual(text(of: element(app, "answerPrompt")), Self.stepsQuestion2)
        for index in [2, 3] {
            let option = optionButton(app, index)
            revealInBar(app, option)
            XCTAssertTrue(waitEnabled(option, timeout: 15), "option \(index) never took a tick")
            option.tap()
            XCTAssertTrue(waitFor(timeout: 5) { option.value as? String == "checked" }, "option \(index) didn't tick")
        }
        XCTAssertEqual(keys(), "1", "a tick reached the picker")
        let submit = app.buttons.matching(identifier: "answerSubmit").firstMatch
        revealInBar(app, submit)
        XCTAssertEqual(submit.label, "Submit All Answers")
        attachScreen("answer e2e quiz question 2 of 2 ticked")
        _ = tapUntilTaken(app, submit, "Submit All Answers") { self.keys().count > 1 }

        // What agy got, and what it reports.
        XCTAssertTrue(waitFor(timeout: 15) {
            ((try? String(contentsOfFile: result, encoding: .utf8)) ?? "").trimmingCharacters(in: .newlines) == "A1: 1\nA2: 2, 3"
        }, "the picker reports \((try? String(contentsOfFile: result, encoding: .utf8)) ?? "nothing"); it got \(keys().debugDescription)")
        XCTAssertTrue(waitForStandIn(tag, "quiz done"), "the picker didn't end with the answers: \(standInLog())")
        XCTAssertTrue(waitFor(timeout: 15) { self.text(of: note) == Self.allSent || !self.element(app, "agentAnswerPanel").exists },
                      "the bar doesn't say all answers went: \(text(of: note))")
        XCTAssertEqual(enabledAnswerControls(app), [], "an answered call still takes an answer")
        // Only those answers: a digit for question 1, then the boxes and Enter. No Write-in, no second write.
        sleep(1)
        XCTAssertEqual(keys(), "1" + "23\r", "the picker got more than the two answers")
        attachScreen("answer e2e quiz answered")
        closeTab(app)
    }

    /// Through the Mac's dev clothod with `agent.answer.steps`: the stand-in asks its one question (`!ask`) with agy's
    /// picker (`?quiz ... post s3`). A Write-in typed in the Pane's bar and sent reaches the picker as agy's own Write-in
    /// (agy reports `A1: text staging42`), and the stand-in then reports the call over (its PostToolUse), so the question
    /// ends and the panel goes. The Write-in kept the keyboard until then; then the Pane's terminal has it: a line typed
    /// goes to the stand-in.
    func testEndToEndWriteInThenTheTerminalHasTheKeyboard() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.standIn + "/has-steps"),
                          "this clothod has no agent.answer.steps (build.sh wrote no \(Self.standIn)/has-steps): test a dist built from main")
        executionTimeAllowance = 480
        let result = Self.standIn + "/agy.result"
        try? FileManager.default.removeItem(atPath: result)
        let app = launch(["-UITesting"])
        newPane(app)
        let tag = "t\(Int.random(in: 100_000...999_999))"
        typeLine(app, "clear; \(Self.standIn)/agy \(tag)")
        XCTAssertTrue(waitForStandIn(tag, "ready"), "the stand-in didn't start: \(standInLog())")
        typeLine(app, "!ask")
        XCTAssertTrue(waitForStandIn(tag, "line !ask"), "the stand-in's hook didn't run: \(standInLog())")
        let blocked = "7501;state=blocked:kind=question:app=antigravity:msg=" + Data(Self.standInQuestion.utf8).base64EncodedString()
        typeLine(app, blocked)
        XCTAssertTrue(waitForStandIn(tag, "line " + blocked), "the stand-in didn't say blocked: \(standInLog())")
        typeLine(app, "?quiz kitty paste post s3")
        hideKeyboard(app)
        XCTAssertTrue(waitForStandIn(tag, "quiz 1"), "the stand-in never drew its picker: \(standInLog())")
        // The app's own banner for the wait covers the navigation bar for a moment: let it go.
        let banner = XCUIApplication(bundleIdentifier: "com.apple.springboard").descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'NotificationShortLookView'")).firstMatch
        if banner.waitForExistence(timeout: 3) { _ = banner.waitForNonExistence(timeout: 15) }

        let keyBar = app.buttons.matching(identifier: "key.hideKeyboard").firstMatch
        let field = element(app, "answerWriteInField")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the bar offers no Write-in for the question")
        XCTAssertFalse(element(app, "fakeAnswerLog").exists, "the made-up sender is on in a run without made-up agents")
        revealInBar(app, field)
        XCTAssertTrue(waitEnabled(field, timeout: 15), "the Write-in field never took the keyboard")
        field.tap()
        field.typeText("staging42")
        XCTAssertTrue(hasKeyboard(field), "the Write-in field doesn't have the keyboard")
        XCTAssertFalse(keyBar.exists, "the terminal's key bar is up while the Write-in has the keyboard")
        XCTAssertEqual(keys(), "", "typing the Write-in reached the picker")
        attachScreen("answer e2e write-in typed")
        let send = app.buttons.matching(identifier: "answerWriteInSend").firstMatch
        let taps = tapUntilTaken(app, send, "Send") { !self.keys().isEmpty }
        XCTAssertTrue(waitFor(timeout: 10) { !self.keys().isEmpty }, "nothing reached the picker after \(taps) tap(s): \(text(of: element(app, "answerNote")))")

        // What agy got, and what it reports; then its PostToolUse ends the question.
        XCTAssertTrue(waitFor(timeout: 15) {
            ((try? String(contentsOfFile: result, encoding: .utf8)) ?? "").trimmingCharacters(in: .newlines) == "A1: text staging42"
        }, "the picker reports \((try? String(contentsOfFile: result, encoding: .utf8)) ?? "nothing"); it got \(keys().debugDescription)")
        XCTAssertTrue(waitForStandIn(tag, "posted"), "the stand-in didn't report the call over: \(standInLog())")
        XCTAssertTrue(element(app, "agentAnswerPanel").waitForNonExistence(timeout: 20), "the question never ended in the app")
        XCTAssertTrue(keyBar.waitForExistence(timeout: 5), "the question ended and the terminal didn't get the keyboard")
        XCTAssertFalse(field.exists && hasKeyboard(field), "the Write-in field still has the keyboard")
        attachScreen("answer e2e write-in, question over, the terminal has the keyboard")

        // The terminal takes the typing: a line goes to the stand-in, which takes lines again.
        let line = "typed-after-\(tag)"
        app.typeText(line + "\n")
        XCTAssertTrue(waitForStandIn(tag, "line " + line), "a line typed once the question ended didn't reach the terminal: \(standInLog())")
        closeTab(app)
    }

    /// Taps `control` until the daemon takes the answer (`taken`), as a user would: a tap the daemon refused because
    /// the page wasn't provably on the Pane's screen yet (not_showing), or the screen hadn't caught up with input
    /// (busy, after the app's own one more send), leaves the control on, and the next tap is a new send. A refusal
    /// types nothing. Returns how many taps it took.
    @discardableResult
    private func tapUntilTaken(_ app: XCUIApplication, _ control: XCUIElement, _ what: String, taken: () -> Bool) -> Int {
        let note = element(app, "answerNote")
        var taps = 0
        for _ in 1...10 {
            revealInBar(app, control)
            XCTAssertTrue(waitEnabled(control, timeout: 15), "\(what) never took a tap")
            let before = keys()
            control.tap()
            taps += 1
            sleep(1)
            let deadline = Date().addingTimeInterval(8)
            var again = false
            while Date() < deadline {
                if taken() { break }
                if [Self.notShowing, Self.catchingUp].contains(text(of: note)), control.exists, control.isEnabled {
                    again = true
                    break
                }
                usleep(200_000)
            }
            if !again { break }
            XCTAssertEqual(keys(), before, "a refused answer typed something")
        }
        return taps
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

    /// Splits the Pane on screen to the right, for a second Pane (and so a second made-up agent).
    private func splitRight(_ app: XCUIApplication) {
        openMenu(app, item: "Split right")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '2 '")).firstMatch.waitForExistence(timeout: 10),
                      "Split right didn't make a second Pane")
    }

    /// From the Pane on screen to the triage deck (two agents must need the user), with its card's answer panel.
    private func openDeck(_ app: XCUIApplication) -> XCUIElement {
        leavePane(app)
        app.showTab("Agents")
        let triage = app.buttons["triageDeckButton"]
        XCTAssertTrue(triage.waitForExistence(timeout: 15), "no Triage button with two agents asking")
        triage.tap()
        let deck = element(app, "agentTriageDeck")
        XCTAssertTrue(deck.waitForExistence(timeout: 5), "the triage deck didn't open")
        XCTAssertTrue(part(deck, "agentAnswerPanel").waitForExistence(timeout: 5), "the deck's card has no answer panel")
        return deck
    }

    private func closeDeck(_ app: XCUIApplication, _ deck: XCUIElement) {
        let done = app.buttons["triageDeckDone"]
        if done.waitForExistence(timeout: 3) { done.tap() }
        XCTAssertTrue(deck.waitForNonExistence(timeout: 5), "the deck is still open")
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

    /// The element with this identifier under `root` (the triage deck).
    private func part(_ root: XCUIElement, _ identifier: String) -> XCUIElement {
        root.descendants(matching: .any).matching(identifier: identifier).firstMatch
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

    /// The answer controls under `root` (the app, or the triage deck) that would take a tap or text: option buttons
    /// (and the boxes of a multi-select step), Submit, Skip Question, the Write-in field and its Send. Empty for a
    /// question that is only shown.
    private func enabledAnswerControls(_ root: XCUIElement) -> [String] {
        let buttons = root.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'answerOption-' OR identifier IN {'answerSkip', 'answerWriteInSend', 'answerSubmit'}"))
        var found = buttons.allElementsBoundByIndex.filter { $0.exists && $0.isEnabled }.map(\.identifier)
        for field in [root.textFields.matching(identifier: "answerWriteInField").firstMatch,
                      root.textViews.matching(identifier: "answerWriteInField").firstMatch] where field.exists && field.isEnabled {
            found.append("answerWriteInField")
        }
        return found
    }

    /// Everything the answer panel draws, wherever it is on screen.
    private func answerParts(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'answerOption-' OR identifier IN {'agentAnswerPanel', 'answerPrompt', 'answerWriteInField', "
                + "'answerWriteInSend', 'answerSkip', 'answerNote', 'answerMoreOptions', 'answerOpenPane', 'fakeAnswerLog', "
                + "'answerPosition', 'answerSubmit', 'answerSubmitsAll', 'answerSkipOnly', 'answerWriteInTerminal'}"))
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
            if isShown(target, in: area) || isPinned(app, target) { return }
            let away = target.frame.midY - area.frame.midY
            let step = max(-100, min(100, away))
            let middle = area.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            middle.withOffset(CGVector(dx: 0, dy: step / 2))
                .press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -step / 2)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }

    /// What scrolls in the Pane's bar: the panel's question and options, or the bar itself where the panel
    /// is all it holds.
    private func scrolled(_ app: XCUIApplication) -> XCUIElement {
        let scroll = app.scrollViews.matching(identifier: "answerPanelScroll").firstMatch
        if scroll.exists { return scroll }
        let panel = element(app, "agentAnswerPanel")
        return panel.exists ? panel : element(app, "paneAgentBar")
    }

    /// Held sideways (a short height), the bar's panel stays within the window, under the navigation bar: the
    /// step's position is in view, and so are Submit and Skip, and the terminal keeps two lines. Then upright again.
    private func assertFitsSideways(_ app: XCUIApplication, position: XCUIElement) {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer {
            XCUIDevice.shared.orientation = .portrait
            _ = waitFor(timeout: 10) { app.windows.firstMatch.frame.height > app.windows.firstMatch.frame.width }
        }
        let window = app.windows.firstMatch
        XCTAssertTrue(waitFor(timeout: 10) { window.frame.width > window.frame.height }, "the app didn't turn sideways")
        sleep(1)
        let bar = element(app, "paneAgentBar")
        XCTAssertTrue(waitForText(position, "Question 2 of 2", timeout: 5), "no position held sideways: \(text(of: position))")
        XCTAssertLessThanOrEqual(bar.frame.height, window.frame.height + 0.5,
                                 "held sideways, the bar (\(bar.frame)) is taller than the window (\(window.frame))")
        let navigation = app.navigationBars.firstMatch
        if navigation.exists {
            XCTAssertGreaterThanOrEqual(position.frame.minY, navigation.frame.maxY - 0.5,
                                        "held sideways, the position (\(position.frame)) is under the navigation bar (\(navigation.frame))")
        }
        XCTAssertGreaterThanOrEqual(position.frame.minY, window.frame.minY, "held sideways, the position is off the top: \(position.frame)")
        for action in ["answerSubmit", "answerSkip"] {
            let button = app.buttons.matching(identifier: action).firstMatch
            XCTAssertTrue(isPinned(app, button), "held sideways, \(action) isn't in view under the options: it is at \(button.frame), the panel at \(element(app, "agentAnswerPanel").frame)")
            XCTAssertLessThanOrEqual(button.frame.maxY, window.frame.maxY + 0.5, "held sideways, \(action) is off the bottom: \(button.frame)")
        }
        assertTerminalKeepsItsRoom(app, place: "held sideways")
        attachScreen("answer steps question 2 of 2 sideways")
    }

    /// Back on the Pane this test made, after a relaunch: the app may come back on it, or else it is the newest
    /// Workspace on Machines. The keyboard put away.
    private func reopenNewestPane(_ app: XCUIApplication) {
        let actions = app.buttons["Pane actions"].firstMatch
        if !actions.waitForExistence(timeout: 5) {
            app.showTab("Machines")
            app.newestWorkspaceRow().tap()
            XCTAssertTrue(actions.waitForExistence(timeout: 15), "couldn't reopen the test's Pane")
        }
        hideKeyboard(app)
    }

    /// Whether the element sits in the panel under its scrolling question (Submit, Skip, the note), in view.
    /// What scrolls is never taken for it: one cut at the fold lies over those, and isn't in view.
    private func isPinned(_ app: XCUIApplication, _ target: XCUIElement) -> Bool {
        let scroll = app.scrollViews.matching(identifier: "answerPanelScroll").firstMatch
        guard scroll.exists, target.exists else { return false }
        let inScroll = scroll.descendants(matching: .any).matching(identifier: target.identifier).firstMatch.exists
        return !inScroll && target.frame.minY >= scroll.frame.maxY - 0.5
            && isShown(target, in: element(app, "agentAnswerPanel"))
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
