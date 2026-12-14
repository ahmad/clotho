import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// The question an Antigravity agent's picker shows, as the shared answer view draws it from its policy,
/// and the app's one call that answers it (`agent.answer`): one press, one answer, never a retry. These
/// run on a daemon without `agent.answer.steps` (clothod 0.1.40): they are the proof that every surface is
/// then as in 1.0.31 (`AgentAnswerStepsTests` has the steps).
@MainActor
final class AgentAnswerViewTests: XCTestCase {
    private var window: NSWindow!
    private var answers: [(id: String, index: Int?, answer: AgentAnswer)] = []
    /// What a press answers without `agent.answer.steps`: the question as a whole.
    private let q1 = AgentAnswerTarget(questionID: "q1", index: nil)
    private var opened = 0
    private var stores: [ModelStore] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        answers = []
        opened = 0
    }

    override func tearDown() async throws {
        stores.forEach { $0.stop() }
        stores = []
        window.close()
    }

    private func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private nonisolated static let threeLabels = ["(Recommended) Keep the cache", "Drop it", "Ask me later"]

    /// An Antigravity that asks one question with `labels` as its options, answerable in `ways`.
    private func agent(_ labels: [String] = threeLabels, ways: [String]? = ["option", "text", "skip"], id: String = "q1",
                       inPicker: Int? = nil) -> AgentInfo {
        let question = AskQuestion(question: "What about the cache?", options: labels.map { AskQuestionOption(label: $0) })
        return AgentInfo(kind: "antigravity", state: .waiting, source: "hook", questions: [question],
                         question: ways.map { AgentQuestion(id: id, answer: $0, options: inPicker ?? labels.count) })
    }

    private func policy(_ labels: [String] = threeLabels, ways: [String]? = ["option", "text", "skip"], id: String = "q1",
                        inPicker: Int? = nil, canAnswer: Bool = true) throws -> AgentAnswerPolicy {
        try XCTUnwrap(agent(labels, ways: ways, id: id, inPicker: inPicker).answerPolicy(canAnswer: canAnswer))
    }

    private func view(_ policy: AgentAnswerPolicy, enabled: Bool = true, sending: Bool = false, failure: AgentAnswerFailure? = nil,
                      style: AgentAnswerView.Style = .card) -> AgentAnswerView {
        let view = AgentAnswerView(frame: NSRect(x: 0, y: 0, width: 320, height: 300))
        view.onAnswer = { [unowned self] target, answer in self.answers.append((target.questionID, target.index, answer)) }
        view.onOpenPane = { [unowned self] in self.opened += 1 }
        view.configure(policy: policy, enabled: enabled, sending: sending, failure: failure, style: style, agentName: "Antigravity")
        window.contentView!.addSubview(view)
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// Every control that answers.
    private func answerControls(_ view: AgentAnswerView) -> [NSControl] {
        let others: [NSControl?] = [view.writeInField, view.sendButton, view.skipButton]
        return view.optionButtons + others.compactMap { $0 }
    }

    // MARK: The view

    func testAllThreeWaysDrawOptionsWriteInAndSkip() throws {
        let view = view(try policy())
        XCTAssertEqual(view.optionButtons.map(\.title), Self.threeLabels, "the options in the picker's order, words kept")
        XCTAssertEqual(view.optionButtons.map { $0.accessibilityLabel() }, Self.threeLabels.map { "Answer: \($0)" as String? })
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled))
        XCTAssertEqual(view.writeInField?.placeholderString, "Write-in…")
        XCTAssertEqual(view.sendButton?.title, "Send")
        XCTAssertEqual(view.skipButton?.title, "Skip")
        XCTAssertEqual(view.skipButton?.accessibilityLabel(), "Skip question")
        XCTAssertNotNil(view.writeInField?.accessibilityLabel())
        XCTAssertTrue(view.optionLabels.isEmpty)
        XCTAssertNil(view.viewOnlyLabel)
        XCTAssertNil(view.moreOptionsLabel)
        XCTAssertNil(view.failureLabel)
        XCTAssertNil(view.openPaneButton, "nothing to open the Pane for")
        let titles = allButtons(in: view).map(\.title)
        XCTAssertFalse(titles.contains("Allow"))
        XCTAssertFalse(titles.contains("Deny"))
    }

    private func allButtons(in view: NSView) -> [NSButton] {
        view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? allButtons(in: $0) }
    }

    func testAnOptionsClickAnswersWithItsPlace() throws {
        let view = view(try policy())
        for (offset, button) in view.optionButtons.enumerated() {
            button.performClick(nil)
            XCTAssertEqual(answers.last?.id, "q1")
            XCTAssertNil(answers.last?.index, "no step without agent.answer.steps")
            XCTAssertEqual(answers.last?.answer, .option(offset + 1))
        }
        XCTAssertEqual(answers.count, 3, "one call per press")
    }

    func testWriteInSendsTrimmedTextAndNothingWhenEmpty() throws {
        let view = view(try policy())
        view.sendButton?.performClick(nil)
        XCTAssertTrue(answers.isEmpty, "an empty field sends nothing")
        view.writeInText = "  \n "
        view.sendButton?.performClick(nil)
        XCTAssertTrue(answers.isEmpty, "only spaces sends nothing")
        view.writeInText = "  use sqlite \n"
        view.sendButton?.performClick(nil)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.last?.id, "q1")
        XCTAssertEqual(answers.last?.answer, .text("use sqlite"))
    }

    func testSkipSendsSkip() throws {
        let view = view(try policy())
        view.skipButton?.performClick(nil)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.last?.id, "q1")
        XCTAssertEqual(answers.last?.answer, .skip)
    }

    func testOnlyOptionInTheWaysHasNoFieldAndNoSkip() throws {
        let view = view(try policy(ways: ["option"]))
        XCTAssertEqual(view.optionButtons.count, 3)
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled))
        XCTAssertNil(view.writeInField)
        XCTAssertNil(view.sendButton)
        XCTAssertNil(view.skipButton)
        XCTAssertFalse(view.focusWriteIn(), "no field to give the keyboard to")
    }

    func testOnlyTextAndSkipShowTheOptionsOffButStillAsButtons() throws {
        let view = view(try policy(ways: ["text", "skip"]))
        XCTAssertEqual(view.optionButtons.count, 3)
        XCTAssertTrue(view.optionButtons.allSatisfy { !$0.isEnabled }, "an option can't be picked from here")
        view.optionButtons[0].performClick(nil)
        XCTAssertTrue(answers.isEmpty)
        XCTAssertEqual(view.writeInField?.isEnabled, true)
        XCTAssertEqual(view.skipButton?.isEnabled, true)
    }

    func testAnOptionADigitCannotReachIsOff() throws {
        let labels = (1...6).map { "Option \($0)" }
        // The picker has four lines: the fifth and sixth listed options can't be picked.
        let view = view(try policy(labels, inPicker: 4))
        XCTAssertEqual(view.optionButtons.map(\.isEnabled), [true, true, true, true, false, false])
    }

    func testViewOnlyShowsLabelsTheTerminalNoteAndOpenPane() throws {
        let viewOnly = [try policy(ways: nil), try policy(ways: []), try policy(canAnswer: false)]
        for shown in viewOnly {
            let view = view(shown)
            XCTAssertTrue(view.optionButtons.isEmpty, "nothing to press")
            XCTAssertEqual(view.optionLabels.map(\.stringValue), Self.threeLabels)
            XCTAssertNil(view.writeInField)
            XCTAssertNil(view.sendButton)
            XCTAssertNil(view.skipButton)
            XCTAssertEqual(view.viewOnlyLabel?.stringValue, "Answer in the terminal")
            XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
            XCTAssertEqual(view.openPaneButton?.isEnabled, true)
            view.openPaneButton?.performClick(nil)
            view.removeFromSuperview()
        }
        XCTAssertEqual(opened, 3)
        XCTAssertTrue(answers.isEmpty)
    }

    func testABarSaysGoToTerminal() throws {
        let view = view(try policy(ways: nil), style: .bar)
        XCTAssertEqual(view.openPaneButton?.title, "Go to Terminal")
        view.openPaneButton?.performClick(nil)
        XCTAssertEqual(opened, 1)
    }

    func testAnsweredFromHereWaitsForAntigravity() throws {
        let policy = try XCTUnwrap(agent().answerPolicy(canAnswer: true, answered: true))
        let view = view(policy)
        XCTAssertTrue(view.optionButtons.isEmpty)
        XCTAssertEqual(view.optionLabels.count, 3)
        XCTAssertEqual(view.viewOnlyLabel?.stringValue, "Answered. Waiting for Antigravity.")
    }

    func testUnlistedOptionsSayHowManyMore() throws {
        XCTAssertEqual(view(try policy(inPicker: 5)).moreOptionsLabel?.stringValue, "2 more options in the terminal")
        XCTAssertEqual(view(try policy(inPicker: 4)).moreOptionsLabel?.stringValue, "1 more option in the terminal")
        XCTAssertNil(view(try policy(inPicker: 3)).moreOptionsLabel)
    }

    func testEveryControlIsOffWhileSendingAndWhileNotEnabled() throws {
        for (enabled, sending) in [(true, true), (false, false), (false, true)] {
            let view = view(try policy(), enabled: enabled, sending: sending)
            let controls = answerControls(view)
            XCTAssertEqual(controls.count, 6)
            XCTAssertTrue(controls.allSatisfy { !$0.isEnabled }, "enabled \(enabled), sending \(sending)")
            view.optionButtons[0].performClick(nil)
            view.writeInText = "hello"
            view.sendButton?.performClick(nil)
            view.skipButton?.performClick(nil)
            XCTAssertFalse(view.focusWriteIn())
            view.removeFromSuperview()
        }
        XCTAssertTrue(answers.isEmpty)
    }

    func testEachFailureSaysItsWordsAndOffersThePaneWhereItHelps() throws {
        let cases: [(AgentAnswerFailure, String, Bool)] = [
            (.changed, "This question was already answered or is gone.", true),
            (.notShowing, "The question isn't on the Pane's screen right now. Try again once it is, or answer it in the terminal.", true),
            (.unsupported, "This one can't be answered from here. Answer it in the terminal.", true),
            (.questionPending, "The agent is asking a question. Answer it in the Pane.", true),
            (.busy, "An answer was just sent. Try again in a moment.", false),
            (.other("connection lost"), "connection lost", false),
        ]
        for (failure, words, offersPane) in cases {
            let view = view(try policy(), failure: failure)
            XCTAssertEqual(view.failureLabel?.stringValue, words)
            XCTAssertEqual(view.openPaneButton != nil, offersPane, "\(failure)")
            let controls = answerControls(view)
            XCTAssertEqual(controls.count, 6)
            if failure == .changed {
                XCTAssertTrue(controls.allSatisfy { !$0.isEnabled }, "stale: the question is over, nothing more goes for it")
            } else {
                // A refusal marks nothing at the daemon: what it would still take stays to press. (Which
                // way `unsupported` turned off is the policy's `refusedWays`.)
                XCTAssertTrue(controls.allSatisfy(\.isEnabled), "\(failure): the user may press again")
            }
            view.removeFromSuperview()
        }
        // The view never presses again itself.
        XCTAssertTrue(answers.isEmpty)
        for failure in [AgentAnswerFailure.busy, .notShowing] {
            let again = view(try policy(), failure: failure)
            again.optionButtons[1].performClick(nil)
            XCTAssertEqual(answers.last?.answer, .option(2), "\(failure)")
            again.removeFromSuperview()
        }
        XCTAssertEqual(answers.count, 2, "one press, one answer")
        let stale = view(try policy(), failure: .changed)
        stale.optionButtons[1].performClick(nil)
        stale.writeInText = "hello"
        stale.sendButton?.performClick(nil)
        stale.skipButton?.performClick(nil)
        XCTAssertEqual(answers.count, 2, "a stale question takes nothing")
    }

    /// After `unsupported` from a Write-in only the Write-in is off: the options and Skip still answer,
    /// and the words say it is the Write-in that can't go from here.
    func testARefusedWriteInTurnsOffOnlyTheWriteIn() throws {
        let refused = try XCTUnwrap(agent().answerPolicy(canAnswer: true, refused: [.text]))
        let view = view(refused, failure: .unsupported)
        XCTAssertEqual(view.failureLabel?.stringValue, "The Write-in can't be sent from here. Type it in the terminal.")
        XCTAssertNil(view.writeInRefusedLabel, "said once")
        XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
        XCTAssertEqual(view.writeInField?.isEnabled, false)
        XCTAssertEqual(view.sendButton?.isEnabled, false)
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled))
        XCTAssertEqual(view.skipButton?.isEnabled, true)
        XCTAssertFalse(view.focusWriteIn())

        view.writeInText = "use redis"
        view.sendButton?.performClick(nil)
        XCTAssertTrue(answers.isEmpty, "a Write-in is not sent again")
        view.optionButtons[2].performClick(nil)
        XCTAssertEqual(answers.last?.answer, .option(3))
        view.skipButton?.performClick(nil)
        XCTAssertEqual(answers.last?.answer, .skip)
        XCTAssertEqual(answers.count, 2)

        // Another answer began and was refused for the moment: the field still says why it is off.
        view.configure(policy: refused, enabled: true, sending: false, failure: .busy, style: .card, agentName: "Antigravity")
        XCTAssertEqual(view.failureLabel?.stringValue, AgentAnswerFailure.busy.message)
        XCTAssertEqual(view.writeInRefusedLabel?.stringValue, "The Write-in can't be sent from here. Type it in the terminal.")
        XCTAssertEqual(view.writeInField?.isEnabled, false)
        XCTAssertEqual(view.writeInText, "use redis", "the draft stays, to read")
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled))
        view.configure(policy: refused, enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertNil(view.failureLabel)
        XCTAssertNotNil(view.writeInRefusedLabel)

        // Skip refused alone.
        let noSkip = self.view(try XCTUnwrap(agent().answerPolicy(canAnswer: true, refused: [.skip])), failure: .unsupported)
        XCTAssertEqual(noSkip.skipButton?.isEnabled, false)
        XCTAssertEqual(noSkip.writeInField?.isEnabled, true)
        XCTAssertTrue(noSkip.optionButtons.allSatisfy(\.isEnabled))
        XCTAssertEqual(noSkip.failureLabel?.stringValue, AgentAnswerFailure.unsupported.message)
    }

    /// The Write-in field stops at the daemon's 512 characters, with a count once it is near them: a
    /// Write-in is never refused for its length.
    func testTheWriteInFieldStopsAtTheLimitAndCounts() throws {
        let view = view(try policy())
        let count = try XCTUnwrap(view.writeInCountLabel)
        XCTAssertTrue(count.isHidden, "no count for a short answer")
        view.writeInText = String(repeating: "a", count: 400)
        XCTAssertTrue(count.isHidden)
        view.writeInText = String(repeating: "a", count: 480)
        XCTAssertFalse(count.isHidden)
        XCTAssertEqual(count.stringValue, "480/512")
        XCTAssertEqual(count.accessibilityLabel(), "480 of 512 characters")

        // Set whole (a draft carried over): cut to the limit.
        view.writeInText = String(repeating: "b", count: 700)
        XCTAssertEqual(view.writeInText.count, 512)
        XCTAssertEqual(count.stringValue, "512/512")

        // Typed and pasted: the field takes no more than the limit, whoever its delegate is.
        view.writeInText = String(repeating: "a", count: 510)
        view.writeInField?.delegate = nil
        XCTAssertTrue(view.focusWriteIn())
        let editor = try XCTUnwrap(view.writeInField?.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 510, length: 0))
        editor.insertText("xyz", replacementRange: editor.selectedRange())
        XCTAssertEqual(view.writeInText, String(repeating: "a", count: 510) + "xy")
        XCTAssertEqual(count.stringValue, "512/512")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.insertText(String(repeating: "P", count: 50), replacementRange: editor.selectedRange())
        XCTAssertEqual(view.writeInText.count, 512, "a paste at the limit adds nothing")
        XCTAssertFalse(view.writeInText.contains("P"))
        XCTAssertEqual(editor.selectedRange().location, 0)

        // What is sent fits.
        view.sendButton?.performClick(nil)
        guard case .text(let sent)? = answers.last?.answer else { return XCTFail("no Write-in sent") }
        XCTAssertEqual(sent.unicodeScalars.count, 512)

        // Back under the limit, the count goes again.
        view.writeInText = "short"
        XCTAssertTrue(count.isHidden)
        // The count sits in the Write-in's row: showing it changes no height.
        let short = view.preferredHeight(forWidth: 320)
        view.writeInText = String(repeating: "a", count: 512)
        XCTAssertEqual(view.preferredHeight(forWidth: 320), short, accuracy: 0.5)
    }

    /// A redraw that turns the Write-in field off while it is typed in (a settle, an answer on its way)
    /// keeps the draft, and the field has the keyboard and its insertion point again when it is back on.
    func testTheKeyboardReturnsToTheWriteInWhenItIsBackOn() throws {
        let view = view(try policy())
        XCTAssertTrue(view.focusWriteIn())
        let editor = try XCTUnwrap(view.writeInField?.currentEditor() as? NSTextView)
        editor.insertText("half a thought", replacementRange: editor.selectedRange())
        editor.setSelectedRange(NSRange(location: 4, length: 0))

        view.configure(policy: try policy(), enabled: false, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertEqual(view.writeInField?.isEnabled, false)
        XCTAssertFalse(view.writeInHasKeyboard)
        XCTAssertEqual(view.writeInText, "half a thought")
        // Redrawn again while off (a failure's words): still owed.
        view.configure(policy: try policy(), enabled: false, sending: false, failure: .busy, style: .card, agentName: "Antigravity")
        XCTAssertFalse(view.writeInHasKeyboard)

        view.configure(policy: try policy(), enabled: true, sending: false, failure: .busy, style: .card, agentName: "Antigravity")
        XCTAssertTrue(view.writeInHasKeyboard, "the keyboard is back")
        XCTAssertEqual(view.writeInText, "half a thought")
        let again = try XCTUnwrap(view.writeInField?.currentEditor() as? NSTextView)
        XCTAssertEqual(again.selectedRange(), NSRange(location: 4, length: 0), "not all selected: the next key adds, it doesn't replace")

        // A redraw with the field on keeps both as well.
        view.configure(policy: try policy(), enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertTrue(view.writeInHasKeyboard)
        XCTAssertEqual((view.writeInField?.currentEditor() as? NSTextView)?.selectedRange(), NSRange(location: 4, length: 0))

        // Not for another question, and not once the user put the keyboard elsewhere.
        view.configure(policy: try policy(), enabled: false, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        view.configure(policy: try policy(id: "q2"), enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertFalse(view.writeInHasKeyboard, "a new question doesn't take the keyboard")
        XCTAssertEqual(view.writeInText, "")

        XCTAssertTrue(view.focusWriteIn())
        view.configure(policy: try policy(id: "q2"), enabled: false, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        let elsewhere = NSTextField(frame: NSRect(x: 0, y: 320, width: 80, height: 22))
        window.contentView!.addSubview(elsewhere)
        XCTAssertTrue(window.makeFirstResponder(elsewhere))
        view.configure(policy: try policy(id: "q2"), enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertFalse(view.writeInHasKeyboard, "the keyboard stays where the user put it")
        XCTAssertTrue(window.firstResponder === elsewhere.currentEditor() || window.firstResponder === elsewhere)
    }

    func testAnOptionLabelWithControlCharactersIsDrawnSanitized() throws {
        let hostile = "Use \u{1B}[31mred\u{202E} text"
        let view = view(try policy(["Plain", hostile]))
        let title = view.optionButtons[1].title
        XCTAssertEqual(title, DiffText.display(hostile))
        XCTAssertFalse(title.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x202E })
        XCTAssertEqual(view.optionButtons[1].accessibilityLabel(), "Answer: \(DiffText.display(hostile))")
        view.optionButtons[1].performClick(nil)
        XCTAssertEqual(answers.last?.id, "q1")
        XCTAssertEqual(answers.last?.answer, .option(2), "the place in the picker is what goes, never the label")

        let readOnly = self.view(try policy(["Plain", hostile], ways: nil))
        XCTAssertEqual(readOnly.optionLabels[1].stringValue, DiffText.display(hostile))
    }

    func testTheWriteInDraftStaysForTheSameQuestionOnly() throws {
        let view = view(try policy())
        view.writeInText = "half a thought"
        view.configure(policy: try policy(), enabled: true, sending: true, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertEqual(view.writeInText, "half a thought")
        XCTAssertEqual(view.writeInField?.isEnabled, false)
        view.configure(policy: try policy(), enabled: true, sending: false, failure: .busy, style: .card, agentName: "Antigravity")
        XCTAssertEqual(view.writeInText, "half a thought", "after busy it can be sent again as it is")
        view.configure(policy: try policy(id: "q2"), enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertEqual(view.writeInText, "", "another question starts empty")
    }

    private nonisolated static let longLabels = ["(Recommended) Keep both caches, rebuild them from the index once the migration has finished, and drop only the entries that fail their checksum",
                                            "Drop the disk cache now and let the daemon rebuild it lazily, one entry at a time, as the Panes ask for them",
                                            "Ask again"]

    /// An answer can't be taken back: an option too long for one line wraps, so its words can be read
    /// before it is pressed. A short one stays one line, as wide as its words.
    func testALongOptionWrapsInsteadOfBeingCut() throws {
        for style in [AgentAnswerView.Style.card, .bar, .drawer] {
            let view = view(try policy(Self.longLabels), style: style)
            view.frame.size = NSSize(width: 320, height: view.preferredHeight(forWidth: 320))
            view.layoutSubtreeIfNeeded()
            let buttons = view.optionButtons
            XCTAssertEqual(buttons.map(\.title), Self.longLabels, "every word kept, \(style)")
            for button in buttons {
                XCTAssertLessThanOrEqual(button.frame.width, 320.5, "inside the view, \(style)")
                XCTAssertLessThanOrEqual(button.shownLineCount, AnswerOptionButton.maxLines)
                XCTAssertGreaterThanOrEqual(button.frame.height, button.size(forWidth: 320).height - 0.5, "room for every line, \(style)")
            }
            XCTAssertGreaterThanOrEqual(buttons[0].shownLineCount, 2, "the long option takes more than one line, \(style)")
            XCTAssertGreaterThanOrEqual(buttons[1].shownLineCount, 2, "\(style)")
            XCTAssertEqual(buttons[2].shownLineCount, 1, "a short one stays one line, \(style)")
            XCTAssertLessThan(buttons[2].frame.width, 160, "and as wide as its words, \(style)")
            XCTAssertEqual(buttons[0].toolTip, Self.longLabels[0])

            let short = self.view(try policy(["One", "Two", "Three"]), style: style)
            XCTAssertGreaterThan(view.preferredHeight(forWidth: 320), short.preferredHeight(forWidth: 320) + 20,
                                 "the wrapped lines count in the height, \(style)")
            XCTAssertLessThan(view.preferredHeight(forWidth: 900), view.preferredHeight(forWidth: 320), "wider needs less, \(style)")
            buttons[0].performClick(nil)
            XCTAssertEqual(answers.last?.answer, .option(1), "a wrapped option answers as any other, \(style)")
        }
    }

    func testALongViewOnlyOptionWrapsToo() throws {
        let view = view(try policy(Self.longLabels, ways: []))
        view.frame.size = NSSize(width: 320, height: view.preferredHeight(forWidth: 320))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.optionButtons.isEmpty)
        XCTAssertEqual(view.optionLabels.map(\.stringValue), Self.longLabels)
        XCTAssertEqual(view.optionLabels.map(\.maximumNumberOfLines), [3, 3, 3])
        XCTAssertGreaterThan(view.optionLabels[0].frame.height, view.optionLabels[2].frame.height * 1.8, "more than one line")
        // A label's frame reaches 2 pt past its alignment rect at each side.
        XCTAssertLessThanOrEqual(view.optionLabels[0].frame.width, 324.5)
        let short = self.view(try policy(["One", "Two", "Three"], ways: []))
        XCTAssertGreaterThan(view.preferredHeight(forWidth: 320), short.preferredHeight(forWidth: 320) + 20)
    }

    func testFocusAndHeight() throws {
        let view = view(try policy())
        XCTAssertTrue(view.focusWriteIn())
        let three = view.preferredHeight(forWidth: 320)
        XCTAssertGreaterThan(three, 0)
        let six = self.view(try policy((1...6).map { "Option \($0)" })).preferredHeight(forWidth: 320)
        XCTAssertGreaterThan(six, three, "more options need more room")
    }

    // MARK: The app's call

    private func app(features: [String]) async throws -> (AppDelegate, FakeBackend, PaneID, PaneKey) {
        let backend = FakeBackend(extraFeatures: features)
        let app = AppDelegate()
        let session = MachineConnection(machine: .local, backend: backend)
        app.connections[AppDelegate.localKey] = session
        try await session.store.start()
        stores.append(session.store)
        let created = try await backend.createWorkspace(name: "One", spawn: SpawnOptions(command: ["/bin/sleep", "30"]))
        try await waitFor("the pane") { session.store.state.pane(created.pane) != nil }
        backend.setAgent(created.pane, agent())
        try await waitFor("the agent") { session.store.state.pane(created.pane)?.agent?.question?.id == "q1" }
        return (app, backend, created.pane, PaneKey(machine: AppDelegate.localKey, pane: created.pane))
    }

    func testOneCallRecordsOneAnswerWithTheQuestionsID() async throws {
        let (app, backend, pane, key) = try await app(features: ["agent.answer"])
        var changes: [PaneKey] = []
        app.agentAnswers.onChange = { changes.append($0) }

        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(2))
        XCTAssertTrue(app.agentAnswers.isSending(for: key), "on its way from the press on")
        try await waitFor("the answer") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.count, 1)
        XCTAssertEqual(backend.answers.first?.pane, pane)
        XCTAssertEqual(backend.answers.first?.question, "q1")
        XCTAssertNil(backend.answers.first?.index, "no index without agent.answer.steps")
        XCTAssertEqual(backend.answers.first?.answer, .option(2))
        XCTAssertNil(app.agentAnswers.failure(for: key))
        XCTAssertEqual(changes, [key, key], "once as it begins, once as it ends")

        // Answered from here: nothing more to press until Antigravity moves on, and nothing more goes.
        let store = try XCTUnwrap(app.connections[AppDelegate.localKey]?.store)
        try await waitFor("the question to leave the agent") { store.state.pane(pane)?.agent?.question == nil }
        let info = try XCTUnwrap(store.state.pane(pane)?.agent)
        let policy = try XCTUnwrap(app.agentAnswers.policy(for: info, machine: AppDelegate.localKey, pane: pane, canAnswer: true, steps: false))
        XCTAssertEqual(policy.viewOnly, .answered)
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .skip)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.answers.count, 1)
    }

    func testASecondPressWhileOneIsOnItsWaySendsNothing() async throws {
        let (app, backend, pane, key) = try await app(features: ["agent.answer"])
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(1))
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(3))
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .text("and this"))
        try await waitFor("the answer") { !app.agentAnswers.isSending(for: key) }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.answers.count, 1)
        XCTAssertEqual(backend.answers.first?.answer, .option(1))
    }

    func testAStaleAnswerEndsAsChangedAndIsNeverSentAgain() async throws {
        let (app, backend, pane, key) = try await app(features: ["agent.answer"])
        backend.answerError = BackendError(code: "stale", message: "question q1 was already answered or is gone")
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(1))
        try await waitFor("the refusal") { app.agentAnswers.failure(for: key) != nil }
        XCTAssertEqual(app.agentAnswers.failure(for: key), .changed)
        XCTAssertFalse(app.agentAnswers.isSending(for: key))
        XCTAssertEqual(backend.answers.count, 1, "sent once, not retried")

        // The user pressing again sends nothing either: the question is gone.
        backend.answerError = nil
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(1))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.answers.count, 1)
        XCTAssertEqual(app.agentAnswers.failure(for: key), .changed)
    }

    /// `not_showing`: the picker's list was off the screen (the user was in its Write-in screen in the
    /// terminal). Nothing is sent again for the user; their next press is a new send, any way they like.
    func testAfterNotShowingTheUserMayPressAgain() async throws {
        let (app, backend, pane, key) = try await app(features: ["agent.answer"])
        backend.answerError = BackendError(code: "not_showing", message: "the picker is not on the pane's screen")
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(2))
        try await waitFor("the refusal") { app.agentAnswers.failure(for: key) != nil }
        XCTAssertEqual(app.agentAnswers.failure(for: key), .notShowing)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.answers.count, 1, "not sent again for the user")
        let store = try XCTUnwrap(app.connections[AppDelegate.localKey]?.store)
        let info = try XCTUnwrap(store.state.pane(pane)?.agent)
        let policy = try XCTUnwrap(app.agentAnswers.policy(for: info, machine: AppDelegate.localKey, pane: pane, canAnswer: true, steps: false))
        XCTAssertTrue(policy.canAnswer)
        XCTAssertEqual(policy.options.map(\.canPick), [true, true, true])
        XCTAssertTrue(policy.canSendWriteIn)
        XCTAssertTrue(policy.canSkip)

        backend.answerError = nil
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .text("the other one"))
        try await waitFor("the second answer") { backend.answers.count == 2 && !app.agentAnswers.isSending(for: key) }
        XCTAssertNil(app.agentAnswers.failure(for: key))
        XCTAssertEqual(backend.answers.last?.answer, .text("the other one"))
    }

    /// `unsupported` from a Write-in: the Write-in is off for that question, on every surface (they
    /// share the Pane's tracker); an option or Skip still goes.
    func testAfterARefusedWriteInTheOtherWaysStillGo() async throws {
        let (app, backend, pane, key) = try await app(features: ["agent.answer"])
        backend.answerError = BackendError(code: "unsupported", message: "the application has bracketed paste off")
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .text("use redis"))
        try await waitFor("the refusal") { app.agentAnswers.failure(for: key) != nil }
        XCTAssertEqual(app.agentAnswers.failure(for: key), .unsupported)
        let store = try XCTUnwrap(app.connections[AppDelegate.localKey]?.store)
        let info = try XCTUnwrap(store.state.pane(pane)?.agent)
        let policy = try XCTUnwrap(app.agentAnswers.policy(for: info, machine: AppDelegate.localKey, pane: pane, canAnswer: true, steps: false))
        XCTAssertEqual(policy.refusedWays, [.text])
        XCTAssertFalse(policy.canSendWriteIn)
        XCTAssertEqual(policy.options.map(\.canPick), [true, true, true])
        XCTAssertTrue(policy.canSkip)

        backend.answerError = nil
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .text("use redis, please"))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.answers.count, 1, "the daemon would refuse a Write-in again: not sent")
        XCTAssertEqual(app.agentAnswers.failure(for: key), .unsupported)
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .skip)
        try await waitFor("the skip") { backend.answers.count == 2 && !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.last?.answer, .skip)
        XCTAssertNil(app.agentAnswers.failure(for: key))
    }

    /// The `agent` event that takes the `question` back can come before the reply: the policy every
    /// surface draws from says the answer is on its way, then that it was answered.
    func testTheEventBeforeTheReplyReadsAsSendingThenAnswered() async throws {
        let (app, backend, pane, key) = try await app(features: ["agent.answer"])
        backend.answerReplyDelay = 0.4
        let store = try XCTUnwrap(app.connections[AppDelegate.localKey]?.store)
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(1))
        try await waitFor("the daemon's event") { store.state.pane(pane)?.agent?.question == nil }
        XCTAssertTrue(app.agentAnswers.isSending(for: key), "the reply is still on its way")
        let during = try XCTUnwrap(store.state.pane(pane)?.agent)
        var policy = try XCTUnwrap(app.agentAnswers.policy(for: during, machine: AppDelegate.localKey, pane: pane, canAnswer: true, steps: false))
        XCTAssertEqual(policy.viewOnly, .sending)
        XCTAssertEqual(policy.viewOnlyText, "Sending your answer…")

        try await waitFor("the reply") { !app.agentAnswers.isSending(for: key) }
        policy = try XCTUnwrap(app.agentAnswers.policy(for: during, machine: AppDelegate.localKey, pane: pane, canAnswer: true, steps: false))
        XCTAssertEqual(policy.viewOnly, .answered)
        XCTAssertEqual(policy.viewOnlyText, "Answered. Waiting for Antigravity.")
    }

    func testAfterBusyTheUserMayPressAgain() async throws {
        let (app, backend, pane, key) = try await app(features: ["agent.answer"])
        backend.answerError = BackendError(code: "busy", message: "an answer was just sent")
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .skip)
        try await waitFor("the refusal") { app.agentAnswers.failure(for: key) != nil }
        XCTAssertEqual(app.agentAnswers.failure(for: key), .busy)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.answers.count, 1, "not sent again for the user: no busy retry without agent.answer.steps")

        backend.answerError = nil
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .skip)
        try await waitFor("the second answer") { backend.answers.count == 2 && !app.agentAnswers.isSending(for: key) }
        XCTAssertNil(app.agentAnswers.failure(for: key))
    }

    func testNoCallWithoutTheAgentAnswerFeature() async throws {
        let (app, backend, pane, key) = try await app(features: [])
        var changes = 0
        app.agentAnswers.onChange = { _ in changes += 1 }
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: q1, .option(1))
        XCTAssertFalse(app.agentAnswers.isSending(for: key))
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(backend.answers.isEmpty)
        XCTAssertEqual(changes, 0)
    }

    func testAWriteInIsLoggedAsItsLength() {
        XCTAssertEqual(AppDelegate.answerLogText(.text("my secret plan")), "write-in (14 chars)")
        XCTAssertEqual(AppDelegate.answerLogText(.option(3)), "option 3")
        XCTAssertEqual(AppDelegate.answerLogText(.skip), "skip")
        XCTAssertEqual(AppDelegate.answerLogText(.options([1, 3])), "options (2)", "how many, never which")
    }
}
