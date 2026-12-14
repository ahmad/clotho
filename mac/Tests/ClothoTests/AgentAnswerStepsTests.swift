import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// An Antigravity call of several questions, and a multi-select question, answered from the app a step
/// at a time (`agent.answer.steps`, clothod 0.1.41): the shared answer view draws the step the picker
/// shows ("Question 1 of 2", boxes and Submit on a multi-select step, a step to finish in the terminal as
/// text), every answer carries the step's `index`, each new step settles anew, and nothing can be pressed
/// between two steps. A `busy` refusal is sent once more, for the same step only. On a daemon without the
/// feature nothing of this shows (`AgentAnswerViewTests` and the other answer tests are that proof).
@MainActor
final class AgentAnswerStepsTests: XCTestCase {
    private var window: NSWindow!
    private var answers: [(target: AgentAnswerTarget, answer: AgentAnswer)] = []
    private var opened = 0
    private var stores: [ModelStore] = []
    private var busyRetryDelay: TimeInterval = 0
    private var settleDelay: TimeInterval = 0

    override func setUp() async throws {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        answers = []
        opened = 0
        busyRetryDelay = AgentAnswerCenter.busyRetryDelay
        AgentAnswerCenter.busyRetryDelay = 0.02
        settleDelay = AskBar.settleDelay
    }

    override func tearDown() async throws {
        AgentAnswerCenter.busyRetryDelay = busyRetryDelay
        AskBar.settleDelay = settleDelay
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

    // MARK: Fixtures

    private nonisolated static let themeLabels = ["(Recommended) Dark mode", "Light mode", "Follow system"]
    private nonisolated static let languageLabels = ["Rust", "Swift", "Go", "Python"]
    private nonisolated static let theme = AskQuestion(question: "What editor theme do you prefer?",
                                                       options: themeLabels.map { AskQuestionOption(label: $0) })
    private nonisolated static let languages = AskQuestion(question: "Which languages do you use most?", multiSelect: true,
                                                           options: languageLabels.map { AskQuestionOption(label: $0) })
    private nonisolated static let tools = AskQuestion(question: "Which tools should the project use?", multiSelect: true,
                                                       options: ["Ruff", "Black", "Mypy"].map { AskQuestionOption(label: $0) })
    private nonisolated static let licence = AskQuestion(question: "Which licence?", options: ["MIT", "Apache-2.0"].map { AskQuestionOption(label: $0) })

    private static func single(_ index: Int, options: Int = 3, answer: [String] = ["option", "text", "skip"]) -> AgentQuestion.Step {
        AgentQuestion.Step(index: index, multi: false, options: options, answer: answer)
    }

    private static func multi(_ index: Int, options: Int = 4, answer: [String] = ["options", "skip"]) -> AgentQuestion.Step {
        AgentQuestion.Step(index: index, multi: true, options: options, answer: answer)
    }

    private static func target(_ index: Int?, id: String = "call") -> AgentAnswerTarget {
        AgentAnswerTarget(questionID: id, index: index)
    }

    /// An Antigravity that waits on a call of `questions` (the user's: a single-select theme, then a
    /// multi-select of languages), its picker showing `step`.
    private static func agent(_ questions: [AskQuestion] = [theme, languages], id: String = "call", count: Int? = nil,
                              step: AgentQuestion.Step?) -> AgentInfo {
        AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: questions[0].question, attention: true, needsUser: true,
                  questions: questions,
                  question: AgentQuestion(id: id, answer: [], options: questions[0].options.count, count: count ?? questions.count, step: step))
    }

    /// The policy with steps, from a tracker that has seen `info` (and whatever `tracker` saw before).
    private func policy(_ info: AgentInfo, tracker: AgentAnswerTracker = AgentAnswerTracker()) throws -> AgentAnswerPolicy {
        var tracker = tracker
        tracker.sync(with: info)
        return try XCTUnwrap(tracker.policy(for: info, canAnswer: true, steps: true))
    }

