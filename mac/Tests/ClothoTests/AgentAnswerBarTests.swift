import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// A Pane whose Antigravity agent waits on a question in its picker shows it in a bar at its bottom: the
/// options as the picker lists them, Write-in and Skip, each one `agent.answer` and never typed text.
/// Nothing can be pressed until the question has been the bar's for `AskBar.settleDelay`. Quick Reply
/// never opens for such an agent.
@MainActor
final class AgentAnswerBarTests: XCTestCase {
    private var window: NSWindow!
    private var backend: FakeBackend!
    private var store: ModelStore!
    private var settleDelay: TimeInterval = 0
    private var answers: [(id: String, index: Int?, answer: AgentAnswer)] = []
    private var keyboardReturns = 0

    private nonisolated static let labels = ["(Recommended) Option A – everything looks good", "Option B – testing another choice",
                                 "Option C – just checking the layout"]

    override func setUp() async throws {
        _ = NSApplication.shared
        settleDelay = AskBar.settleDelay
        AskBar.settleDelay = 0
        answers = []
        keyboardReturns = 0
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        backend = FakeBackend(extraFeatures: ["agent.decide", "agent.answer", "pane.keys"])
        store = ModelStore(backend: backend)
        try await store.start()
    }

    override func tearDown() async throws {
        AskBar.settleDelay = settleDelay
        store.stop()
        window.close()
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func host(frame: NSRect = NSRect(x: 0, y: 0, width: 600, height: 500)) async throws -> (PaneHostView, PaneID) {
        let created = try await backend.createWorkspace(name: "One", spawn: SpawnOptions(command: ["/bin/sleep", "30"]))
        try await waitFor("the pane") { store.state.pane(created.pane) != nil }
        let host = PaneHostView(pane: store.state.pane(created.pane)!, store: store, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.frame = frame
        host.onAnswerQuestion = { [unowned self] target, answer in
            self.answers.append((target.questionID, target.index, answer))
        }
        host.onReturnKeyboard = { [unowned self] in self.keyboardReturns += 1 }
        window.contentView!.addSubview(host)
        host.layoutSubtreeIfNeeded()
        return (host, created.pane)
    }

    /// What a sync gives the host, from the model: the chrome with the agent's answer policy.
    private func sync(_ host: PaneHostView, _ pane: PaneID, sending: Bool = false, failure: AgentAnswerFailure? = nil) {
        let agent = store.state.pane(pane)?.agent
        var chrome = PaneChrome(agent: agent, command: store.state.pane(pane)?.command, cwd: "/p/clotho", home: nil,
                                canDecide: store.features.contains(.agentDecide))
        chrome.answerPolicy = agent?.answerPolicy(canAnswer: store.features.contains(.agentAnswer))
        chrome.answerSending = sending
        chrome.answerFailure = failure
        host.chrome = chrome
        host.layoutSubtreeIfNeeded()
    }

    private func asking(state: AgentInfo.State = .waiting, question: AgentQuestion? = AgentQuestion(id: "q1", answer: ["option", "text", "skip"], options: 3),
                        multiSelect: Bool = false, labels: [String] = labels,
                        prompt: String = "Which test option would you like to pick?") -> AgentInfo {
        AgentInfo(kind: "antigravity", state: state, source: "hook", message: prompt,
                  session: UUID().uuidString,
                  questions: [AskQuestion(question: prompt, multiSelect: multiSelect,
                                          options: labels.map { AskQuestionOption(label: $0) })],
                  question: question)
    }

    private func set(_ info: AgentInfo?, in host: PaneHostView, _ pane: PaneID) async throws {
        backend.setAgent(pane, info)
        try await waitFor("the agent") { store.state.pane(pane)?.agent?.session == info?.session }
        sync(host, pane)
    }

    // MARK: The bar

    func testAWaitingQuestionShowsItsOptionsWriteInAndSkip() async throws {
        let (host, pane) = try await host()
        XCTAssertNil(host.answerBar)
        try await set(asking(), in: host, pane)

        let bar = try XCTUnwrap(host.answerBar, "the question shows in a bar")
        XCTAssertNil(host.askBar, "a picker question is no permission request")
        XCTAssertTrue(bar.superview === host)
        XCTAssertFalse(bar.isCompact)
        XCTAssertEqual(bar.label.stringValue, "Which test option would you like to pick?")
        XCTAssertEqual(bar.answerView.style, .bar)
        XCTAssertEqual(bar.answerView.optionButtons.map(\.title), Self.labels, "the options in the picker's order, words kept")
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy(\.isEnabled))
        XCTAssertEqual(bar.answerView.writeInField?.placeholderString, "Write-in…")
        XCTAssertEqual(bar.answerView.skipButton?.title, "Skip")
        let titles = bar.descendants(of: NSButton.self).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.title)
        XCTAssertFalse(titles.contains("Allow"), "\(titles)")
        XCTAssertFalse(titles.contains("Deny"), "\(titles)")
        XCTAssertGreaterThan(bar.frame.height, AskBar.height)
        XCTAssertEqual(bar.frame.maxY, host.bounds.height - AskBar.margin, accuracy: 1, "at the Pane's bottom")
        XCTAssertGreaterThanOrEqual(bar.answerView.frame.height, bar.answerView.preferredHeight(forWidth: bar.answerView.frame.width) - 1,
                                    "every control is inside the bar")
    }

