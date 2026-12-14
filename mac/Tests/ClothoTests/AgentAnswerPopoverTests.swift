import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// The menu bar's Needs you card for an Antigravity agent that asks with its picker (`agent.answer`,
/// clothod 0.1.40): the options as buttons in the picker's order, Write-in and Skip, behind the card's
/// 0.5 s settle; one `agent.answer` per press; read-only without a `question`; today's reply field for
/// a daemon that reports no `questions`. And the agent's kind in every Needs you card's header.
@MainActor
final class AgentAnswerPopoverTests: XCTestCase {
    private nonisolated static let labels = ["(Recommended) Rebase onto main", "Merge main in", "Leave it"]

    private static func asking(question: AgentQuestion?, prompt: String = "How should I update the branch?",
                               labels: [String] = labels) -> AgentInfo {
        AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: prompt,
                  attention: true, needsUser: true,
                  questions: [AskQuestion(question: prompt,
                                          options: labels.map { AskQuestionOption(label: $0) })],
                  question: question)
    }

    private static let offered = AgentQuestion(id: "q1", answer: ["option", "text", "skip"], options: 3)
    /// What a press answers on a daemon without `agent.answer.steps` (these tests' daemon): the question
    /// as a whole, with no step.
    private static let q1 = AgentAnswerTarget(questionID: "q1", index: nil)

    /// The app on the fake backend with one Pane whose agent is `info`, and a popover in a window of its own.
    @MainActor
    private struct Scene {
        let app: AppDelegate
        let fake: FakeBackend
        let pane: PaneID
        let popover: TriagePopoverController
        let window: NSWindow
        let saved: [String: Any]
        let bringsForward: Bool

        var cardKey: String { "\(entry.machine)|\(entry.pane)" }
        var paneKey: PaneKey { PaneKey(machine: entry.machine, pane: pane) }
        let entry: AgentEntry

        func close() {
            window.close()
            ChangesFixture.quit(app)
            ChangesFixture.restore(saved)
            AppDelegate.openingAgentBringsAppForward = bringsForward
        }

        var answerView: AgentAnswerView? { popover.view.descendants(of: AgentAnswerView.self).first }

        /// Every button the card shows that isn't the answer view's own.
        var otherButtons: [NSButton] {
            let own = Set((answerView?.descendants(of: NSButton.self) ?? []).map { ObjectIdentifier($0) })
            return popover.view.descendants(of: NSButton.self)
                .filter { !$0.isHiddenOrHasHiddenAncestor && !own.contains(ObjectIdentifier($0)) }
        }

        var editableFields: [NSTextField] {
            popover.view.descendants(of: NSTextField.self).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
        }
    }

    private func scene(features: String, info: AgentInfo) async throws -> Scene {
        let saved = ChangesFixture.prepare(features: features)
        let bringsForward = AppDelegate.openingAgentBringsAppForward
        AppDelegate.openingAgentBringsAppForward = false
        let app = ChangesFixture.launch()
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        fake.setAgent(pane, info)
        try await ChangesFixture.wait("agent synced") {
            let agent = app.store.state.pane(pane)?.agent
            return agent?.kind == info.kind && agent?.state == .waiting && agent?.questions == info.questions
                && agent?.question == info.question
        }
        let entry = try XCTUnwrap(app.agentEntries(monitoredOnly: false).first { $0.pane == pane })

        let popover = TriagePopoverController(app: app)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 372, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = popover.view
        return Scene(app: app, fake: fake, pane: pane, popover: popover, window: window, saved: saved,
                     bringsForward: bringsForward, entry: entry)
    }

    private static let answering = "pane.keys,agent.decide,agent.answer"

    // MARK: The card

    func testCardShowsTheOptionsInOrderWithWriteInAndSkipAndNoReplyControls() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        // Shown a second ago: the settle has passed.
        s.popover.armGuard(cardKey: s.cardKey, requestID: TriagePopoverController.answerGuardID(question: "q1"),
                           now: Date().addingTimeInterval(-1))
        s.popover.reload()

        let view = try XCTUnwrap(s.answerView, "the card hosts the answer view")
        XCTAssertEqual(view.style, .card)
        XCTAssertEqual(view.optionButtons.map(\.title), Self.labels, "one button per option, in the picker's order")
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled))
        XCTAssertEqual(view.writeInField?.isEnabled, true)
        XCTAssertEqual(view.skipButton?.title, "Skip")
        XCTAssertEqual(view.skipButton?.isEnabled, true)
        XCTAssertNil(view.viewOnlyLabel)
        XCTAssertNil(view.failureLabel)

        // Nothing on the card types a reply: no chip, no "Quick reply to …" field, no Reply, no Resolve.
        let others = s.otherButtons.map(\.title)
        XCTAssertFalse(others.contains("Reply"), "\(others)")
        XCTAssertFalse(others.contains("Resolve"), "\(others)")
        XCTAssertTrue(others.allSatisfy { title in !Self.labels.contains(title) }, "no option chip beside the answer view: \(others)")
        XCTAssertEqual(s.editableFields.count, 1, "the Write-in field is the card's only field")
        XCTAssertTrue(s.editableFields.first === view.writeInField)
        XCTAssertNotEqual(view.writeInField?.placeholderString, "Quick reply to Antigravity…")

        // The question is the card's headline.
        let texts = s.popover.view.descendants(of: NSTextField.self).map(\.stringValue)
        XCTAssertTrue(texts.contains("How should I update the branch?"), "\(texts)")
        XCTAssertTrue(s.fake.answers.isEmpty, "showing the card sends nothing")
    }

    func testAnAnswerWaitsForTheSettleAndGoesOnce() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        let guardID = TriagePopoverController.answerGuardID(question: "q1")

        // A reload keys the card's guard on the question and arms the settle.
        s.popover.reload()
        XCTAssertEqual(s.popover.guards[s.cardKey]?.requestID, guardID)
        XCTAssertEqual(guardID, "answer:q1", "1.0.31's key, without agent.answer.steps")
        XCTAssertEqual(s.popover.guards[s.cardKey]?.isSettling(at: Date()), true)
        let view = try XCTUnwrap(s.answerView)
        XCTAssertEqual(view.optionButtons.count, 3)
        XCTAssertTrue(view.optionButtons.allSatisfy { !$0.isEnabled }, "inside the settle every answer control is off")
        XCTAssertEqual(view.writeInField?.isEnabled, false)
        XCTAssertEqual(view.skipButton?.isEnabled, false)
        view.optionButtons[1].performClick(nil)
        view.skipButton?.performClick(nil)

        // Inside 0.5 s nothing goes, whatever was pressed.
        let t0 = try XCTUnwrap(s.popover.guards[s.cardKey]?.armedAt).addingTimeInterval(-DecisionGuard.defaultSettleDelay)
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .option(2),
                                                       now: t0.addingTimeInterval(0.1)))
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .skip,
                                                       now: t0.addingTimeInterval(0.4)))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(s.fake.answers.isEmpty, "a click inside the settle sends nothing")

        // After it, one answer goes; a second press while it is on its way sends nothing.
        XCTAssertTrue(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .option(2),
                                                      now: t0.addingTimeInterval(0.6)))
        XCTAssertTrue(s.app.agentAnswers.isSending(for: s.paneKey))
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .option(1),
                                                       now: t0.addingTimeInterval(0.7)))
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .skip,
                                                       now: t0.addingTimeInterval(0.8)))
        try await ChangesFixture.wait("the answer reached the backend") { !s.fake.answers.isEmpty }
        try await ChangesFixture.wait("the answer is no longer on its way") { !s.app.agentAnswers.isSending(for: s.paneKey) }
        XCTAssertEqual(s.fake.answers.count, 1, "one agent.answer for one question")
        XCTAssertEqual(s.fake.answers.first?.pane, s.pane)
        XCTAssertEqual(s.fake.answers.first?.question, "q1")
        XCTAssertNil(s.fake.answers.first?.index, "no index without agent.answer.steps")
        XCTAssertEqual(s.fake.answers.first?.answer, .option(2))

        // Answered: `question` left the agent, and the card has nothing more to press.
        try await ChangesFixture.wait("question gone") { s.app.store.state.pane(s.pane)?.agent?.question == nil }
        s.popover.reload(force: true)
        let after = try XCTUnwrap(s.answerView)
        XCTAssertTrue(after.optionButtons.isEmpty)
        XCTAssertNil(after.writeInField)
        XCTAssertNil(after.skipButton)
        XCTAssertEqual(after.viewOnlyLabel?.stringValue, "Answered. Waiting for Antigravity.")
        XCTAssertNil(s.popover.guards[s.cardKey]?.requestID, "nothing left to settle")
        let stale = try XCTUnwrap(s.app.agentEntries(monitoredOnly: false).first { $0.pane == s.pane })
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: stale, target: Self.q1, .option(3),
                                                       now: Date().addingTimeInterval(5)))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(s.fake.answers.count, 1)
    }

    func testANewQuestionArmsTheSettleAgain() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        s.popover.armGuard(cardKey: s.cardKey, requestID: TriagePopoverController.answerGuardID(question: "q1"),
                           now: Date().addingTimeInterval(-5))
        s.popover.reload()
        XCTAssertEqual(s.popover.guards[s.cardKey]?.isSettling(at: Date()), false)
        XCTAssertEqual(s.answerView?.optionButtons.first?.isEnabled, true)

        let next = Self.asking(question: AgentQuestion(id: "q2", answer: ["option", "skip"], options: 3))
        s.fake.setAgent(s.pane, next)
        try await ChangesFixture.wait("the next question") { s.app.store.state.pane(s.pane)?.agent?.question?.id == "q2" }
        s.popover.reload(force: true)
        XCTAssertEqual(s.popover.guards[s.cardKey]?.requestID, TriagePopoverController.answerGuardID(question: "q2"))
        XCTAssertEqual(s.popover.guards[s.cardKey]?.isSettling(at: Date()), true, "a new id settles anew")
        let view = try XCTUnwrap(s.answerView)
        XCTAssertTrue(view.optionButtons.allSatisfy { !$0.isEnabled })
        XCTAssertNil(view.writeInField, "this question lists no Write-in")
        XCTAssertNotNil(view.skipButton)
        XCTAssertTrue(s.fake.answers.isEmpty)
    }

    func testAPressSendsItsOptionAndARefusalShowsItsWords() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        s.fake.answerError = BackendError(code: "not_showing", message: "the picker is not on the pane's screen")
        s.popover.armGuard(cardKey: s.cardKey, requestID: TriagePopoverController.answerGuardID(question: "q1"),
                           now: Date().addingTimeInterval(-1))
        s.popover.reload()

        let view = try XCTUnwrap(s.answerView)
        view.optionButtons[2].performClick(nil)
        try await ChangesFixture.wait("the refusal") { s.app.agentAnswers.failure(for: s.paneKey) == .notShowing }
        XCTAssertEqual(s.fake.answers.count, 1)
        XCTAssertEqual(s.fake.answers.first?.question, "q1")
        XCTAssertEqual(s.fake.answers.first?.answer, .option(3), "the third button is the picker's third line")

        s.popover.reload(force: true)
        let refused = try XCTUnwrap(s.answerView)
        XCTAssertEqual(refused.failureLabel?.stringValue, AgentAnswerFailure.notShowing.message)
        XCTAssertFalse(refused.failureLabel?.isHiddenOrHasHiddenAncestor ?? true)
        XCTAssertEqual(refused.openPaneButton?.title, "Open Pane")
        XCTAssertEqual(refused.optionButtons.count, 3)
        // The card retries nothing itself.
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(s.fake.answers.count, 1, "never sent again for the user")

        // The daemon marked nothing and takes an answer once the picker is back: every way stays to
        // press, and the user's next press is one more `agent.answer`.
        XCTAssertTrue(refused.optionButtons.allSatisfy(\.isEnabled), "the question can still be answered")
        XCTAssertEqual(refused.writeInField?.isEnabled, true)
        XCTAssertEqual(refused.skipButton?.isEnabled, true)
        s.fake.answerError = nil
        refused.optionButtons[2].performClick(nil)
        try await ChangesFixture.wait("the second answer") {
            s.fake.answers.count == 2 && !s.app.agentAnswers.isSending(for: s.paneKey)
        }
        XCTAssertNil(s.app.agentAnswers.failure(for: s.paneKey))
        XCTAssertEqual(s.fake.answers.last?.answer, .option(3))
        // Answered now: nothing more goes.
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .option(3),
                                                       now: Date().addingTimeInterval(5)))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(s.fake.answers.count, 2)
    }

    /// A Write-in the daemon refuses (`unsupported`: the application has bracketed paste off) turns off
    /// the Write-in alone: the options and Skip still answer, on every surface.
    func testARefusedWriteInLeavesTheOptionsAndSkipToPress() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        s.fake.answerError = BackendError(code: "unsupported", message: "the application has bracketed paste off")
        s.popover.armGuard(cardKey: s.cardKey, requestID: TriagePopoverController.answerGuardID(question: "q1"),
                           now: Date().addingTimeInterval(-1))
        s.popover.reload()

        let view = try XCTUnwrap(s.answerView)
        view.writeInText = "squash it first"
        view.sendButton?.performClick(nil)
        try await ChangesFixture.wait("the refusal") { s.app.agentAnswers.failure(for: s.paneKey) == .unsupported }
        XCTAssertEqual(s.fake.answers.count, 1)

        s.popover.reload(force: true)
        let refused = try XCTUnwrap(s.answerView)
        XCTAssertEqual(refused.failureLabel?.stringValue, "The Write-in can't be sent from here. Type it in the terminal.")
        XCTAssertEqual(refused.openPaneButton?.title, "Open Pane")
        XCTAssertEqual(refused.writeInField?.isEnabled, false, "the daemon would refuse it again")
        XCTAssertEqual(refused.sendButton?.isEnabled, false)
        XCTAssertEqual(refused.writeInText, "squash it first", "the draft stays, to read")
        XCTAssertTrue(refused.optionButtons.allSatisfy(\.isEnabled), "an option still goes")
        XCTAssertEqual(refused.skipButton?.isEnabled, true, "and so does Skip")
        // The Pane's bar draws from the same policy.
        try await ChangesFixture.wait("the Pane's bar") { s.app.paneHosts[s.paneKey]?.answerBar?.policy.refusedWays == [.text] }
        let bar = try XCTUnwrap(s.app.paneHosts[s.paneKey]?.answerBar)
        XCTAssertEqual(bar.answerView.writeInField?.isEnabled, false)
        XCTAssertEqual(bar.answerView.failureLabel?.stringValue, "The Write-in can't be sent from here. Type it in the terminal.")

        // A second Write-in is not sent; an option is.
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .text("again"),
                                                       now: Date().addingTimeInterval(5)))
        s.fake.answerError = nil
        refused.optionButtons[0].performClick(nil)
        try await ChangesFixture.wait("the option's answer") {
            s.fake.answers.count == 2 && !s.app.agentAnswers.isSending(for: s.paneKey)
        }
        XCTAssertEqual(s.fake.answers.last?.answer, .option(1))
        XCTAssertNil(s.app.agentAnswers.failure(for: s.paneKey))
    }

    /// The daemon's `agent` event (the `question` taken back) can come before its reply to
    /// `agent.answer`: the card says the answer is on its way, never "Answer in the terminal".
    func testAnAnswerWhoseEventComesBeforeItsReplyReadsAsSending() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        s.fake.answerReplyDelay = 0.4
        s.popover.armGuard(cardKey: s.cardKey, requestID: TriagePopoverController.answerGuardID(question: "q1"),
                           now: Date().addingTimeInterval(-1))
        s.popover.reload()
        try XCTUnwrap(s.answerView).optionButtons[1].performClick(nil)

        try await ChangesFixture.wait("the daemon's event") { s.app.store.state.pane(s.pane)?.agent?.question == nil }
        XCTAssertTrue(s.app.agentAnswers.isSending(for: s.paneKey), "the reply is still on its way")
        s.popover.reload(force: true)
        let sending = try XCTUnwrap(s.answerView)
        XCTAssertEqual(sending.policy?.viewOnly, .sending)
        XCTAssertEqual(sending.viewOnlyLabel?.stringValue, "Sending your answer…")
        XCTAssertNil(sending.failureLabel)
        XCTAssertTrue(sending.optionButtons.isEmpty, "nothing to press")
        XCTAssertEqual(sending.optionLabels.map(\.stringValue), Self.labels)
        try await ChangesFixture.wait("the Pane's bar to say so too") {
            s.app.paneHosts[s.paneKey]?.answerBar?.policy.viewOnly == .sending
        }
        XCTAssertTrue(s.app.agentAnswers.isSending(for: s.paneKey), "all of that before the reply")

        try await ChangesFixture.wait("the reply") { !s.app.agentAnswers.isSending(for: s.paneKey) }
        s.popover.reload(force: true)
        XCTAssertEqual(try XCTUnwrap(s.answerView).viewOnlyLabel?.stringValue, "Answered. Waiting for Antigravity.")
        XCTAssertEqual(s.fake.answers.count, 1)
    }

    /// "Show More" is there exactly when the question takes more lines than the card shows at the width
    /// the card really gives its text.
    func testShowMoreIsMeasuredAtTheCardsTextWidth() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        s.popover.reload()
        s.popover.view.layoutSubtreeIfNeeded()
        let shown = try XCTUnwrap(s.popover.pickerHeadlines[s.cardKey])
        let textWidth = shown.alignmentRect(forFrame: shown.frame).width
        XCTAssertEqual(s.popover.cardTextWidth, textWidth, accuracy: 0.5, "the measure is the label's own width")
        XCTAssertGreaterThan(s.popover.cardTextWidth, 300, "wider than the old fixed guess")

        // Questions of growing length, around the fourth line's end.
        var withButton = 0, without = 0
        for words in stride(from: 12, through: 60, by: 2) {
            let prompt = (1...words).map { "word\($0)" }.joined(separator: " ")
            let info = Self.asking(question: Self.offered, prompt: prompt)
            s.fake.setAgent(s.pane, info)
            try await ChangesFixture.wait("the question of \(words) words") { s.app.store.state.pane(s.pane)?.agent?.message == prompt }
            s.popover.reload(force: true)
            s.popover.view.layoutSubtreeIfNeeded()
            let headline = try XCTUnwrap(s.popover.pickerHeadlines[s.cardKey])
            let lines = TriagePopoverController.lineCount(of: prompt, font: headline.font,
                                                          width: headline.alignmentRect(forFrame: headline.frame).width)
            let isCut = lines > TriagePopoverController.pickerQuestionLines
            let hasButton = s.otherButtons.contains { $0.title == "Show More" }
            XCTAssertEqual(hasButton, isCut, "\(words) words take \(lines) lines")
            if hasButton { withButton += 1 } else { without += 1 }
        }
        XCTAssertGreaterThan(withButton, 0, "the longer ones are cut")
        XCTAssertGreaterThan(without, 0, "the shorter ones are not")
    }

    func testWriteInSubmitsThroughThePopoverAndAReloadWaitsOnTyping() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        s.popover.armGuard(cardKey: s.cardKey, requestID: TriagePopoverController.answerGuardID(question: "q1"),
                           now: Date().addingTimeInterval(-1))
        s.popover.reload()

        let view = try XCTUnwrap(s.answerView)
        let field = try XCTUnwrap(view.writeInField)
        XCTAssertTrue(field.delegate === s.popover, "Return, Esc and the reload deferral are the popover's")
        XCTAssertTrue(s.window.makeFirstResponder(field))
        field.stringValue = "  squash it first  "
        XCTAssertTrue(s.popover.isEditingTextField)

        // A background reload must not eat the typing.
        s.popover.reload()
        XCTAssertTrue(s.popover.pendingReload)
        XCTAssertTrue(s.answerView === view)
        XCTAssertEqual(field.stringValue, "  squash it first  ")
        XCTAssertNotNil(field.window)

        // Return in the field sends the trimmed text, once.
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(s.popover.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await ChangesFixture.wait("the write-in reached the backend") { !s.fake.answers.isEmpty }
        try await ChangesFixture.wait("the answer is no longer on its way") { !s.app.agentAnswers.isSending(for: s.paneKey) }
        XCTAssertEqual(s.fake.answers.count, 1)
        XCTAssertEqual(s.fake.answers.first?.question, "q1")
        XCTAssertEqual(s.fake.answers.first?.answer, .text("squash it first"))
        XCTAssertFalse(s.popover.pendingReload)
    }

    // MARK: Nothing to press

    /// The terminal is not in view from the menu bar: a long question and long options wrap in the card,
    /// so what is asked, and what a press answers, can be read there.
    func testALongQuestionAndItsOptionsWrapInTheCard() async throws {
        let prompt = "The migration touches both caches and the index. Which of the two caches should the daemon keep while the index is rebuilt, and what should happen to the entries that were written after the last checkpoint?"
        let long = ["(Recommended) Keep both caches, rebuild them from the index once the migration has finished, and drop only the entries that fail their checksum",
                                            "Drop the disk cache now and let the daemon rebuild it lazily, one entry at a time, as the Panes ask for them",
                                            "Ask again"]
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered, prompt: prompt, labels: long))
        defer { s.close() }
        s.popover.armGuard(cardKey: s.cardKey, requestID: TriagePopoverController.answerGuardID(question: "q1"),
                           now: Date().addingTimeInterval(-1))
        s.popover.reload()
        s.popover.view.layoutSubtreeIfNeeded()

        let view = try XCTUnwrap(s.answerView)
        XCTAssertEqual(view.optionButtons.map(\.title), long)
        XCTAssertLessThanOrEqual(view.frame.width, 372)
        XCTAssertGreaterThanOrEqual(view.optionButtons[0].shownLineCount, 2, "a long option takes more than one line")
        XCTAssertGreaterThanOrEqual(view.optionButtons[1].shownLineCount, 2)
        XCTAssertEqual(view.optionButtons[2].shownLineCount, 1)
        for button in view.optionButtons {
            XCTAssertLessThanOrEqual(button.frame.width, view.bounds.width + 0.5, "inside the card")
            XCTAssertGreaterThanOrEqual(button.frame.height, button.size(forWidth: view.bounds.width).height - 0.5, "room for every line")
        }
        let headline = try XCTUnwrap(s.popover.pickerHeadlines[s.cardKey])
        XCTAssertEqual(headline.stringValue, prompt)
        XCTAssertEqual(headline.maximumNumberOfLines, TriagePopoverController.pickerQuestionLines)
        let oneLine = ceil(NSLayoutManager().defaultLineHeight(for: try XCTUnwrap(headline.font)))
        XCTAssertGreaterThan(headline.frame.height, oneLine * 1.8, "the question takes more than one line")
        // A label's frame reaches 2 pt past its alignment rect at each side.
        XCTAssertLessThanOrEqual(headline.frame.width, view.frame.width + 4.5)
        XCTAssertFalse(s.otherButtons.contains { $0.title == "Show More" }, "all of it shows: nothing more to show")
        XCTAssertFalse(s.otherButtons.contains { $0.title.contains("Command") }, "a question is no command")

        view.optionButtons[0].performClick(nil)
        try await ChangesFixture.wait("the answer") { s.fake.answers.count == 1 }
    }

    /// A question of more lines than the card shows is cut at the fourth, with "Show More" for the rest.
    func testAQuestionLongerThanTheCardShowsGetsShowMore() async throws {
        let prompt = (1...12).map { "Sentence \($0) of a question that goes on for a good while longer." }.joined(separator: " ")
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered, prompt: prompt))
        defer { s.close() }
        s.popover.reload()
        s.popover.view.layoutSubtreeIfNeeded()
        let collapsed = try XCTUnwrap(s.popover.pickerHeadlines[s.cardKey])
        XCTAssertEqual(collapsed.maximumNumberOfLines, TriagePopoverController.pickerQuestionLines)
        XCTAssertEqual(collapsed.toolTip, prompt)
        let collapsedHeight = collapsed.frame.height
        let more = try XCTUnwrap(s.otherButtons.first { $0.title == "Show More" }, "\(s.otherButtons.map(\.title))")
        more.performClick(nil)
        s.popover.view.layoutSubtreeIfNeeded()
        let expanded = try XCTUnwrap(s.popover.pickerHeadlines[s.cardKey])
        XCTAssertEqual(expanded.maximumNumberOfLines, 0, "every line")
        XCTAssertGreaterThan(expanded.frame.height, collapsedHeight)
        XCTAssertTrue(s.otherButtons.contains { $0.title == "Show Less" })
        XCTAssertTrue(s.fake.answers.isEmpty, "showing more answers nothing")
    }

    func testWithoutAQuestionTheCardIsReadOnlyWithOpenPane() async throws {
        let s = try await scene(features: Self.answering, info: Self.asking(question: nil))
        defer { s.close() }
        s.popover.reload()

        let view = try XCTUnwrap(s.answerView)
        XCTAssertTrue(view.optionButtons.isEmpty)
        XCTAssertEqual(view.optionLabels.map(\.stringValue), Self.labels, "the options are there to read, in order")
        XCTAssertNil(view.writeInField)
        XCTAssertNil(view.skipButton)
        XCTAssertEqual(view.viewOnlyLabel?.stringValue, "Answer in the terminal")
        XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
        XCTAssertTrue(s.editableFields.isEmpty, "no reply field")
        let others = s.otherButtons.map(\.title)
        XCTAssertFalse(others.contains("Reply"), "\(others)")
        XCTAssertFalse(others.contains("Resolve"), "\(others)")
        XCTAssertNil(s.popover.guards[s.cardKey]?.requestID, "a view-only question has nothing to settle")

        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: s.entry, target: Self.q1, .option(1),
                                                       now: Date().addingTimeInterval(5)))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(s.fake.answers.isEmpty)
    }

    func testAnAntigravityWithoutQuestionsKeepsTodaysReplyField() async throws {
        // An older daemon: no `agent.answer`, and its Antigravity agent waits with a message alone.
        let info = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: "How should I update the branch?",
                             attention: true, needsUser: true)
        let s = try await scene(features: "pane.keys,agent.decide", info: info)
        defer { s.close() }
        s.popover.reload()

        XCTAssertNil(s.answerView, "no picker question, no answer view")
        XCTAssertTrue(s.popover.answerViews.isEmpty)
        XCTAssertEqual(s.editableFields.count, 1)
        XCTAssertEqual(s.editableFields.first?.placeholderString, "Quick reply to Antigravity…")
        let buttons = s.otherButtons.map(\.title)
        XCTAssertTrue(buttons.contains("Reply"), "\(buttons)")
        XCTAssertFalse(buttons.contains("Resolve"), "\(buttons)")
        XCTAssertNil(s.popover.guards[s.cardKey]?.requestID)
        XCTAssertTrue(s.fake.answers.isEmpty)
    }

    // MARK: The header names the agent's kind

    func testTheNeedsYouHeaderNamesTheKind() async throws {
        let ws = Workspace(id: 1, name: "clotho", tabs: [], activeTab: nil)
        func entry(_ kind: String, paneTitle: String? = "zsh", tabTitle: String? = "zsh", workspace: Workspace? = ws) -> AgentEntry {
            AgentEntry(machine: "local", machineName: "Mac", pane: 1, workspace: workspace, tab: nil, paneTitle: paneTitle,
                       tabTitle: tabTitle,
                       info: AgentInfo(kind: kind, state: .waiting, source: "hook", attention: true, needsUser: true),
                       canReply: true, canMute: true)
        }
        let agy = entry("antigravity")
        XCTAssertEqual(TriagePopoverController.needsYouHeaderTitle(agy, place: agy.place, machine: "Mac", age: "2m"),
                       "clotho › zsh · Antigravity · Mac · 2m", "the Tab's title stays; the kind follows it")
        XCTAssertEqual(TriagePopoverController.needsYouHeaderTitle(agy, place: agy.place, machine: "Mac", age: ""),
                       "clotho › zsh · Antigravity · Mac")
        for kind in ["claude", "codex", "antigravity", "opencode"] {
            let e = entry(kind)
            let title = TriagePopoverController.needsYouHeaderTitle(e, place: e.place, machine: "Mac", age: "")
            XCTAssertEqual(title, "clotho › zsh · \(e.info.shortKindName) · Mac", "every kind is named")
        }
        // A Pane with nowhere to name: the place is already the kind, said once.
        let bare = entry("antigravity", paneTitle: nil, tabTitle: nil, workspace: nil)
        XCTAssertEqual(TriagePopoverController.needsYouHeaderTitle(bare, place: bare.info.kindName, machine: "Mac", age: ""),
                       "\(bare.info.kindName) · Mac")

        // On the card itself, with the kind's symbol.
        let s = try await scene(features: Self.answering, info: Self.asking(question: Self.offered))
        defer { s.close() }
        s.popover.reload()
        let header = try XCTUnwrap(s.otherButtons.first { !$0.isBordered && $0.title.contains(" · ") }, "the card's header")
        XCTAssertTrue(header.title.contains(" · Antigravity · "), header.title)
        XCTAssertNotNil(header.image, "the kind's symbol")
    }
}