    private func view(_ policy: AgentAnswerPolicy, enabled: Bool = true, sending: Bool = false, failure: AgentAnswerFailure? = nil,
                      style: AgentAnswerView.Style = .card) -> AgentAnswerView {
        let view = AgentAnswerView(frame: NSRect(x: 0, y: 0, width: 320, height: 420))
        view.onAnswer = { [unowned self] target, answer in self.answers.append((target, answer)) }
        view.onOpenPane = { [unowned self] in self.opened += 1 }
        view.configure(policy: policy, enabled: enabled, sending: sending, failure: failure, style: style, agentName: "Antigravity")
        window.contentView!.addSubview(view)
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// Every control that sends an answer and takes a press now.
    private func pressable(_ view: AgentAnswerView) -> [NSControl] {
        let others: [NSControl?] = [view.writeInField, view.sendButton, view.skipButton, view.submitButton]
        return (view.optionButtons + others.compactMap { $0 }).filter(\.isEnabled)
    }

    // MARK: The view

    func testTheHeaderSaysWhichQuestionAndAnAnswerCarriesItsStep() throws {
        let first = try policy(Self.agent(step: Self.single(1)))
        XCTAssertEqual(first.positionText, "Question 1 of 2")
        XCTAssertEqual(first.target, Self.target(1))
        let view = view(first)
        XCTAssertEqual(view.accessibilityLabel(), "Antigravity asks, Question 1 of 2: What editor theme do you prefer?")
        XCTAssertEqual(view.optionButtons.map(\.title), Self.themeLabels, "the step's own question, not the call's first")
        XCTAssertTrue(view.optionButtons.allSatisfy { !$0.isCheckable && $0.isEnabled }, "single-select: today's buttons")
        XCTAssertNotNil(view.writeInField)
        XCTAssertNotNil(view.skipButton)
        XCTAssertNil(view.submitButton)
        XCTAssertNil(view.submitsAllLabel, "not the last question")
        XCTAssertNil(view.openPaneButton)
        view.optionButtons[1].performClick(nil)
        XCTAssertEqual(answers.last?.target, Self.target(1), "always with the step's index")
        XCTAssertEqual(answers.last?.answer, .option(2))
        view.skipButton?.performClick(nil)
        XCTAssertEqual(answers.last?.target, Self.target(1))
        XCTAssertEqual(answers.last?.answer, .skip)

        // A call of one question has no position.
        let only = self.view(try policy(Self.agent([Self.theme], step: Self.single(1))))
        XCTAssertNil(only.policy?.positionText)
        XCTAssertEqual(only.accessibilityLabel(), "Antigravity asks: What editor theme do you prefer?")
        XCTAssertNil(only.submitsAllLabel)
    }

    func testAMultiSelectStepHasBoxesAndASubmitThatSendsTheTicksInOrder() throws {
        let view = view(try policy(Self.agent(step: Self.multi(2))))
        XCTAssertEqual(view.policy?.positionText, "Question 2 of 2")
        XCTAssertEqual(view.optionButtons.map(\.title), Self.languageLabels)
        XCTAssertTrue(view.optionButtons.allSatisfy { $0.isCheckable && !$0.isChecked && $0.isEnabled })
        XCTAssertTrue(view.optionButtons.allSatisfy { $0.accessibilityRole() == .checkBox }, "a checkbox to VoiceOver")
        XCTAssertTrue(view.optionButtons.allSatisfy { ($0.accessibilityValue() as? NSNumber)?.boolValue == false })
        XCTAssertNil(view.writeInField, "no Write-in on a multi-select step")
        XCTAssertNil(view.sendButton)
        XCTAssertEqual(view.writeInTerminalLabel?.stringValue, "To write your own answer, type it in the terminal.")
        let submit = try XCTUnwrap(view.submitButton)
        XCTAssertEqual(submit.title, "Submit All Answers", "the last of two questions")
        XCTAssertFalse(submit.isEnabled, "nothing ticked yet")
        submit.performClick(nil)
        XCTAssertTrue(answers.isEmpty)

        // A tick is the view's own: nothing goes until Submit.
        view.optionButtons[2].performClick(nil)
        view.optionButtons[0].performClick(nil)
        XCTAssertEqual(view.ticked, [1, 3])
        XCTAssertEqual(view.optionButtons.map(\.isChecked), [true, false, true, false])
        XCTAssertEqual((view.optionButtons[2].accessibilityValue() as? NSNumber)?.boolValue, true)
        XCTAssertTrue(answers.isEmpty, "ticking sends nothing")
        XCTAssertTrue(submit.isEnabled)
        // Unticked and ticked again.
        view.optionButtons[3].performClick(nil)
        view.optionButtons[3].performClick(nil)
        XCTAssertEqual(view.ticked, [1, 3])
        submit.performClick(nil)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.last?.target, Self.target(2))
        XCTAssertEqual(answers.last?.answer, .options([1, 3]), "the places ticked, in the picker's order")

        // Everything unticked: Submit is off again.
        let again = self.view(try policy(Self.agent(step: Self.multi(2))))
        again.optionButtons[1].performClick(nil)
        again.optionButtons[1].performClick(nil)
        XCTAssertEqual(again.submitButton?.isEnabled, false)
    }

    /// The box is part of an option's size: the height the view asks for holds every line.
    func testACheckableOptionsBoxCountsInItsSize() throws {
        let title = NSAttributedString(string: "Swift", attributes: [.font: NSFont.systemFont(ofSize: 11.5)])
        let plain = AnswerOptionButton(title: title, tint: .labelColor, lineHeight: 14, scale: 1)
        let box = AnswerOptionButton(title: title, tint: .labelColor, lineHeight: 14, scale: 1, checkable: true)
        XCTAssertGreaterThan(box.size(forWidth: 300).width, plain.size(forWidth: 300).width + 10)
        let long = NSAttributedString(string: String(repeating: "a long option label ", count: 4), attributes: [.font: NSFont.systemFont(ofSize: 11.5)])
        let wide = AnswerOptionButton(title: long, tint: .labelColor, lineHeight: 14, scale: 1)
        let wrapped = AnswerOptionButton(title: long, tint: .labelColor, lineHeight: 14, scale: 1, checkable: true)
        XCTAssertLessThanOrEqual(wrapped.size(forWidth: 200).width, 200.5, "the box takes from the title's room, not past the view")
        XCTAssertGreaterThanOrEqual(wrapped.size(forWidth: 200).height, wide.size(forWidth: 200).height)

        let view = view(try policy(Self.agent(step: Self.multi(2))))
        view.frame.size = NSSize(width: 320, height: view.preferredHeight(forWidth: 320))
        view.layoutSubtreeIfNeeded()
        for button in view.optionButtons {
            XCTAssertGreaterThanOrEqual(button.frame.height, button.size(forWidth: 320).height - 0.5)
            XCTAssertLessThanOrEqual(button.frame.maxX, 320.5)
        }
        XCTAssertNotNil(view.submitButton?.window)
    }