    /// A question longer than one line wraps in the bar (to `questionLines` lines), and so do its options:
    /// in a narrow Pane too, the user reads what is asked before answering.
    func testALongQuestionAndItsOptionsWrapInTheBar() async throws {
        let prompt = "The migration touches both caches and the index. Which of the two caches should the daemon keep while the index is rebuilt, and what should happen to the entries that were written after the last checkpoint?"
        let long = ["(Recommended) Keep both caches, rebuild them from the index once the migration has finished, and drop only the entries that fail their checksum",
                                            "Drop the disk cache now and let the daemon rebuild it lazily, one entry at a time, as the Panes ask for them",
                                            "Ask again"]
        for width in [760.0, 420.0, 380.0] as [CGFloat] {
            let (host, pane) = try await host(frame: NSRect(x: 0, y: 0, width: width, height: 700))
            try await set(asking(labels: long, prompt: prompt), in: host, pane)
            let bar = try XCTUnwrap(host.answerBar)
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(bar.isCompact, "\(width)")
            XCTAssertEqual(bar.label.stringValue, prompt)
            XCTAssertGreaterThanOrEqual(bar.shownQuestionLines, 2, "the question takes more than one line at \(width)")
            XCTAssertLessThanOrEqual(bar.shownQuestionLines, AgentAnswerBar.questionLines)
            XCTAssertGreaterThanOrEqual(bar.answerView.optionButtons[0].shownLineCount, 2, "so does a long option at \(width)")
            XCTAssertEqual(bar.answerView.optionButtons[2].shownLineCount, 1)
            for button in bar.answerView.optionButtons {
                let frame = button.convert(button.bounds, to: bar)
                XCTAssertTrue(bar.bounds.insetBy(dx: 4, dy: 4).contains(frame), "inside the bar at \(width): \(frame) in \(bar.bounds)")
            }
            XCTAssertTrue(host.bounds.contains(bar.frame), "the bar is inside its Pane at \(width)")
            XCTAssertGreaterThanOrEqual(bar.answerView.frame.height, bar.answerView.preferredHeight(forWidth: bar.answerView.frame.width) - 1,
                                        "every control is inside the bar at \(width)")
            host.removeFromSuperview()
        }
        // A one-line question stays one line.
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        XCTAssertEqual(host.answerBar?.shownQuestionLines, 1)
    }

    func testNoBarBeforeTheAgentWaitsOrWithoutAttention() async throws {
        let (host, pane) = try await host()
        // The hook reported the question; Antigravity's `blocked` has not arrived.
        try await set(asking(state: .running, question: nil), in: host, pane)
        XCTAssertNil(host.answerBar, "it still runs: no bar yet")

        try await set(asking(), in: host, pane)
        XCTAssertNotNil(host.answerBar)

        // Questions gone (the picker closed): the bar goes.
        try await set(AgentInfo(kind: "antigravity", state: .running, source: "hook", session: "after"), in: host, pane)
        XCTAssertNil(host.answerBar)
    }

    func testAPressWaitsForTheSettleAndGoesOnce() async throws {
        AskBar.settleDelay = 0.3
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)