    func testSubmitAllAnswersAndItsNoteOnlyOnTheLastOfSeveral() throws {
        let three = [Self.theme, Self.languages, Self.tools]
        let middle = view(try policy(Self.agent(three, step: Self.multi(2))))
        XCTAssertEqual(middle.policy?.positionText, "Question 2 of 3")
        XCTAssertEqual(middle.submitButton?.title, "Submit")
        XCTAssertNil(middle.submitsAllLabel)

        let last = view(try policy(Self.agent(three, step: Self.multi(3, options: 3))))
        XCTAssertEqual(last.policy?.positionText, "Question 3 of 3")
        XCTAssertEqual(last.submitButton?.title, "Submit All Answers")
        XCTAssertEqual(last.submitsAllLabel?.stringValue, "Last question: your answer submits all answers.")

        // A single-select last step: the note, and its buttons as usual.
        let lastSingle = view(try policy(Self.agent([Self.languages, Self.licence], step: Self.single(2, options: 2))))
        XCTAssertEqual(lastSingle.submitsAllLabel?.stringValue, "Last question: your answer submits all answers.")
        XCTAssertNil(lastSingle.submitButton)
        XCTAssertEqual(lastSingle.optionButtons.count, 2)

        // A call of one multi-select question: Submit, and nothing about all answers.
        let one = view(try policy(Self.agent([Self.languages], step: Self.multi(1))))
        XCTAssertEqual(one.submitButton?.title, "Submit")
        XCTAssertNil(one.submitsAllLabel)
        XCTAssertNil(one.policy?.positionText)
    }

    func testASkipOnlyStepShowsItsOptionsToReadSkipAndOpenPane() throws {
        let shown = try policy(Self.agent(step: Self.multi(2, answer: ["skip"])))
        XCTAssertTrue(shown.canAnswer)
        XCTAssertTrue(shown.optionsReadOnly)
        let view = view(shown)
        XCTAssertTrue(view.optionButtons.isEmpty, "no box can be ticked from here")
        XCTAssertEqual(view.optionLabels.map(\.stringValue), Self.languageLabels)
        XCTAssertNil(view.submitButton)
        XCTAssertNil(view.writeInField)
        XCTAssertEqual(view.skipOnlyLabel?.stringValue, shown.skipOnlyText)
        XCTAssertNotNil(shown.skipOnlyText)
        XCTAssertEqual(view.skipButton?.isEnabled, true)
        XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
        view.openPaneButton?.performClick(nil)
        XCTAssertEqual(opened, 1)
        view.skipButton?.performClick(nil)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.last?.target, Self.target(2))
        XCTAssertEqual(answers.last?.answer, .skip)
    }

    func testMoreOptionsThanListedAreInTheTerminal() throws {
        let view = view(try policy(Self.agent(step: Self.multi(2, options: 7))))
        XCTAssertEqual(view.optionButtons.count, 4)
        XCTAssertEqual(view.moreOptionsLabel?.stringValue, "3 more options in the terminal")
    }

    /// Each reason a step can't be answered from here says so in its own words, with its options to read;
    /// the Pane is offered where it is answered in the terminal, not between two steps of an answer from here.
    func testEachViewOnlyReasonSaysItsWords() throws {
        func check(_ shown: AgentAnswerPolicy, _ reason: AgentAnswerPolicy.ViewOnlyReason, _ words: String, offersPane: Bool,
                   line: UInt = #line) {
            XCTAssertEqual(shown.viewOnly, reason, line: line)
            let view = view(shown)
            XCTAssertEqual(view.viewOnlyLabel?.stringValue, words, line: line)
            XCTAssertTrue(pressable(view).isEmpty, "nothing to press, \(reason)", line: line)
            XCTAssertTrue(view.optionButtons.isEmpty, line: line)
            XCTAssertEqual(view.openPaneButton != nil, offersPane, "\(reason)", line: line)
            view.removeFromSuperview()
        }

        // No page provable (a pane too short, the Write-in open in the terminal).
        check(try policy(Self.agent(step: nil)), .pageNotShowing,
              "This question is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller.",
              offersPane: true)
        var seen = AgentAnswerTracker()
        seen.sync(with: Self.agent(step: Self.multi(2)))
        check(try policy(Self.agent(step: nil), tracker: seen), .pageNotShowing,
              "Question 2 of 2 is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller.",
              offersPane: true)

        // Past the four questions `questions` lists.
        let four = [Self.theme, Self.languages, Self.tools, Self.licence]
        let fifth = try policy(Self.agent(four, count: 6, step: Self.single(5)))
        XCTAssertEqual(fifth.positionText, "Question 5 of 6")
        check(fifth, .notListed, "Question 5 of 6 is in the terminal. Only the first 4 questions can be answered from here.", offersPane: true)

        // A step that lists no way.
        check(try policy(Self.agent(step: Self.single(1, answer: []))), .notAnswerable,
              "This question can't be answered from here. Answer it in the terminal.", offersPane: true)

        // Answered from here, waiting for the next page.
        var tracker = AgentAnswerTracker()
        tracker.sync(with: Self.agent(step: Self.single(1)))
        XCTAssertTrue(tracker.begin(Self.target(1), .option(1)))
        tracker.finish(Self.target(1), error: nil, questions: [Self.theme, Self.languages])
        check(try policy(Self.agent(step: nil), tracker: tracker), .awaitingNextStep,
              "Answer sent. The next question shows here once it's up in the terminal.", offersPane: false)

        // The picker moved on to question 2, and the user went back to question 1 with ← in the terminal.
        tracker.sync(with: Self.agent(step: Self.multi(2)))
        check(try policy(Self.agent(step: Self.single(1)), tracker: tracker), .answeredFromHere,
              "You already answered question 1 from here. To change it, use the terminal.", offersPane: true)

        // Every answer sent.
        tracker.sync(with: Self.agent(step: Self.multi(2)))
        XCTAssertTrue(tracker.begin(Self.target(2), .options([1])))
        tracker.finish(Self.target(2), error: nil, questions: [Self.theme, Self.languages])
        check(try policy(Self.agent(step: nil), tracker: tracker), .answered, "All answers sent. Waiting for Antigravity.", offersPane: false)

        // `stale` for a step: the page changed in the terminal. No failure to show.
        var moved = AgentAnswerTracker()
        moved.sync(with: Self.agent(step: Self.single(1)))
        XCTAssertTrue(moved.begin(Self.target(1), .option(2)))
        moved.finish(Self.target(1), error: BackendError(code: "stale", message: "question 1 is not the one showing"),
                     questions: [Self.theme, Self.languages])
        XCTAssertNil(moved.failure)
        check(try policy(Self.agent(step: Self.single(1)), tracker: moved), .movedOn,
              "The question changed in the terminal. Waiting for what it shows now…", offersPane: false)
    }

    /// Ticks and a Write-in draft belong to one step: kept across the redraws of the settle and of an
    /// answer on its way, dropped when the step (or the call) changes.
    func testTicksAndTheDraftStayForTheSameStepOnly() throws {
        let second = try policy(Self.agent([Self.theme, Self.languages, Self.tools], step: Self.multi(2)))
        let view = view(second)
        view.optionButtons[0].performClick(nil)
        view.optionButtons[3].performClick(nil)
        XCTAssertEqual(view.ticked, [1, 4])
        for (enabled, sending, failure) in [(false, false, nil), (true, true, nil), (true, false, AgentAnswerFailure.busy)] {
            view.configure(policy: second, enabled: enabled, sending: sending, failure: failure, style: .card, agentName: "Antigravity")
            XCTAssertEqual(view.ticked, [1, 4], "enabled \(enabled), sending \(sending)")
            XCTAssertEqual(view.optionButtons.map(\.isChecked), [true, false, false, true])
            XCTAssertEqual(view.submitButton?.isEnabled, enabled && !sending)
        }
        // The next step: none ticked.
        view.configure(policy: try policy(Self.agent([Self.theme, Self.languages, Self.tools], step: Self.multi(3, options: 3))),
                       enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertEqual(view.ticked, [])
        XCTAssertTrue(view.optionButtons.allSatisfy { !$0.isChecked })
        // Another call at the same step: none either.
        view.optionButtons[1].performClick(nil)
        view.configure(policy: try policy(Self.agent([Self.theme, Self.languages, Self.tools], id: "next", step: Self.multi(3, options: 3))),
                       enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertEqual(view.ticked, [])

        // A Write-in draft the same way.
        let two = [Self.theme, Self.licence]
        let draftView = self.view(try policy(Self.agent(two, step: Self.single(1))))
        draftView.writeInText = "solarized"
        draftView.configure(policy: try policy(Self.agent(two, step: Self.single(1))), enabled: false, sending: false, failure: nil,
                            style: .card, agentName: "Antigravity")
        draftView.configure(policy: try policy(Self.agent(two, step: Self.single(1))), enabled: true, sending: true, failure: nil,
                            style: .card, agentName: "Antigravity")
        XCTAssertEqual(draftView.writeInText, "solarized", "kept across the settle and the send")
        draftView.configure(policy: try policy(Self.agent(two, step: Self.single(2, options: 2))), enabled: true, sending: false,
                            failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertEqual(draftView.writeInText, "", "the next question starts empty")
    }

    // MARK: Write-in

    /// What goes is what the daemon would make of it (`AgentAnswer.cleanedWriteIn`): control characters
    /// are spaces, the ends trimmed; a draft of nothing else sends nothing.
    func testAWriteInIsCleanedBeforeItGoes() throws {
        let view = view(try policy(Self.agent([Self.theme], step: Self.single(1))))
        view.writeInText = "\u{1}\u{7}\u{1B}"
        view.sendButton?.performClick(nil)
        XCTAssertTrue(answers.isEmpty, "control characters alone send nothing")
        XCTAssertFalse(view.sendWriteIn())
        view.writeInText = "a\tb\n"
        view.sendButton?.performClick(nil)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.last?.answer, .text("a b"))
        XCTAssertEqual(answers.last?.target, Self.target(1))
    }

    // MARK: The app's call

    private static let steps = ["agent.answer", "agent.answer.steps"]

    private func app(features: [String] = steps, info: AgentInfo) async throws -> (AppDelegate, FakeBackend, PaneID, PaneKey) {
        let backend = FakeBackend(extraFeatures: features)
        let app = AppDelegate()
        let session = MachineConnection(machine: .local, backend: backend)
        app.connections[AppDelegate.localKey] = session
        try await session.store.start()
        stores.append(session.store)
        let created = try await backend.createWorkspace(name: "One", spawn: SpawnOptions(command: ["/bin/sleep", "30"]))
        try await waitFor("the pane") { session.store.state.pane(created.pane) != nil }
        backend.setAgent(created.pane, info)
        try await waitFor("the agent") { session.store.state.pane(created.pane)?.agent?.question == info.question }
        return (app, backend, created.pane, PaneKey(machine: AppDelegate.localKey, pane: created.pane))
    }

    private func appPolicy(_ app: AppDelegate, _ pane: PaneID) throws -> AgentAnswerPolicy {
        let info = try XCTUnwrap(app.connections[AppDelegate.localKey]?.store.state.pane(pane)?.agent)
        return try XCTUnwrap(app.agentAnswers.policy(for: info, machine: AppDelegate.localKey, pane: pane,
                                                     canAnswer: app.canAnswerQuestions(on: AppDelegate.localKey),
                                                     steps: app.canAnswerSteps(on: AppDelegate.localKey)))
    }

    private func step(_ app: AppDelegate, _ pane: PaneID) -> AgentQuestion.Step? {
        app.connections[AppDelegate.localKey]?.store.state.pane(pane)?.agent?.question?.step
    }

    /// Step 1, then the daemon's event with step 2, then step 2: two sends, each with its `index`, and
    /// nothing to press between them.
    func testEachStepIsOneSendWithItsIndexAndNothingIsPressableBetween() async throws {
        let (app, backend, pane, key) = try await app(info: Self.agent(step: Self.single(1)))
        XCTAssertTrue(app.canAnswerSteps(on: AppDelegate.localKey))
        let first = try appPolicy(app, pane)
        XCTAssertEqual(first.target, Self.target(1))
        let view = view(first)
        view.onAnswer = { target, answer in app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: target, answer) }
        view.optionButtons[0].performClick(nil)
        XCTAssertTrue(app.agentAnswers.isSending(for: key))
        try await waitFor("step 1's answer") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.count, 1)
        XCTAssertEqual(backend.answers.first?.question, "call")
        XCTAssertEqual(backend.answers.first?.index, 1, "the request carries the step's index")
        XCTAssertEqual(backend.answers.first?.answer, .option(1))
        XCTAssertNil(app.agentAnswers.failure(for: key))

        // `{}`: the step is gone until the daemon reads the next page. Nothing is pressable, and the
        // same step can't be answered twice.
        try await waitFor("the step to leave") { step(app, pane) == nil }
        let between = try appPolicy(app, pane)
        XCTAssertEqual(between.viewOnly, .awaitingNextStep)
        view.configure(policy: between, enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        XCTAssertTrue(pressable(view).isEmpty, "after {} nothing is clickable until a step comes")
        XCTAssertNil(view.openPaneButton, "not a question for the terminal: the next one is coming")
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1), .option(2))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(backend.answers.count, 1, "step 1 was answered from here: not sent again")

        // The next page.
        backend.showStep(pane, Self.multi(2))
        try await waitFor("step 2") { step(app, pane)?.index == 2 }
        let second = try appPolicy(app, pane)
        XCTAssertEqual(second.target, Self.target(2))
        XCTAssertEqual(second.positionText, "Question 2 of 2")
        view.configure(policy: second, enabled: true, sending: false, failure: nil, style: .card, agentName: "Antigravity")
        view.optionButtons[3].performClick(nil)
        view.optionButtons[1].performClick(nil)
        view.submitButton?.performClick(nil)
        try await waitFor("step 2's answer") { backend.answers.count == 2 && !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.last?.index, 2)
        XCTAssertEqual(backend.answers.last?.answer, .options([2, 4]))
        try await waitFor("the step to leave again") { step(app, pane) == nil }
        let done = try appPolicy(app, pane)
        XCTAssertEqual(done.viewOnly, .answered)
        XCTAssertEqual(done.viewOnlyText, "All answers sent. Waiting for Antigravity.")
        XCTAssertEqual(AppDelegate.answerLogText(.options([2, 4])), "options (2)")
    }

    func testWithStepsAnAnswerWithoutAnIndexIsNotSent() async throws {
        let (app, backend, pane, key) = try await app(info: Self.agent(step: Self.single(1)))
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(nil), .option(1))
        XCTAssertFalse(app.agentAnswers.isSending(for: key))
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(backend.answers.isEmpty, "the protocol says: always send index")
    }

    // MARK: Busy

    func testBusyThenTakenIsTwoCallsAndNoNote() async throws {
        let (app, backend, pane, key) = try await app(info: Self.agent(step: Self.single(1)))
        backend.answerErrors = [BackendError(code: "busy", message: "the screen has not caught up yet")]
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1), .option(3))
        try await waitFor("the answer") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.count, 2, "sent once more after busy")
        XCTAssertEqual(backend.answers.map { $0.index }, [1, 1])
        XCTAssertEqual(backend.answers.map { $0.answer }, [.option(3), .option(3)], "the same answer")
        XCTAssertNil(app.agentAnswers.failure(for: key))
    }

    func testBusyTwiceGivesTheNoteAndTheControlsBack() async throws {
        let (app, backend, pane, key) = try await app(info: Self.agent(step: Self.single(1)))
        let busy = BackendError(code: "busy", message: "the screen has not caught up yet")
        backend.answerErrors = [busy, busy]
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1), .option(1))
        try await waitFor("the refusal") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.count, 2, "one retry, never more")
        XCTAssertEqual(app.agentAnswers.failure(for: key), .busy)
        let shown = try appPolicy(app, pane)
        XCTAssertTrue(shown.canAnswer)
        let view = view(shown, failure: app.agentAnswers.failure(for: key))
        XCTAssertEqual(view.failureLabel?.stringValue, "The terminal was still catching up. Try again.")
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled), "the buttons are back")
        XCTAssertNil(view.openPaneButton)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(backend.answers.count, 2, "nothing more on its own")

        // The user's next press is a new send.
        view.onAnswer = { target, answer in app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: target, answer) }
        view.optionButtons[0].performClick(nil)
        try await waitFor("the answer") { backend.answers.count == 3 && !app.agentAnswers.isSending(for: key) }
        XCTAssertNil(app.agentAnswers.failure(for: key))
    }

    /// `busy`, then `stale` on the retry: the key turned the page. No failure: the next event brings
    /// the step.
    func testBusyThenStaleIsNoFailureAndWaitsForThePage() async throws {
        let (app, backend, pane, key) = try await app(info: Self.agent(step: Self.single(1)))
        backend.answerErrors = [BackendError(code: "busy", message: "the screen has not caught up yet"),
                                BackendError(code: "stale", message: "question 1 is not the one showing")]
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1), .option(2))
        try await waitFor("the end") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.count, 2)
        XCTAssertNil(app.agentAnswers.failure(for: key))
        let shown = try appPolicy(app, pane)
        XCTAssertEqual(shown.viewOnly, .movedOn)
        let view = view(shown)
        XCTAssertTrue(pressable(view).isEmpty)
        XCTAssertNil(view.failureLabel)
    }

    /// The answer stays on its way through the wait, and no retry goes once the picker shows another step.
    func testNoRetryOnceTheStepChanged() async throws {
        AgentAnswerCenter.busyRetryDelay = 0.3
        let (app, backend, pane, key) = try await app(info: Self.agent(step: Self.single(1)))
        backend.answerErrors = [BackendError(code: "busy", message: "the screen has not caught up yet")]
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1), .option(2))
        try await waitFor("the first try") { backend.answers.count == 1 }
        XCTAssertTrue(app.agentAnswers.isSending(for: key), "still on its way through the wait")
        backend.showStep(pane, Self.multi(2))
        try await waitFor("the end") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.count, 1, "not sent again for a step that is gone")
        XCTAssertNil(app.agentAnswers.failure(for: key), "a failure of step 1 isn't shown on step 2")
        XCTAssertEqual(try appPolicy(app, pane).target, Self.target(2))
    }

    // MARK: Other refusals

    func testNotShowingAndUnsupportedShowTheirNoteWithOpenPane() async throws {
        let (app, backend, pane, key) = try await app(info: Self.agent(step: Self.single(1)))
        backend.answerErrors = [BackendError(code: "not_showing", message: "the picker is not on the pane's screen")]
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1), .option(1))
        try await waitFor("the refusal") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(backend.answers.count, 1, "not_showing is not retried")
        XCTAssertEqual(app.agentAnswers.failure(for: key), .notShowing)
        var view = view(try appPolicy(app, pane), failure: .notShowing)
        XCTAssertEqual(view.failureLabel?.stringValue, AgentAnswerFailure.notShowing.message)
        XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled), "the user may press again")
        view.removeFromSuperview()

        backend.answerErrors = [BackendError(code: "unsupported", message: "the application has bracketed paste off")]
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1), .text("solarized"))
        try await waitFor("the refusal") { !app.agentAnswers.isSending(for: key) }
        XCTAssertEqual(app.agentAnswers.failure(for: key), .unsupported)
        let refused = try appPolicy(app, pane)
        XCTAssertFalse(refused.canSendWriteIn)
        view = self.view(refused, failure: .unsupported)
        XCTAssertEqual(view.failureLabel?.stringValue, "The Write-in can't be sent from here. Type it in the terminal.")
        XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
        XCTAssertEqual(view.writeInField?.isEnabled, false)
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled), "an option still goes")
    }

    // MARK: Without the feature

    /// A daemon of 0.1.40: no `index` (whatever the target says) and no retry after `busy`.
    func testWithoutTheFeatureThereIsNoIndexAndNoRetry() async throws {
        let legacy = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: Self.theme.question, attention: true,
                               needsUser: true, questions: [Self.theme],
                               question: AgentQuestion(id: "q1", answer: ["option", "text", "skip"], options: 3))
        let (app, backend, pane, key) = try await app(features: ["agent.answer"], info: legacy)
        XCTAssertFalse(app.canAnswerSteps(on: AppDelegate.localKey))
        let shown = try appPolicy(app, pane)
        XCTAssertNil(shown.target)
        XCTAssertNil(shown.positionText)
        XCTAssertEqual(shown.answerTarget, Self.target(nil, id: "q1"))
        XCTAssertEqual(TriagePopoverController.answerGuardID(shown), "answer:q1", "1.0.31's settle key")

        backend.answerErrors = [BackendError(code: "busy", message: "an answer was just sent")]
        app.answerQuestion(machine: AppDelegate.localKey, pane: pane, target: Self.target(1, id: "q1"), .option(2))
        try await waitFor("the refusal") { !app.agentAnswers.isSending(for: key) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(backend.answers.count, 1, "no busy retry without agent.answer.steps")
        XCTAssertNil(backend.answers.first?.index, "and no index")
        XCTAssertEqual(app.agentAnswers.failure(for: key), .busy)
        let view = view(try appPolicy(app, pane), failure: .busy)
        XCTAssertEqual(view.failureLabel?.stringValue, AgentAnswerFailure.busy.message, "1.0.31's words")
    }

    // MARK: The settle, on every surface

    func testTheSettleStartsOverOnTheNextStepInTheBar() async throws {
        AskBar.settleDelay = 0.3
        let first = try policy(Self.agent(step: Self.single(1)))
        let bar = AgentAnswerBar(first, sending: false, failure: nil, agentName: "Antigravity")
        var sent: [(AgentAnswerTarget, AgentAnswer)] = []
        bar.onAnswer = { sent.append(($0, $1)) }
        bar.frame = NSRect(x: 0, y: 0, width: 460, height: bar.fit(width: 460, limit: 1000))
        window.contentView!.addSubview(bar)
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(bar.positionLabel.stringValue, "Question 1 of 2")
        XCTAssertFalse(bar.positionLabel.isHidden)
        XCTAssertLessThan(bar.positionLabel.frame.maxY, bar.label.frame.minY + 0.5, "above the question")
        XCTAssertTrue(bar.isSettling)
        try await waitFor("step 1's settle") { bar.canAnswer && bar.answerView.optionButtons.first?.isEnabled == true }
        bar.answerView.optionButtons[0].performClick(nil)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.0, Self.target(1))

        // Between the steps: nothing to press, nothing to settle.
        var tracker = AgentAnswerTracker()
        tracker.sync(with: Self.agent(step: Self.single(1)))
        _ = tracker.begin(Self.target(1), .option(1))
        tracker.finish(Self.target(1), error: nil, questions: [Self.theme, Self.languages])
        bar.show(try policy(Self.agent(step: nil), tracker: tracker), sending: false, failure: nil, agentName: "Antigravity")
        XCTAssertFalse(bar.canAnswer)
        XCTAssertTrue(pressable(bar.answerView).isEmpty)

        // Step 2 settles anew.
        tracker.sync(with: Self.agent(step: Self.multi(2)))
        bar.show(try policy(Self.agent(step: Self.multi(2)), tracker: tracker), sending: false, failure: nil, agentName: "Antigravity")
        XCTAssertEqual(bar.positionLabel.stringValue, "Question 2 of 2")
        XCTAssertTrue(bar.isSettling, "a new step settles anew")
        XCTAssertTrue(pressable(bar.answerView).isEmpty)
        bar.answerView.onAnswer?(Self.target(2), .options([1]))
        XCTAssertEqual(sent.count, 1, "nothing goes inside the settle")
        try await waitFor("step 2's settle") { bar.canAnswer && bar.answerView.optionButtons.first?.isEnabled == true }
        bar.answerView.optionButtons[0].performClick(nil)
        bar.answerView.submitButton?.performClick(nil)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.last?.0, Self.target(2))
        XCTAssertEqual(sent.last?.1, .options([1]))
        // A press for another step than the bar shows goes nowhere.
        bar.answerView.onAnswer?(Self.target(1), .option(1))
        XCTAssertEqual(sent.count, 2)

        // The position counts in the bar's height, and goes before the question in one row.
        let withPosition = bar.fullHeight(forWidth: 460)
        let one = AgentAnswerBar(try policy(Self.agent([Self.languages], step: Self.multi(1))), sending: false, failure: nil, agentName: "Antigravity")
        XCTAssertGreaterThan(withPosition, one.fullHeight(forWidth: 460))
        bar.frame.size.height = AskBar.height
        XCTAssertEqual(bar.fit(width: 460, limit: AskBar.height), AskBar.height)
        bar.layoutSubtreeIfNeeded()
        XCTAssertTrue(bar.isCompact)
        XCTAssertTrue(bar.positionLabel.isHidden)
        XCTAssertEqual(bar.label.stringValue, "Question 2 of 2: Which languages do you use most?")
    }

    func testTheSettleStartsOverOnTheNextStepInQuickLook() throws {
        let info = Self.agent(step: Self.single(1))
        let entry = AgentEntry(machine: "local", machineName: "macbook", pane: 4,
                               workspace: Workspace(id: 1, name: "clotho", tabs: [], activeTab: nil), tab: nil,
                               paneTitle: "zsh", tabTitle: "zsh", info: info, canReply: true, canMute: true)
        let card = try XCTUnwrap(OverviewCard(entry))
        let drawer = OverviewQuickLookDrawer()
        var sent: [(PaneKey, AgentAnswerTarget, AgentAnswer)] = []
        drawer.onAnswerQuestion = { sent.append(($0, $1, $2)) }
        let t0 = Date()
        var detail = OverviewQuickLookDetail(card: card, agent: info, canDecide: true, canReply: true, peekLines: [], changedFiles: [])
        detail.answerPolicy = try policy(info)
        drawer.update(detail, now: t0)
        XCTAssertEqual(drawer.answerPositionLabel.stringValue, "Question 1 of 2")
        XCTAssertFalse(drawer.answerPositionLabel.isHidden)
        XCTAssertEqual(drawer.answerPromptLabel.stringValue, Self.theme.question)
        XCTAssertEqual(drawer.answerGuard.requestID, Self.target(1).settleID)
        drawer.answerPressed(Self.target(1), .option(1), now: t0.addingTimeInterval(0.2))
        XCTAssertTrue(sent.isEmpty, "inside the settle")
        drawer.refreshAnswer(now: t0.addingTimeInterval(0.6))
        drawer.answerPressed(Self.target(1), .option(1), now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.1, Self.target(1))

        // Step 2: its own settle, from when it showed.
        let next = Self.agent(step: Self.multi(2))
        detail.agent = next
        var tracker = AgentAnswerTracker()
        tracker.sync(with: info)
        _ = tracker.begin(Self.target(1), .option(1))
        tracker.finish(Self.target(1), error: nil, questions: [Self.theme, Self.languages])
        detail.answerPolicy = try policy(next, tracker: tracker)
        drawer.update(detail, now: t0.addingTimeInterval(1))
        XCTAssertEqual(drawer.answerPositionLabel.stringValue, "Question 2 of 2")
        XCTAssertEqual(drawer.answerPromptLabel.stringValue, Self.languages.question)
        XCTAssertEqual(drawer.answerGuard.requestID, Self.target(2).settleID)
        drawer.refreshAnswer(now: t0.addingTimeInterval(1.2))
        XCTAssertTrue(pressable(drawer.answerView).isEmpty, "a new step settles anew")
        drawer.answerPressed(Self.target(2), .options([2]), now: t0.addingTimeInterval(1.2))
        XCTAssertEqual(sent.count, 1)
        drawer.refreshAnswer(now: t0.addingTimeInterval(1.6))
        XCTAssertTrue(drawer.answerView.optionButtons.allSatisfy(\.isEnabled))
        drawer.answerPressed(Self.target(2), .options([2]), now: t0.addingTimeInterval(1.6))
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.last?.1, Self.target(2))
        XCTAssertEqual(sent.last?.2, .options([2]))
        drawer.answerPressed(Self.target(1), .option(1), now: t0.addingTimeInterval(2))
        XCTAssertEqual(sent.count, 2, "not for a step the drawer doesn't show")
    }

    // MARK: The popover

    private static let popoverFeatures = "pane.keys,agent.decide,agent.answer,agent.answer.steps"

    @MainActor
    private struct Scene {
        let app: AppDelegate
        let fake: FakeBackend
        let pane: PaneID
        let popover: TriagePopoverController
        let window: NSWindow
        let saved: [String: Any]
        let bringsForward: Bool
        let entry: AgentEntry

        var cardKey: String { "\(entry.machine)|\(entry.pane)" }
        var paneKey: PaneKey { PaneKey(machine: entry.machine, pane: pane) }
        var answerView: AgentAnswerView? { popover.answerViews[cardKey] }

        func close() {
            window.close()
            ChangesFixture.quit(app)
            ChangesFixture.restore(saved)
            AppDelegate.openingAgentBringsAppForward = bringsForward
        }

        func currentEntry() -> AgentEntry? { app.agentEntries(monitoredOnly: false).first { $0.pane == pane } }
    }

    private func scene(_ info: AgentInfo) async throws -> Scene {
        let saved = ChangesFixture.prepare(features: Self.popoverFeatures)
        let bringsForward = AppDelegate.openingAgentBringsAppForward
        AppDelegate.openingAgentBringsAppForward = false
        let app = ChangesFixture.launch()
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        fake.setAgent(pane, info)
        try await ChangesFixture.wait("agent synced") { app.store.state.pane(pane)?.agent?.question == info.question }
        let entry = try XCTUnwrap(app.agentEntries(monitoredOnly: false).first { $0.pane == pane })
        let popover = TriagePopoverController(app: app)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 372, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = popover.view
        return Scene(app: app, fake: fake, pane: pane, popover: popover, window: window, saved: saved, bringsForward: bringsForward,
                     entry: entry)
    }

    func testTheCardShowsTheStepAndSettlesAnewOnTheNextOne() async throws {
        let s = try await scene(Self.agent(step: Self.single(1)))
        defer { s.close() }
        s.popover.reload()
        XCTAssertEqual(s.popover.guards[s.cardKey]?.requestID, Self.target(1).settleID, "keyed by the step")
        XCTAssertEqual(s.popover.pickerPositions[s.cardKey]?.stringValue, "Question 1 of 2")
        XCTAssertEqual(s.popover.pickerHeadlines[s.cardKey]?.stringValue, Self.theme.question)
        XCTAssertTrue(pressable(try XCTUnwrap(s.answerView)).isEmpty, "inside the settle")
        // Shown a second ago (a guard keeps the time it first showed an id: forget the id first).
        s.popover.armGuard(cardKey: s.cardKey, requestID: nil, now: Date())
        s.popover.armGuard(cardKey: s.cardKey, requestID: Self.target(1).settleID, now: Date().addingTimeInterval(-1))
        s.popover.reload(force: true)
        let view = try XCTUnwrap(s.answerView)
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled))
        view.optionButtons[2].performClick(nil)
        try await ChangesFixture.wait("step 1's answer") { s.fake.answers.count == 1 && !s.app.agentAnswers.isSending(for: s.paneKey) }
        XCTAssertEqual(s.fake.answers.first?.index, 1)
        XCTAssertEqual(s.fake.answers.first?.answer, .option(3))

        try await ChangesFixture.wait("the step to leave") { s.app.store.state.pane(s.pane)?.agent?.question?.step == nil }
        s.popover.reload(force: true)
        XCTAssertNil(s.popover.guards[s.cardKey]?.requestID, "nothing to settle between the steps")
        XCTAssertTrue(pressable(try XCTUnwrap(s.answerView)).isEmpty)
        let between = try XCTUnwrap(s.currentEntry())
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: between, target: Self.target(1), .option(1),
                                                       now: Date().addingTimeInterval(5)))

        s.fake.showStep(s.pane, Self.multi(2))
        try await ChangesFixture.wait("step 2") { s.app.store.state.pane(s.pane)?.agent?.question?.step?.index == 2 }
        s.popover.reload(force: true)
        XCTAssertEqual(s.popover.guards[s.cardKey]?.requestID, Self.target(2).settleID)
        XCTAssertEqual(s.popover.guards[s.cardKey]?.isSettling(at: Date()), true, "a new step settles anew")
        XCTAssertEqual(s.popover.pickerPositions[s.cardKey]?.stringValue, "Question 2 of 2")
        XCTAssertEqual(s.popover.pickerHeadlines[s.cardKey]?.stringValue, Self.languages.question)
        XCTAssertTrue(pressable(try XCTUnwrap(s.answerView)).isEmpty)
        let second = try XCTUnwrap(s.currentEntry())
        XCTAssertFalse(s.popover.performQuestionAnswer(cardKey: s.cardKey, entry: second, target: Self.target(2), .options([1])))
        XCTAssertEqual(s.answerView?.submitButton?.title, "Submit All Answers")
        XCTAssertEqual(s.fake.answers.count, 1)

        // The Pane's bar draws the same step.
        try await ChangesFixture.wait("the Pane's bar") { s.app.paneHosts[s.paneKey]?.answerBar?.policy.target == Self.target(2) }
        let bar = try XCTUnwrap(s.app.paneHosts[s.paneKey]?.answerBar)
        XCTAssertEqual(bar.positionLabel.stringValue, "Question 2 of 2")
    }

    /// Return in the card's Write-in sends as Send does: cleaned, and nothing over the limit or of
    /// control characters alone.
    func testReturnInTheCardsWriteInSendsTheCleanedTextWithinTheLimit() async throws {
        let s = try await scene(Self.agent([Self.theme], step: Self.single(1)))
        defer { s.close() }
        s.popover.armGuard(cardKey: s.cardKey, requestID: Self.target(1).settleID, now: Date().addingTimeInterval(-1))
        s.popover.reload()
        let view = try XCTUnwrap(s.answerView)
        let field = try XCTUnwrap(view.writeInField)
        XCTAssertTrue(field.delegate === s.popover)
        XCTAssertTrue(s.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func pressReturn() {
            XCTAssertTrue(s.popover.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        }

        // Over the limit (an input method's text, not yet cut): not sent cut.
        editor.string = String(repeating: "a", count: AgentAnswer.writeInLimit + 1)
        XCTAssertEqual(AgentAnswer.writeInLength(view.writeInText), 513)
        pressReturn()
        // Control characters alone.
        editor.string = "\u{1}\u{7}"
        pressReturn()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(s.fake.answers.isEmpty, "neither went")
        XCTAssertFalse(s.app.agentAnswers.isSending(for: s.paneKey))

        editor.string = "a\tb\n"
        pressReturn()
        try await ChangesFixture.wait("the Write-in") { s.fake.answers.count == 1 && !s.app.agentAnswers.isSending(for: s.paneKey) }
        XCTAssertEqual(s.fake.answers.first?.answer, .text("a b"))
        XCTAssertEqual(s.fake.answers.first?.index, 1)
    }
}