        XCTAssertTrue(bar.isSettling)
        XCTAssertFalse(bar.canAnswer)
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy { !$0.isEnabled }, "inside the settle every control is off")
        XCTAssertEqual(bar.answerView.writeInField?.isEnabled, false)
        XCTAssertEqual(bar.answerView.skipButton?.isEnabled, false)
        bar.answerView.optionButtons[1].performClick(nil)
        bar.answerView.skipButton?.performClick(nil)
        // Even a press that got past the disabled button is refused by the bar.
        bar.answerView.onAnswer?(AgentAnswerTarget(questionID: "q1", index: nil), .option(2))
        XCTAssertTrue(answers.isEmpty, "nothing is sent inside the settle")

        try await waitFor("the settle to end") { bar.answerView.optionButtons.first?.isEnabled == true }
        XCTAssertTrue(bar.canAnswer)
        bar.answerView.optionButtons[1].performClick(nil)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.first?.id, "q1")
        XCTAssertNil(answers.first?.index, "no step without agent.answer.steps")
        XCTAssertEqual(answers.first?.answer, .option(2), "the second button is the picker's second line")

        // The app marks it as on its way: every control is off, and a press sends nothing.
        sync(host, pane, sending: true)
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy { !$0.isEnabled })
        XCTAssertEqual(bar.answerView.skipButton?.isEnabled, false)
        bar.answerView.optionButtons[0].performClick(nil)
        bar.answerView.onAnswer?(AgentAnswerTarget(questionID: "q1", index: nil), .option(1))
        XCTAssertEqual(answers.count, 1, "one press, one answer")
    }

    func testTheKeyboardComingToThePaneStartsTheSettleOver() async throws {
        AskBar.settleDelay = 0.3
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)
        try await waitFor("the settle to end") { bar.canAnswer }

        bar.becameKeyTarget()
        XCTAssertFalse(bar.canAnswer)
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy { !$0.isEnabled })
        bar.answerView.onAnswer?(AgentAnswerTarget(questionID: "q1", index: nil), .skip)
        XCTAssertTrue(answers.isEmpty)
        try await waitFor("the settle to end again") { bar.answerView.optionButtons.first?.isEnabled == true }

        // A new question id settles anew.
        try await set(asking(question: AgentQuestion(id: "q2", answer: ["option"], options: 3)), in: host, pane)
        XCTAssertTrue(host.answerBar === bar)
        XCTAssertFalse(bar.canAnswer)
        XCTAssertNil(bar.answerView.writeInField, "this one lists no Write-in")
        XCTAssertNil(bar.answerView.skipButton)
        try await waitFor("the next question's settle") { bar.canAnswer && bar.answerView.optionButtons.last?.isEnabled == true }
        bar.answerView.optionButtons[2].performClick(nil)
        XCTAssertEqual(answers.first?.id, "q2")
        XCTAssertEqual(answers.first?.answer, .option(3))
    }

    /// The window becoming key while the Write-in is being typed in starts the settle over: nothing can
    /// be sent for 0.5 s, and the field, turned off for that long, has the draft and the keyboard again
    /// when it is back on.
    func testTheWindowBecomingKeyWhileTypingKeepsTheDraftAndGivesTheKeyboardBack() async throws {
        AskBar.settleDelay = 0.3
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)
        try await waitFor("the settle to end") { bar.canAnswer && bar.answerView.writeInField?.isEnabled == true }

        XCTAssertTrue(bar.focusWriteIn())
        let editor = try XCTUnwrap(bar.answerView.writeInField?.currentEditor() as? NSTextView)
        editor.insertText("neither rerun", replacementRange: editor.selectedRange())
        XCTAssertEqual(bar.answerView.writeInText, "neither rerun")
        editor.setSelectedRange(NSRange(location: 7, length: 0))
        XCTAssertTrue(bar.answerView.writeInHasKeyboard)

        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertFalse(bar.canAnswer, "the settle started over")
        XCTAssertEqual(bar.answerView.writeInField?.isEnabled, false)
        XCTAssertEqual(bar.answerView.sendButton?.isEnabled, false)
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy { !$0.isEnabled })
        XCTAssertEqual(bar.answerView.writeInText, "neither rerun", "the draft stays")
        // Nothing goes inside the settle, by Send, by an option or by Return's path.
        bar.answerView.sendButton?.performClick(nil)
        bar.answerView.optionButtons[0].performClick(nil)
        bar.answerView.onAnswer?(AgentAnswerTarget(questionID: "q1", index: nil), .text("neither rerun"))
        XCTAssertTrue(answers.isEmpty)
        XCTAssertEqual(keyboardReturns, 0)

        try await waitFor("the field to come back on") { bar.answerView.writeInField?.isEnabled == true }
        XCTAssertTrue(bar.canAnswer)
        XCTAssertTrue(bar.answerView.writeInHasKeyboard, "the keyboard is back in the field: the next key is not lost")
        XCTAssertEqual(bar.answerView.writeInText, "neither rerun")
        let again = try XCTUnwrap(bar.answerView.writeInField?.currentEditor() as? NSTextView)
        XCTAssertEqual(again.selectedRange(), NSRange(location: 7, length: 0), "the insertion point is where it was, nothing selected")
        again.insertText(",", replacementRange: again.selectedRange())
        XCTAssertEqual(bar.answerView.writeInText, "neither, rerun", "typing goes on where it stopped")
        bar.answerView.sendButton?.performClick(nil)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.last?.answer, .text("neither, rerun"))
    }

    /// The keyboard is not taken back from wherever the user put it during the settle.
    func testTheKeyboardIsNotTakenBackFromTheTerminal() async throws {
        AskBar.settleDelay = 0.3
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)
        try await waitFor("the settle to end") { bar.canAnswer && bar.answerView.writeInField?.isEnabled == true }
        XCTAssertTrue(bar.focusWriteIn())
        bar.answerView.writeInText = "half"

        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(bar.answerView.writeInField?.isEnabled, false)
        // The user clicks somewhere else meanwhile.
        let elsewhere = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 22))
        window.contentView!.addSubview(elsewhere)
        XCTAssertTrue(window.makeFirstResponder(elsewhere))

        try await waitFor("the field to come back on") { bar.answerView.writeInField?.isEnabled == true }
        XCTAssertFalse(bar.answerView.writeInHasKeyboard, "the keyboard stays where the user put it")
        XCTAssertEqual(bar.answerView.writeInText, "half", "the draft stays all the same")
        XCTAssertTrue(answers.isEmpty)
    }

    func testWriteInAndSkipSendTheirAnswers() async throws {
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)

        bar.answerView.writeInText = "  neither, rerun the tests  "
        bar.answerView.sendButton?.performClick(nil)
        XCTAssertEqual(answers.last?.answer, .text("neither, rerun the tests"))
        XCTAssertEqual(keyboardReturns, 1, "the keyboard goes back to the terminal with a Write-in")
        bar.answerView.skipButton?.performClick(nil)
        XCTAssertEqual(answers.last?.answer, .skip)
        XCTAssertEqual(answers.count, 2)
    }

    func testAViewOnlyQuestionShowsItsOptionsAndTheWayToTheTerminal() async throws {
        let (host, pane) = try await host()
        // Multi-select: the daemon lists no way to answer it.
        try await set(asking(question: AgentQuestion(id: "q1", answer: [], options: 3), multiSelect: true), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)
        XCTAssertTrue(bar.answerView.optionButtons.isEmpty)
        XCTAssertEqual(bar.answerView.optionLabels.map(\.stringValue), Self.labels)
        XCTAssertNil(bar.answerView.writeInField)
        XCTAssertNil(bar.answerView.skipButton)
        XCTAssertEqual(bar.answerView.viewOnlyLabel?.stringValue, "Answer in the terminal")
        XCTAssertEqual(bar.answerView.openPaneButton?.title, "Go to Terminal")
        bar.answerView.openPaneButton?.performClick(nil)
        XCTAssertEqual(keyboardReturns, 1, "it hands the keyboard to the Pane")
        bar.answerView.onAnswer?(AgentAnswerTarget(questionID: "q1", index: nil), .option(1))
        XCTAssertTrue(answers.isEmpty, "nothing to send")

        // The picker has more options than the hook listed.
        let six = (1...6).map { "Choice \($0)" }
        try await set(asking(question: AgentQuestion(id: "q3", answer: ["option", "skip"], options: 8), labels: six), in: host, pane)
        XCTAssertEqual(bar.answerView.optionButtons.count, 6)
        XCTAssertEqual(bar.answerView.moreOptionsLabel?.stringValue, "2 more options in the terminal")
    }

    func testARefusalShowsItsWordsInTheBar() async throws {
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)
        let before = bar.frame.height
        sync(host, pane, failure: .notShowing)
        XCTAssertEqual(bar.answerView.failureLabel?.stringValue, AgentAnswerFailure.notShowing.message)
        XCTAssertEqual(bar.answerView.openPaneButton?.title, "Go to Terminal")
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy(\.isEnabled), "the picker may be back: the user may press again")
        XCTAssertEqual(bar.answerView.writeInField?.isEnabled, true)
        XCTAssertEqual(bar.answerView.skipButton?.isEnabled, true)
        XCTAssertTrue(answers.isEmpty, "nothing is sent again on its own")
        XCTAssertGreaterThan(bar.frame.height, before, "the bar grows for the words")

        // The question is over: nothing more to press.
        sync(host, pane, failure: .changed)
        XCTAssertEqual(bar.answerView.failureLabel?.stringValue, AgentAnswerFailure.changed.message)
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy { !$0.isEnabled }, "a stale question takes no answer")
        XCTAssertEqual(bar.answerView.writeInField?.isEnabled, false)
        XCTAssertEqual(bar.answerView.skipButton?.isEnabled, false)

        sync(host, pane, failure: .busy)
        XCTAssertEqual(bar.answerView.failureLabel?.stringValue, AgentAnswerFailure.busy.message)
        XCTAssertTrue(bar.answerView.optionButtons.allSatisfy(\.isEnabled), "after busy the user may press again")
        XCTAssertNil(bar.answerView.openPaneButton)
    }

    // MARK: Room

    func testTheBarTakesRowsAndGivesThemBack() async throws {
        let (host, pane) = try await host()
        let before = host.fittedSize()
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)
        XCTAssertEqual(host.answerBarHeight, bar.frame.height + AskBar.margin, accuracy: 0.5)
        let with = host.fittedSize()
        XCTAssertEqual(with.cols, before.cols)
        let cell = host.cellSize.height
        XCTAssertEqual(CGFloat(before.rows - with.rows), host.answerBarHeight / cell, accuracy: 1.01,
                       "the terminal loses the bar's rows")

        try await set(AgentInfo(kind: "antigravity", state: .running, source: "hook", session: "after"), in: host, pane)
        XCTAssertNil(host.answerBar)
        XCTAssertEqual(host.answerBarHeight, 0)
        XCTAssertEqual(host.fittedSize().rows, before.rows)
    }

    func testAShortPaneGetsOneRowWithGoToTerminal() async throws {
        let (host, pane) = try await host(frame: NSRect(x: 0, y: 0, width: 600, height: 150))
        try await set(asking(), in: host, pane)
        let bar = try XCTUnwrap(host.answerBar)
        XCTAssertTrue(bar.isCompact, "the options would take more than half the Pane")
        XCTAssertEqual(bar.frame.height, AskBar.height, accuracy: 0.5)
        XCTAssertTrue(bar.answerView.isHidden)
        XCTAssertFalse(bar.goButton.isHidden)
        XCTAssertEqual(bar.goButton.title, "Go to Terminal")
        bar.goButton.performClick(nil)
        XCTAssertEqual(keyboardReturns, 1)
        bar.answerView.onAnswer?(AgentAnswerTarget(questionID: "q1", index: nil), .option(1))
        XCTAssertTrue(answers.isEmpty, "controls out of sight answer nothing")
        XCTAssertFalse(bar.focusWriteIn())

        // Room again: the whole question.
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(bar.isCompact)
        XCTAssertFalse(bar.answerView.isHidden)
        XCTAssertTrue(bar.goButton.isHidden)
    }

    // MARK: Quick Reply

    func testQuickReplyNeverOpensForAnAgentThatAsksWithItsPicker() async throws {
        let (host, pane) = try await host()
        try await set(asking(), in: host, pane)
        host.beginQuickReply()
        XCTAssertNil(host.quickReplyBar, "typed text can't answer the picker")

        // Before the agent waits there is no bar and still no Quick Reply.
        try await set(asking(state: .running, question: nil), in: host, pane)
        host.beginQuickReply()
        XCTAssertNil(host.quickReplyBar)

        // Any other agent's Quick Reply is as before.
        try await set(AgentInfo(kind: "claude", state: .waiting, source: "hook", session: "claude"), in: host, pane)
        host.beginQuickReply()
        let reply = try XCTUnwrap(host.quickReplyBar)
        XCTAssertEqual(reply.field.placeholderString, "Reply to Claude (Return to send, Esc to close)…")

        // One that is open closes when the Pane's agent starts asking with its picker.
        try await set(asking(), in: host, pane)
        XCTAssertNil(host.quickReplyBar)
        XCTAssertNotNil(host.answerBar)
    }
}
