import ClothoKit
import UIKit
import XCTest
@testable import Clotho

/// Answering an Antigravity agent's picker question from the phone (`agent.answer`, clothod 0.1.40; a step
/// at a time with `agent.answer.steps`, clothod 0.1.41), without a daemon: the per-Pane answer state every
/// surface draws from (`AgentAnswerCenter`, with a send that the test holds, refuses or lets through), the
/// made-up scenarios of `-FakeAgentAnswer`, and the Write-in's limit.
@MainActor
final class AgentAnswerTests: XCTestCase {
    // MARK: Helpers

    private typealias Sent = (pane: PaneID, question: String, index: Int?, answer: AgentAnswer)

    /// Every send the center made, in order, with the target's index.
    private var sent: [Sent] = []
    /// The Panes' agents, as the center's `agent` closure reads them.
    private var agents: [PaneID: AgentInfo] = [:]
    private var canAnswer = true
    /// The daemon has `agent.answer.steps`.
    private var steps = false
    /// The error every send throws; nil lets it through.
    private var refusal: BackendError?
    /// Refusals for the next sends, one each, before `refusal` is looked at.
    private var refusals: [BackendError] = []
    /// Called with the Pane on every send, once it is recorded: what the daemon does meanwhile.
    private var onSend: ((PaneID) -> Void)?
    private var savedRetryDelay: TimeInterval = 0
    /// The send takes the agent's `question` back, as the daemon's `agent` event does.
    private var takesQuestion = false
    /// The send waits until `release()`.
    private var holds = false
    private var held: CheckedContinuation<Void, Never>?

    private nonisolated static let all = AgentQuestion(id: "q-1", answer: ["option", "text", "skip"], options: 3)

    private nonisolated static func ask(_ text: String = "Which database should the notes app use?") -> AskQuestion {
        AskQuestion(question: text, options: ["(Recommended) SQLite", "PostgreSQL", "Plain JSON files"].map { AskQuestionOption(label: $0) })
    }

    /// A hook-reported Antigravity that waits with `questions`, and `question` when given.
    private nonisolated static func agy(questions: [AskQuestion]? = [ask()], question: AgentQuestion? = all) -> AgentInfo {
        AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: "Which database should the notes app use?",
                  attention: true, needsUser: true, questions: questions, question: question)
    }

    override func setUp() async throws {
        savedRetryDelay = AgentAnswerCenter.busyRetryDelay
        AgentAnswerCenter.busyRetryDelay = 0
    }

    override func tearDown() async throws {
        AgentAnswerCenter.busyRetryDelay = savedRetryDelay
    }

    private func makeCenter() -> AgentAnswerCenter {
        AgentAnswerCenter(
            send: { [unowned self] pane, target, answer in
                self.sent.append((pane, target.questionID, target.index, answer))
                self.onSend?(pane)
                if self.takesQuestion { self.agents[pane]?.question = nil }
                if self.holds { await withCheckedContinuation { self.held = $0 } }
                if !self.refusals.isEmpty { throw self.refusals.removeFirst() }
                if let refusal = self.refusal { throw refusal }
            },
            agent: { [unowned self] in self.agents[$0] },
            canAnswer: { [unowned self] in self.canAnswer },
            steps: { [unowned self] in self.steps }
        )
    }

    private static func busy() -> BackendError { BackendError(code: "busy", message: "refused: busy") }
    private static func stale() -> BackendError { BackendError(code: "stale", message: "refused: stale") }

    // The user's own two-question ask (clothod's `antigravity/pre_ask_user.json`).
    private nonisolated static let theme = AskQuestion(question: "What editor theme do you prefer?",
                                                       options: ["(Recommended) Dark", "Light", "High contrast"].map { AskQuestionOption(label: $0) })
    private nonisolated static let languages = AskQuestion(question: "Which languages do you use most?", multiSelect: true,
                                                           options: ["Rust", "Swift", "Go", "Python"].map { AskQuestionOption(label: $0) })
    private nonisolated static let step1 = AgentQuestion.Step(index: 1, multi: false, options: 3, answer: ["option", "text", "skip"])
    private nonisolated static let step2 = AgentQuestion.Step(index: 2, multi: true, options: 4, answer: ["options", "skip"])

    /// That ask as clothod 0.1.41 has it, with `step` showing (nil: no question of it is provably up).
    private nonisolated static func stepped(_ step: AgentQuestion.Step?, id: String = "q-s") -> AgentInfo {
        agy(questions: [theme, languages], question: AgentQuestion(id: id, answer: [], options: 3, count: 2, step: step))
    }

    /// Waits until a held send has started.
    private func waitForHeld() async {
        for _ in 0..<2000 where held == nil {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertNotNil(held, "the send started")
    }

    private func release() {
        held?.resume()
        held = nil
    }

    private func refuse(_ code: String) {
        refusal = BackendError(code: code, message: "refused: \(code)")
    }

    private func policy(_ center: AgentAnswerCenter, _ pane: PaneID = 1) -> AgentAnswerPolicy? {
        agents[pane].flatMap { center.policy(for: $0, pane: pane) }
    }

    // MARK: One press, one send

    func testOnePressSendsOnceAndASecondWhileSendingSendsNothing() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        holds = true
        let first = Task { await center.answer(pane: 1, question: "q-1", .option(2)) }
        await waitForHeld()
        XCTAssertTrue(center.isSending(1))
        XCTAssertNil(center.failure(for: 1))

        let second = await center.answer(pane: 1, question: "q-1", .option(1))
        XCTAssertEqual(second, .notSent)
        let third = await center.answer(pane: 1, question: "q-1", .skip)
        XCTAssertEqual(third, .notSent)
        XCTAssertEqual(sent.count, 1, "nothing goes while an answer is on its way")

        release()
        let outcome = await first.value
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.pane, 1)
        XCTAssertEqual(sent.first?.question, "q-1")
        XCTAssertEqual(sent.first?.answer, .option(2))
        XCTAssertFalse(center.isSending(1))
    }

    func testAnAnswerThatWentReadsAsAnsweredAndTakesNoOther() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        XCTAssertNil(policy(center)?.viewOnly, "answerable before")
        let outcome = await center.answer(pane: 1, question: "q-1", .text("DuckDB"))
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(policy(center)?.viewOnly, .answered)
        XCTAssertEqual(policy(center)?.viewOnlyText, "Answered. Waiting for Antigravity.")
        XCTAssertNil(center.failure(for: 1))

        let again = await center.answer(pane: 1, question: "q-1", .option(1))
        XCTAssertEqual(again, .notSent)
        XCTAssertEqual(sent.count, 1, "an answered question takes no second answer")

        // The daemon's event takes the `question` back: still answered, until Antigravity moves on.
        agents[1]?.question = nil
        center.sync(1, with: agents[1])
        XCTAssertEqual(policy(center)?.viewOnly, .answered)
    }

    func testTheEventBeforeTheReplyReadsAsSending() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        holds = true
        takesQuestion = true
        let press = Task { await center.answer(pane: 1, question: "q-1", .option(1)) }
        await waitForHeld()
        XCTAssertNil(agents[1]?.question, "the daemon took the question back before it replied")
        center.sync(1, with: agents[1])
        XCTAssertEqual(policy(center)?.viewOnly, .sending)
        XCTAssertEqual(policy(center)?.viewOnlyText, "Sending your answer…")
        XCTAssertTrue(center.isSending(1))

        release()
        let outcome = await press.value
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(policy(center)?.viewOnly, .answered)
        XCTAssertEqual(sent.count, 1)
    }

    // MARK: Refusals

    func testStaleLocksTheQuestion() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        refuse("stale")
        let outcome = await center.answer(pane: 1, question: "q-1", .option(1))
        XCTAssertEqual(outcome, .refused(.changed))
        XCTAssertEqual(center.failure(for: 1), .changed)
        XCTAssertEqual(center.failure(for: 1)?.locksQuestion, true)
        XCTAssertFalse(center.isSending(1))

        refusal = nil
        for answer in [AgentAnswer.option(1), .option(2), .text("x"), .skip] {
            let again = await center.answer(pane: 1, question: "q-1", answer)
            XCTAssertEqual(again, .notSent)
        }
        XCTAssertEqual(sent.count, 1, "nothing more goes for a question that is over")
        XCTAssertEqual(center.failure(for: 1), .changed, "and the note stays")
    }

    func testUnsupportedTurnsOffOnlyThatWay() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        refuse("unsupported")
        let outcome = await center.answer(pane: 1, question: "q-1", .text("DuckDB"))
        XCTAssertEqual(outcome, .refused(.unsupported))
        XCTAssertEqual(center.failure(for: 1), .unsupported)
        XCTAssertEqual(center.failure(for: 1)?.locksQuestion, false)

        let after = policy(center)
        XCTAssertNil(after?.viewOnly, "the question can still be answered")
        XCTAssertEqual(after?.allowsWriteIn, true, "the field stays in sight")
        XCTAssertEqual(after?.canSendWriteIn, false, "and takes no answer")
        XCTAssertEqual(after?.canSkip, true)
        XCTAssertEqual(after?.options.map(\.canPick), [true, true, true])
        XCTAssertEqual(after.map { $0.failureText(.unsupported) }, after?.writeInRefusedText)

        refusal = nil
        let text = await center.answer(pane: 1, question: "q-1", .text("DuckDB"))
        XCTAssertEqual(text, .notSent)
        XCTAssertEqual(sent.count, 1, "the refused way isn't sent again")
        let option = await center.answer(pane: 1, question: "q-1", .option(3))
        XCTAssertEqual(option, .sent)
        XCTAssertEqual(sent.count, 2, "another way still goes")
        XCTAssertEqual(sent.last?.answer, .option(3))
    }

    func testNotShowingAndBusyAllowAnotherPressAndNeverSendAgainThemselves() async {
        for (code, failure) in [("not_showing", AgentAnswerFailure.notShowing), ("busy", .busy)] {
            sent = []
            agents[1] = Self.agy()
            let center = makeCenter()
            refuse(code)
            let outcome = await center.answer(pane: 1, question: "q-1", .option(1))
            XCTAssertEqual(outcome, .refused(failure), code)
            XCTAssertEqual(center.failure(for: 1), failure, code)
            XCTAssertEqual(center.failure(for: 1)?.locksQuestion, false, code)
            XCTAssertNil(policy(center)?.viewOnly, code)
            XCTAssertEqual(policy(center)?.options.map(\.canPick), [true, true, true], code)

            // Nothing goes on its own after a refusal.
            try? await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(sent.count, 1, "\(code): no retry")

            // The user presses again: a new send, and the daemon decides again.
            refusal = nil
            let again = await center.answer(pane: 1, question: "q-1", .option(1))
            XCTAssertEqual(again, .sent, code)
            XCTAssertEqual(sent.count, 2, code)
            XCTAssertNil(center.failure(for: 1), code)
            XCTAssertEqual(policy(center)?.viewOnly, .answered, code)
        }
    }

    func testAnyOtherErrorKeepsItsWordsAndAllowsAnotherPress() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        refusal = BackendError(code: "bad_request", message: "no such pane")
        let outcome = await center.answer(pane: 1, question: "q-1", .skip)
        XCTAssertEqual(outcome, .refused(.other("no such pane")))
        XCTAssertEqual(center.failure(for: 1)?.message, "no such pane")
        refusal = nil
        let again = await center.answer(pane: 1, question: "q-1", .skip)
        XCTAssertEqual(again, .sent)
        XCTAssertEqual(sent.count, 2)
    }

    // MARK: Keeping up with the agent

    func testSyncForgetsOnANewQuestionAndWhenTheQuestionsClear() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        _ = await center.answer(pane: 1, question: "q-1", .option(1))
        XCTAssertEqual(policy(center)?.viewOnly, .answered)

        // The same words asked again, under a new id: answerable again.
        agents[1] = Self.agy(question: AgentQuestion(id: "q-2", answer: ["option", "text", "skip"], options: 3))
        center.sync(1, with: agents[1])
        XCTAssertNil(policy(center)?.viewOnly)
        XCTAssertEqual(policy(center)?.questionID, "q-2")

        // A failure is about its question only.
        refuse("stale")
        _ = await center.answer(pane: 1, question: "q-2", .option(1))
        XCTAssertEqual(center.failure(for: 1), .changed)
        agents[1] = Self.agy(questions: [Self.ask("Which language?")],
                             question: AgentQuestion(id: "q-3", answer: ["option"], options: 3))
        center.sync(1, with: agents[1])
        XCTAssertNil(center.failure(for: 1))
        refusal = nil
        let next = await center.answer(pane: 1, question: "q-3", .option(1))
        XCTAssertEqual(next, .sent, "the lock went with the question it was for")

        // Antigravity moved on: nothing is kept for the Pane.
        agents[1] = AgentInfo(kind: "antigravity", state: .running, source: "hook")
        center.sync(1, with: agents[1])
        XCTAssertNil(center.trackers[1])

        // A closed Pane, the same.
        agents[2] = Self.agy()
        refuse("busy")
        _ = await center.answer(pane: 2, question: "q-1", .option(1))
        XCTAssertNotNil(center.trackers[2])
        agents[2] = nil
        center.sync(2, with: nil)
        XCTAssertNil(center.trackers[2])
        XCTAssertNil(center.failure(for: 2))
    }

    func testAPaneThatClosesWhileSendingKeepsNothingAfterTheReply() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        holds = true
        let press = Task { await center.answer(pane: 1, question: "q-1", .option(1)) }
        await waitForHeld()
        agents[1] = nil
        center.sync(1, with: nil)
        XCTAssertTrue(center.isSending(1), "the answer on its way is still known")
        release()
        _ = await press.value
        XCTAssertNil(center.trackers[1])
    }

    func testPanesKeepTheirOwnState() async {
        agents[1] = Self.agy()
        agents[2] = Self.agy()
        let center = makeCenter()
        refuse("stale")
        _ = await center.answer(pane: 1, question: "q-1", .option(1))
        refusal = nil
        let other = await center.answer(pane: 2, question: "q-1", .option(2))
        XCTAssertEqual(other, .sent)
        XCTAssertEqual(center.failure(for: 1), .changed)
        XCTAssertNil(center.failure(for: 2))
        XCTAssertEqual(policy(center, 2)?.viewOnly, .answered)
        XCTAssertNil(policy(center, 1)?.viewOnly)
    }

    func testPolicyOnlyReads() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        _ = await center.answer(pane: 1, question: "q-1", .option(1))
        let before = center.trackers
        // What a body would ask about another question: the answer is right and nothing is changed.
        let next = Self.agy(question: AgentQuestion(id: "q-2", answer: ["option"], options: 3))
        XCTAssertNil(center.policy(for: next, pane: 1)?.viewOnly, "the mark is about q-1")
        XCTAssertEqual(center.trackers, before)
        XCTAssertNil(center.policy(for: Self.agy(), pane: 9)?.viewOnly)
        XCTAssertNil(center.trackers[9], "asking makes no tracker")
    }

    // MARK: Daemons that can't

    func testADaemonThatCantAnswerSendsNothing() async {
        agents[1] = Self.agy()
        let center = makeCenter()
        canAnswer = false
        XCTAssertEqual(policy(center)?.viewOnly, .daemonTooOld)
        XCTAssertEqual(policy(center)?.viewOnlyText, "Answer in the terminal")
        XCTAssertEqual(policy(center)?.options.map(\.canPick), [false, false, false])
        let outcome = await center.answer(pane: 1, question: "q-1", .option(1))
        XCTAssertEqual(outcome, .notSent)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(center.trackers[1])
    }

    /// An older daemon sends no `questions`: there is no policy, so no surface draws a panel.
    func testAnAgentWithoutQuestionsHasNoPolicy() {
        let center = makeCenter()
        let plain = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: "Which database?", attention: true, needsUser: true)
        XCTAssertFalse(plain.holdsPickerQuestion)
        XCTAssertNil(center.policy(for: plain, pane: 1))
        // Another kind's structured question is `agent.decide`'s, not the picker's.
        let claude = AgentInfo(kind: "claude", state: .waiting, source: "hook", questions: [Self.ask()])
        XCTAssertNil(center.policy(for: claude, pane: 1))
    }

    func testAConnectionThatIsntConnectedCantAnswer() async {
        let host = Machine(name: "devbox", host: "devbox", user: "user")
        let connection = MachineConnection(machine: host, transport: SSHTransport(machine: host))
        XCTAssertFalse(connection.canAnswerQuestions)
        let outcome = await connection.answers.answer(pane: 1, question: "q-1", .option(1))
        XCTAssertEqual(outcome, .notSent)
        XCTAssertEqual(connection.answers.policy(for: Self.agy(), pane: 1)?.viewOnly, .daemonTooOld)
        // A real agent is shown as it is; a Pane without one shows none (no `-FakeAgentAnswer` here).
        XCTAssertEqual(connection.shownAgent(Pane(id: 1, cols: 80, rows: 24, agent: Self.agy())), Self.agy())
        XCTAssertNil(connection.shownAgent(Pane(id: 2, cols: 80, rows: 24)))
        // A reply that can't go says so and sends nothing.
        let reply = await connection.sendReply(to: 1, text: "hello", keys: ["enter"])
        XCTAssertNotNil(reply)
    }

    func testAWriteInIsLoggedAsItsLength() {
        XCTAssertEqual(AgentAnswerCenter.logText(.text("a secret")), "write-in (8 chars)")
        XCTAssertEqual(AgentAnswerCenter.logText(.option(2)), "option 2")
        XCTAssertEqual(AgentAnswerCenter.logText(.skip), "skip")
    }

    // MARK: A step at a time (`agent.answer.steps`)

    /// Without the feature, a call that carries `count` and `step` reads exactly as with 0.1.40, the
    /// answer goes without an index, and `busy` is not sent again.
    func testWithoutStepsEverythingIsAsBefore() async throws {
        agents[1] = Self.stepped(Self.step1)
        var single = Self.agy()
        single.question?.count = 1
        single.question?.step = AgentQuestion.Step(index: 1, multi: false, options: 3, answer: ["option", "text", "skip"])
        agents[2] = single
        let center = makeCenter()
        for pane: PaneID in [1, 2] {
            let info = try XCTUnwrap(agents[pane])
            XCTAssertEqual(policy(center, pane), info.answerPolicy(canAnswer: true), "pane \(pane) before")
            center.sync(pane, with: info)
            XCTAssertEqual(policy(center, pane), info.answerPolicy(canAnswer: true), "pane \(pane) with a tracker")
        }
        XCTAssertEqual(policy(center, 1)?.viewOnly, .severalQuestions)
        XCTAssertNil(policy(center, 1)?.positionText)

        let outcome = await center.answer(pane: 2, target: AgentAnswerTarget(questionID: "q-1", index: 1), .option(2))
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(sent.last?.index, "no index without the feature")

        agents[3] = Self.agy()
        refusals = [Self.busy()]
        let busy = await center.answer(pane: 3, target: AgentAnswerTarget(questionID: "q-1", index: 1), .option(1))
        XCTAssertEqual(busy, .refused(.busy))
        XCTAssertEqual(sent.count, 2, "busy is not sent again without the feature")
        XCTAssertEqual(center.failure(for: 3), .busy)
    }

    func testATrackerFromTheFirstSightOfAStep() throws {
        steps = true
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        XCTAssertNil(center.trackers[1])
        center.sync(1, with: agents[1])
        XCTAssertNotNil(center.trackers[1], "kept from the first sight of the question")
        let first = try XCTUnwrap(policy(center))
        XCTAssertNil(first.viewOnly)
        XCTAssertEqual(first.positionText, "Question 1 of 2")
        XCTAssertEqual(first.answerTarget, AgentAnswerTarget(questionID: "q-s", index: 1))

        // Answered in the terminal, or its Write-in open there: no step, and which one is known.
        agents[1] = Self.stepped(nil)
        center.sync(1, with: agents[1])
        let later = try XCTUnwrap(policy(center))
        XCTAssertEqual(later.viewOnly, .pageNotShowing)
        XCTAssertEqual(later.viewOnlyText, "Question 1 of 2 is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller.")
        XCTAssertNil(later.answerTarget?.index)

        // A question that asks nothing more keeps none.
        agents[1] = AgentInfo(kind: "antigravity", state: .running, source: "hook")
        center.sync(1, with: agents[1])
        XCTAssertNil(center.trackers[1])
        center.sync(2, with: AgentInfo(kind: "antigravity", state: .running, source: "hook"))
        XCTAssertNil(center.trackers[2])
    }

    func testWithStepsATargetWithoutAStepSendsNothing() async {
        steps = true
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        let outcome = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: nil), .option(1))
        XCTAssertEqual(outcome, .notSent)
        let wrapped = await center.answer(pane: 1, question: "q-s", .skip)
        XCTAssertEqual(wrapped, .notSent)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(center.isSending(1))
    }

    func testAnOptionOnStepOneThenTheNextStep() async throws {
        steps = true
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        center.sync(1, with: agents[1])
        let target = try XCTUnwrap(policy(center)?.answerTarget)
        // The daemon takes the step back: the picker is moving on.
        onSend = { [unowned self] pane in self.agents[pane] = Self.stepped(nil) }
        let outcome = await center.answer(pane: 1, target: target, .option(2))
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.last?.question, "q-s")
        XCTAssertEqual(sent.last?.index, 1)
        XCTAssertEqual(sent.last?.answer, .option(2))

        let waiting = try XCTUnwrap(policy(center))
        XCTAssertEqual(waiting.viewOnly, .awaitingNextStep)
        XCTAssertEqual(waiting.viewOnlyText, "Answer sent. The next question shows here once it's up in the terminal.")
        XCTAssertFalse(AgentAnswerPanel.answersInTerminal(waiting))

        agents[1] = Self.stepped(Self.step2)
        center.sync(1, with: agents[1])
        let next = try XCTUnwrap(policy(center))
        XCTAssertNil(next.viewOnly)
        XCTAssertEqual(next.stepIndex, 2)
        XCTAssertEqual(next.positionText, "Question 2 of 2")
        XCTAssertEqual(next.prompt, "Which languages do you use most?")
        XCTAssertTrue(next.isMultiSelect)
        XCTAssertEqual(next.answerTarget, AgentAnswerTarget(questionID: "q-s", index: 2))
    }

    func testTickedOptionsOnTheLastStepSubmitAll() async throws {
        steps = true
        agents[1] = Self.stepped(Self.step2)
        let center = makeCenter()
        center.sync(1, with: agents[1])
        let last = try XCTUnwrap(policy(center))
        XCTAssertNil(last.viewOnly)
        XCTAssertTrue(last.allowsSubmit)
        XCTAssertTrue(last.canSubmit)
        XCTAssertTrue(last.submitsAll)
        XCTAssertEqual(last.submitTitle, "Submit All Answers")
        XCTAssertEqual(last.options.map(\.canPick), [true, true, true, true])
        XCTAssertFalse(last.allowsWriteIn)

        onSend = { [unowned self] pane in self.agents[pane] = Self.stepped(nil) }
        let target = try XCTUnwrap(last.answerTarget)
        let outcome = await center.answer(pane: 1, target: target, .options([2, 3]))
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(sent.last?.index, 2)
        XCTAssertEqual(sent.last?.answer, .options([2, 3]))
        XCTAssertEqual(policy(center)?.viewOnly, .answered)
        XCTAssertEqual(policy(center)?.viewOnlyText, "All answers sent. Waiting for Antigravity.")
    }

    // MARK: Busy, with steps

    func testBusyThenTakenSendsTheSameStepTwice() async throws {
        steps = true
        AgentAnswerCenter.busyRetryDelay = 0.3
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        center.sync(1, with: agents[1])
        refusals = [Self.busy()]
        let target = AgentAnswerTarget(questionID: "q-s", index: 1)
        let press = Task { await center.answer(pane: 1, target: target, .option(3)) }
        for _ in 0..<2000 where sent.isEmpty {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(sent.count, 1, "the retry waits")
        XCTAssertTrue(center.isSending(1), "still on its way through the wait")
        XCTAssertNil(center.failure(for: 1))
        let second = await center.answer(pane: 1, target: target, .option(1))
        XCTAssertEqual(second, .notSent, "nothing else goes meanwhile")

        let outcome = await press.value
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.map { $0.index }, [1, 1])
        XCTAssertEqual(sent.map { $0.answer }, [.option(3), .option(3)])
        XCTAssertNil(center.failure(for: 1))
    }

    func testBusyTwiceIsAFailure() async throws {
        steps = true
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        center.sync(1, with: agents[1])
        refusals = [Self.busy(), Self.busy()]
        let outcome = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: 1), .option(1))
        XCTAssertEqual(outcome, .refused(.busy))
        XCTAssertEqual(sent.count, 2, "one retry, no more")
        XCTAssertEqual(center.failure(for: 1), .busy)
        let after = try XCTUnwrap(policy(center))
        XCTAssertNil(after.viewOnly, "the user may press again")
        XCTAssertEqual(after.failureText(.busy), "The terminal was still catching up. Try again.")
    }

    func testBusyAfterTheStepChangedIsNotSentAgain() async throws {
        steps = true
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        center.sync(1, with: agents[1])
        refusals = [Self.busy()]
        onSend = { [unowned self] pane in self.agents[pane] = Self.stepped(Self.step2) }
        let outcome = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: 1), .option(1))
        XCTAssertEqual(outcome, .refused(.busy))
        XCTAssertEqual(sent.count, 1, "the question moved on: a retry could land on another")
        XCTAssertNil(center.failure(for: 1), "the failure was about question 1")
        XCTAssertNil(policy(center)?.viewOnly)
        XCTAssertEqual(policy(center)?.stepIndex, 2)
    }

    func testBusyThenStaleOnTheRetryIsThePageMovingOn() async throws {
        steps = true
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        center.sync(1, with: agents[1])
        refusals = [Self.busy(), Self.stale()]
        let outcome = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: 1), .option(1))
        XCTAssertEqual(outcome, .refused(.changed))
        XCTAssertEqual(sent.count, 2)
        XCTAssertNil(center.failure(for: 1), "no failure: the page moved on")
        XCTAssertEqual(policy(center)?.viewOnly, .movedOn)
        XCTAssertEqual(policy(center)?.viewOnlyText, "The question changed in the terminal. Waiting for what it shows now…")

        let again = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: 1), .skip)
        XCTAssertEqual(again, .notSent)
        XCTAssertEqual(sent.count, 2, "nothing goes until the question changes")

        agents[1] = Self.stepped(Self.step2)
        center.sync(1, with: agents[1])
        XCTAssertNil(policy(center)?.viewOnly)
    }

    func testStaleForAStepIsThePageMovingOn() async throws {
        steps = true
        agents[1] = Self.stepped(Self.step1)
        let center = makeCenter()
        center.sync(1, with: agents[1])
        refuse("stale")
        let outcome = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: 1), .option(2))
        XCTAssertEqual(outcome, .refused(.changed))
        XCTAssertEqual(sent.count, 1, "stale is never sent again")
        XCTAssertNil(center.failure(for: 1))
        let moved = try XCTUnwrap(policy(center))
        XCTAssertEqual(moved.viewOnly, .movedOn)
        XCTAssertEqual(moved.options.map(\.canPick), [false, false, false])
        XCTAssertFalse(moved.allowsSkip)
        XCTAssertFalse(moved.allowsWriteIn)
        XCTAssertFalse(AgentAnswerPanel.answersInTerminal(moved))

        refusal = nil
        let again = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: 1), .option(1))
        XCTAssertEqual(again, .notSent)
        agents[1] = Self.stepped(Self.step2)
        center.sync(1, with: agents[1])
        XCTAssertNil(policy(center)?.viewOnly, "the next step takes an answer")
        let next = await center.answer(pane: 1, target: AgentAnswerTarget(questionID: "q-s", index: 2), .options([1]))
        XCTAssertEqual(next, .sent)
        XCTAssertEqual(sent.count, 2)
    }

    func testStillAsks() {
        let target = AgentAnswerTarget(questionID: "q-s", index: 1)
        let cases: [(AgentQuestion?, AgentAnswerTarget, Bool, String)] = [
            (nil, target, true, "taken back: still the same question"),
            (AgentQuestion(id: "q-s", count: 2), target, true, "no step"),
            (AgentQuestion(id: "q-s", count: 2, step: Self.step1), target, true, "the same step"),
            (AgentQuestion(id: "q-s", count: 2, step: Self.step2), target, false, "another step"),
            (AgentQuestion(id: "q-other", count: 2, step: Self.step1), target, false, "another question"),
            (AgentQuestion(id: "q-s", count: 2, step: Self.step1), AgentAnswerTarget(questionID: "q-s", index: nil), false, "a step, and no index"),
            (AgentQuestion(id: "q-s"), AgentAnswerTarget(questionID: "q-s", index: nil), true, "0.1.40"),
        ]
        for (question, target, expected, what) in cases {
            XCTAssertEqual(AgentAnswerCenter.stillAsks(question, target: target), expected, what)
        }
    }

    func testTickedOptionsAreLoggedAsTheirCount() {
        XCTAssertEqual(AgentAnswerCenter.logText(.options([2, 3])), "options (2)")
    }

    func testCanAnswerStepsNeedsALiveConnectionWithTheFeature() {
        let host = Machine(name: "devbox", host: "devbox", user: "user")
        let connection = MachineConnection(machine: host, transport: SSHTransport(machine: host))
        XCTAssertFalse(connection.canAnswerSteps, "not connected")
        connection.store.restore(CachedMachineState(state: ModelState(), lastSeen: Date(), daemonVersion: "0.1.41", instance: "abc",
                                                    featureNames: ["agent.answer", "agent.answer.steps"]))
        XCTAssertTrue(connection.store.isSaved)
        XCTAssertTrue(connection.store.features.contains(.agentAnswerSteps))
        XCTAssertFalse(connection.canAnswerSteps, "a saved model's features are not this connection's")

        let both: Set<Hello.Feature> = [.agentAnswer, .agentAnswerSteps]
        XCTAssertTrue(MachineConnection.canAnswerSteps(connected: true, saved: false, features: both))
        XCTAssertFalse(MachineConnection.canAnswerSteps(connected: false, saved: false, features: both))
        XCTAssertFalse(MachineConnection.canAnswerSteps(connected: true, saved: true, features: both))
        XCTAssertFalse(MachineConnection.canAnswerSteps(connected: true, saved: false, features: [.agentAnswer]))
        XCTAssertFalse(MachineConnection.canAnswerSteps(connected: true, saved: false, features: nil))
    }

    // MARK: The made-up scenarios

    func testEveryScenarioIsAHookedAntigravityThatHoldsAPickerQuestion() {
        for name in FakeAgents.answerScenarios {
            let info = FakeAgents.answerAgent(name, pane: 3)
            XCTAssertEqual(info.kind, "antigravity", name)
            XCTAssertEqual(info.source, "hook", name)
            XCTAssertTrue(info.holdsPickerQuestion, name)
            XCTAssertNotNil(info.answerPolicy(canAnswer: FakeAgents.canAnswer(name)), name)
            XCTAssertEqual(info.state, name == "running" ? .running : .waiting, name)
        }
        XCTAssertEqual(FakeAgents.answerAgent("no-such-scenario", pane: 3), FakeAgents.answerAgent("options", pane: 3))
    }

    func testAnswerableScenarios() {
        for name in ["options", "slow", "refuse-stale", "refuse-not_showing", "refuse-unsupported", "refuse-busy", "ends"] {
            let info = FakeAgents.answerAgent(name, pane: 3)
            guard let policy = info.answerPolicy(canAnswer: FakeAgents.canAnswer(name)) else { return XCTFail(name) }
            XCTAssertNil(policy.viewOnly, name)
            XCTAssertEqual(policy.questionID, "fake-question-3", name)
            XCTAssertEqual(policy.prompt, "Which test option would you like to pick?", name)
            XCTAssertEqual(policy.options.map(\.title), ["Option A – everything looks good", "Option B – testing another choice",
                                                            "Option C – just checking the layout"], name)
            XCTAssertEqual(policy.options.map(\.tag), ["Recommended", nil, nil], name)
            XCTAssertEqual(policy.options.map(\.canPick), [true, true, true], name)
            XCTAssertTrue(policy.allowsWriteIn, name)
            XCTAssertTrue(policy.allowsSkip, name)
            XCTAssertNil(policy.moreOptionsText, name)
        }
        XCTAssertEqual(FakeAgents.refusalCode("refuse-not_showing"), "not_showing")
        XCTAssertEqual(FakeAgents.refusalCode("refuse-stale"), "stale")
        XCTAssertNil(FakeAgents.refusalCode("options"))
        XCTAssertNil(FakeAgents.refusalCode("slow"))
        XCTAssertNil(FakeAgents.refusalCode("refuse-"))
    }

    func testTheLongScenario() throws {
        let info = FakeAgents.answerAgent("long", pane: 3)
        let policy = try XCTUnwrap(info.answerPolicy(canAnswer: true))
        XCTAssertNil(policy.viewOnly)
        XCTAssertEqual(policy.prompt.count, 300)
        XCTAssertEqual(policy.options.count, 6)
        XCTAssertEqual(policy.options.map(\.label.count), Array(repeating: 120, count: 6))
        XCTAssertFalse(policy.options.contains { $0.label.hasSuffix(" ") }, "no label ends in a space")
        XCTAssertEqual(policy.options.map(\.canPick), Array(repeating: true, count: 6))
        XCTAssertEqual(policy.options.first?.tag, "Recommended")
        XCTAssertEqual(info.question?.options, 8)
        XCTAssertEqual(policy.unlistedOptions, 2)
        XCTAssertEqual(policy.moreOptionsText, "2 more options in the terminal")
    }

    /// View-only is decided by the agent's `questions` and `question`, never by its tool or state.
    func testViewOnlyScenarios() throws {
        let reasons: [String: AgentAnswerPolicy.ViewOnlyReason] = [
            "viewonly": .notOffered, "multi": .multiSelect, "several": .severalQuestions, "running": .notOffered,
            "offline": .daemonTooOld,
        ]
        for (name, reason) in reasons {
            let info = FakeAgents.answerAgent(name, pane: 3)
            let policy = try XCTUnwrap(info.answerPolicy(canAnswer: FakeAgents.canAnswer(name)), name)
            XCTAssertEqual(policy.viewOnly, reason, name)
            XCTAssertEqual(policy.viewOnlyText, "Answer in the terminal", name)
            XCTAssertTrue(AgentAnswerPanel.answersInTerminal(policy), name)
            XCTAssertFalse(policy.options.isEmpty, "\(name): the options are still shown")
            XCTAssertFalse(policy.options.contains(where: \.canPick), name)
            XCTAssertFalse(policy.allowsWriteIn, name)
            XCTAssertFalse(policy.allowsSkip, name)
        }
        let running = FakeAgents.answerAgent("running", pane: 3)
        XCTAssertEqual(running.tool, "run_command")
        XCTAssertNil(running.question)
        XCTAssertEqual(FakeAgents.answerAgent("several", pane: 3).questions?.count, 2)
        XCTAssertEqual(FakeAgents.answerAgent("multi", pane: 3).questions?.first?.multiSelect, true)
        XCTAssertFalse(FakeAgents.canAnswer("offline"))
        XCTAssertTrue(FakeAgents.canAnswer("options"))
    }

    /// `ends`: once its question is over the made-up agent runs on, asking nothing, so no surface holds a panel for it.
    func testTheEndsScenarioEndsTheQuestion() {
        let ended = FakeAgents.answerAgent("ends", pane: 3, answered: true, ended: true)
        XCTAssertEqual(ended.kind, "antigravity")
        XCTAssertEqual(ended.state, .running)
        XCTAssertFalse(ended.holdsPickerQuestion)
        XCTAssertNil(ended.question)
        XCTAssertFalse(ended.needsAttention)
        XCTAssertNil(ended.answerPolicy(canAnswer: true))
        XCTAssertFalse(FakeAgents.answersSteps("ends"))
        XCTAssertTrue(FakeAgents.canAnswer("ends"))
    }

    func testAnAnsweredMadeUpAgentLosesItsQuestionAndKeepsItsQuestions() {
        let before = FakeAgents.answerAgent("options", pane: 3)
        let after = FakeAgents.answerAgent("options", pane: 3, answered: true)
        XCTAssertNotNil(before.question)
        XCTAssertNil(after.question)
        XCTAssertEqual(after.questions, before.questions)
        XCTAssertTrue(after.holdsPickerQuestion)
        XCTAssertEqual(FakeAgents.answerLogText(.option(2)), "option 2")
        XCTAssertEqual(FakeAgents.answerLogText(.text("DuckDB")), "text DuckDB")
        XCTAssertEqual(FakeAgents.answerLogText(.skip), "skip")
    }

    /// A scenario's agent through the center, as a surface has it: the slow one reads as sending once the
    /// question was taken back, then as answered.
    func testAScenarioAgentThroughTheCenter() async {
        agents[3] = FakeAgents.answerAgent("slow", pane: 3)
        let center = makeCenter()
        holds = true
        takesQuestion = true
        let press = Task { await center.answer(pane: 3, question: "fake-question-3", .option(1)) }
        await waitForHeld()
        XCTAssertEqual(policy(center, 3)?.viewOnly, .sending)
        release()
        _ = await press.value
        XCTAssertEqual(policy(center, 3)?.viewOnly, .answered)
    }

    static let stepsScenarios = FakeAgents.answerScenarios.filter { $0.hasPrefix("steps") }

    func testTheStepsScenarios() {
        XCTAssertEqual(Self.stepsScenarios, ["steps", "steps-skiponly", "steps-pagenotshowing", "steps-notlisted", "steps-notanswerable",
                                             "steps-back", "steps-stale", "steps-busy", "steps-busy2", "steps-slow", "steps-offline",
                                             "steps-refused", "steps-refused1"])
        for name in FakeAgents.answerScenarios {
            XCTAssertEqual(FakeAgents.answersSteps(name), name.hasPrefix("steps"), name)
        }
        XCTAssertFalse(FakeAgents.answersSteps("steps-no-such"))
        XCTAssertFalse(FakeAgents.answersSteps("multi"))
        XCTAssertFalse(FakeAgents.answersSteps("several"))
        XCTAssertFalse(FakeAgents.canAnswer("steps-offline"))
        XCTAssertTrue(FakeAgents.canAnswer("steps"))
        XCTAssertEqual(FakeAgents.answerLogText(.options([2, 3])), "options 2,3")
        for name in Self.stepsScenarios {
            let info = FakeAgents.answerAgent(name, pane: 3)
            XCTAssertTrue(info.holdsPickerQuestion, name)
            XCTAssertEqual(info.state, .waiting, name)
            XCTAssertEqual(info.question?.id, "fake-question-3", name)
        }
    }

    /// Each scenario as a surface with a tracker draws it, on its machine.
    func testEachStepsScenarioReadsAsIntended() throws {
        let reasons: [String: AgentAnswerPolicy.ViewOnlyReason?] = [
            "steps": nil, "steps-skiponly": nil, "steps-pagenotshowing": .pageNotShowing, "steps-notlisted": .notListed,
            "steps-notanswerable": .notAnswerable, "steps-back": nil, "steps-stale": nil, "steps-busy": nil, "steps-busy2": nil,
            "steps-slow": nil, "steps-offline": .daemonTooOld, "steps-refused": nil, "steps-refused1": nil,
        ]
        XCTAssertEqual(Set(reasons.keys), Set(Self.stepsScenarios))
        for (name, reason) in reasons {
            let info = FakeAgents.answerAgent(name, pane: 3)
            var tracker = AgentAnswerTracker()
            tracker.sync(with: info)
            let canAnswer = FakeAgents.canAnswer(name)
            let policy = try XCTUnwrap(tracker.policy(for: info, canAnswer: canAnswer, steps: canAnswer && FakeAgents.answersSteps(name)), name)
            XCTAssertEqual(policy.viewOnly, reason, name)
            XCTAssertEqual(policy.skipOnlyText != nil, name == "steps-skiponly", name)
        }

        // The user's own ask, a step at a time.
        let first = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3).answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertEqual(first.questions, [Self.theme, Self.languages])
        XCTAssertEqual(first.positionText, "Question 1 of 2")
        XCTAssertEqual(first.prompt, "What editor theme do you prefer?")
        XCTAssertEqual(first.options.map(\.title), ["Dark", "Light", "High contrast"])
        XCTAssertEqual(first.options.map(\.canPick), [true, true, true])
        XCTAssertTrue(first.allowsWriteIn)
        XCTAssertTrue(first.allowsSkip)
        XCTAssertFalse(first.submitsAll)
        let second = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3, step: 2).answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertNil(second.viewOnly)
        XCTAssertTrue(second.isMultiSelect)
        XCTAssertTrue(second.allowsSubmit)
        XCTAssertTrue(second.submitsAll)
        XCTAssertFalse(second.allowsWriteIn)
        XCTAssertTrue(second.allowsSkip)
        XCTAssertEqual(second.options.map(\.canPick), [true, true, true, true])
        XCTAssertNil(FakeAgents.answerAgent("steps", pane: 3, step: 0).question?.step)
        XCTAssertEqual(FakeAgents.answerAgent("steps", pane: 3, step: 0).question?.count, 2)
        XCTAssertNil(FakeAgents.answerAgent("steps", pane: 3, answered: true).question)

        let skipOnly = try XCTUnwrap(FakeAgents.answerAgent("steps-skiponly", pane: 3).answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertEqual(skipOnly.stepIndex, 2)
        XCTAssertTrue(skipOnly.optionsReadOnly)
        XCTAssertTrue(skipOnly.canSkip)
        XCTAssertFalse(skipOnly.allowsSubmit)

        // Starts on question 2, to submit (each answer is refused `not_showing`, which offers Open Pane).
        let refused = try XCTUnwrap(FakeAgents.answerAgent("steps-refused", pane: 3).answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertEqual(refused.stepIndex, 2)
        XCTAssertTrue(refused.allowsSubmit)
        XCTAssertTrue(refused.allowsSkip)
        XCTAssertTrue(AgentAnswerFailure(BackendError(code: "not_showing", message: "")).offersOpenPane)
        // The same on question 1, to pick.
        let refused1 = try XCTUnwrap(FakeAgents.answerAgent("steps-refused1", pane: 3).answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertEqual(refused1.stepIndex, 1)
        XCTAssertFalse(refused1.isMultiSelect)
        XCTAssertEqual(refused1.options.map(\.canPick), [true, true, true])
        XCTAssertTrue(refused1.allowsWriteIn)
        XCTAssertTrue(refused1.allowsSkip)

        let notListed = try XCTUnwrap(FakeAgents.answerAgent("steps-notlisted", pane: 3).answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertEqual(notListed.prompt, "")
        XCTAssertEqual(notListed.questions.count, 4)
        XCTAssertEqual(notListed.positionText, "Question 5 of 5")
        XCTAssertEqual(notListed.viewOnlyText, "Question 5 of 5 is in the terminal. Only the first 4 questions can be answered from here.")
    }

    /// Between a press and the next step the panel draws the step as it last took an answer, so nothing that can
    /// be pressed moves: while the answer is on its way with the question taken back, once it went, and while the
    /// page is changing. Another step, a step that never took an answer here, and a step that takes one are drawn
    /// as they are.
    func testThePanelKeepsTheStepItDrewUntilTheNextOne() throws {
        let scope = "machine/3"
        let agent = FakeAgents.answerAgent("steps", pane: 3)
        let first = try XCTUnwrap(agent.answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertNil(first.viewOnly)
        XCTAssertEqual(AgentAnswerPanel.draftKey(first), "fake-question-3#1")
        let kept = try XCTUnwrap(AgentAnswerPanel.KeptStep(first, scope: scope))
        XCTAssertEqual(AgentAnswerPanel.drawn(first, kept: nil, scope: scope), first)
        XCTAssertEqual(AgentAnswerPanel.drawn(first, kept: kept, scope: scope), first)

        let went = try XCTUnwrap(agent.answerPolicy(canAnswer: true, steps: true,
                                                    known: .init(answered: [1], lastAnswered: 1, lastShownIndex: 1)))
        XCTAssertEqual(went.viewOnly, .awaitingNextStep)
        XCTAssertNil(AgentAnswerPanel.KeptStep(went, scope: scope), "a step that takes no answer is never kept")
        XCTAssertEqual(AgentAnswerPanel.drawn(went, kept: kept, scope: scope), first)
        XCTAssertEqual(AgentAnswerPanel.drawn(went, kept: nil, scope: scope), went, "a step never drawn to answer is drawn as it is")

        let takenBack = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3, answered: true)
            .answerPolicy(canAnswer: true, steps: true, known: .init(lastShownIndex: 1, sending: true)))
        XCTAssertEqual(takenBack.viewOnly, .sending)
        XCTAssertNil(AgentAnswerPanel.draftKey(takenBack))
        XCTAssertEqual(AgentAnswerPanel.drawn(takenBack, kept: kept, scope: scope), first)

        let moved = try XCTUnwrap(agent.answerPolicy(canAnswer: true, steps: true, known: .init(lastShownIndex: 1, movedOn: true)))
        XCTAssertEqual(moved.viewOnly, .movedOn)
        XCTAssertEqual(AgentAnswerPanel.drawn(moved, kept: kept, scope: scope), first)

        // Another step: drawn as it is, whether it takes an answer or not.
        let second = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3, step: 2).answerPolicy(canAnswer: true, steps: true, known: .init()))
        XCTAssertEqual(AgentAnswerPanel.drawn(second, kept: kept, scope: scope), second)
        let secondAgain = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3, step: 2)
            .answerPolicy(canAnswer: true, steps: true, known: .init(answered: [2])))
        XCTAssertEqual(secondAgain.viewOnly, .answeredFromHere)
        XCTAssertEqual(AgentAnswerPanel.drawn(secondAgain, kept: kept, scope: scope), secondAgain)
    }

    /// The kept step is one Pane's: another Pane (another `scope`) never draws it, not even while its own question was
    /// taken back (no question id) or is the same made-up step, and another question in the same Pane doesn't either.
    func testAKeptStepIsNeverDrawnForAnotherPane() throws {
        let first = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3).answerPolicy(canAnswer: true, steps: true, known: .init()))
        let kept = try XCTUnwrap(AgentAnswerPanel.KeptStep(first, scope: "machine/3"))
        XCTAssertEqual(kept.questionID, "fake-question-3")
        XCTAssertEqual(kept.stepIndex, 1)

        // Pane 4's question, taken back while an answer of its own is on its way: no id to tell it by.
        let otherTakenBack = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 4, answered: true)
            .answerPolicy(canAnswer: true, steps: true, known: .init(lastShownIndex: 1, sending: true)))
        XCTAssertNil(otherTakenBack.questionID)
        XCTAssertFalse(kept.isShown(by: otherTakenBack, scope: "machine/4"))
        XCTAssertEqual(AgentAnswerPanel.drawn(otherTakenBack, kept: kept, scope: "machine/4"), otherTakenBack)
        // The same in Pane 3 is the step kept.
        XCTAssertTrue(kept.isShown(by: otherTakenBack, scope: "machine/3"))

        // Pane 4 between its own steps.
        let otherWent = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 4).answerPolicy(
            canAnswer: true, steps: true, known: .init(answered: [1], lastAnswered: 1, lastShownIndex: 1)))
        XCTAssertEqual(AgentAnswerPanel.drawn(otherWent, kept: kept, scope: "machine/4"), otherWent)
        // Another machine's Pane 3.
        let sameIDs = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3).answerPolicy(
            canAnswer: true, steps: true, known: .init(answered: [1], lastAnswered: 1, lastShownIndex: 1)))
        XCTAssertEqual(AgentAnswerPanel.drawn(sameIDs, kept: kept, scope: "other-machine/3"), sameIDs)
        // Pane 3's next step.
        let second = try XCTUnwrap(FakeAgents.answerAgent("steps", pane: 3, step: 2).answerPolicy(
            canAnswer: true, steps: true, known: .init(answered: [2])))
        XCTAssertFalse(kept.isShown(by: second, scope: "machine/3"))
    }

    /// Without the feature the multi-select and several-question scenarios stay view-only (the check for
    /// a daemon without `agent.answer.steps`).
    func testMultiAndSeveralKeepStepsOff() {
        XCTAssertFalse(FakeAgents.answersSteps("multi"))
        XCTAssertFalse(FakeAgents.answersSteps("several"))
        XCTAssertNil(FakeAgents.answerAgent("multi", pane: 3).question?.step)
        XCTAssertNil(FakeAgents.answerAgent("several", pane: 3).question?.count)
    }

    // MARK: The Write-in's limit

    func testTheWriteInStopsAtTheLimit() {
        let limit = AgentAnswer.writeInLimit
        XCTAssertEqual(limit, 512)
        let long = String(repeating: "a", count: limit) + "tail"
        XCTAssertEqual(AgentAnswer.clampedWriteIn(long).text, String(repeating: "a", count: limit), "what is over comes off the end")
        let fits = String(repeating: "b", count: limit)
        XCTAssertEqual(AgentAnswer.clampedWriteIn(fits).text, fits)
        XCTAssertEqual(AgentAnswer.clampedWriteIn("short").text, "short")
        // Counted as the daemon counts: Unicode scalars, whole characters kept.
        let flags = String(repeating: "🇸🇪", count: 300)
        let cut = AgentAnswer.clampedWriteIn(flags).text
        XCTAssertEqual(AgentAnswer.writeInLength(cut), limit)
        XCTAssertEqual(cut.count, limit / 2)
    }

    func testTheCountShowsFromFiftyBelowTheLimit() {
        func text(_ count: Int) -> String { String(repeating: "a", count: count) }
        XCTAssertNil(AgentAnswerPanel.writeInCountText(""))
        XCTAssertNil(AgentAnswerPanel.writeInCountText(text(461)))
        XCTAssertEqual(AgentAnswerPanel.writeInCountText(text(462)), "462/512")
        XCTAssertEqual(AgentAnswerPanel.writeInCountText(text(511)), "511/512")
        XCTAssertEqual(AgentAnswerPanel.writeInCountText(text(512)), "512/512")
    }

    // MARK: The panel's rules

    func testOpenPaneIsOfferedWhereTheTerminalAnswers() {
        func policy(_ reason: AgentAnswerPolicy.ViewOnlyReason?, optionsReadOnly: Bool = false) -> AgentAnswerPolicy {
            var policy = AgentAnswerPolicy(questionID: "q-1", prompt: "Which?", questions: [Self.ask()], options: [],
                                           allowsWriteIn: false, allowsSkip: false, viewOnly: reason, unlistedOptions: 0)
            policy.optionsReadOnly = optionsReadOnly
            return policy
        }
        let ours: [AgentAnswerPolicy.ViewOnlyReason?] = [nil, .answered, .sending, .awaitingNextStep, .movedOn]
        for reason in ours {
            XCTAssertFalse(AgentAnswerPanel.answersInTerminal(policy(reason)), "\(String(describing: reason))")
        }
        let terminals: [AgentAnswerPolicy.ViewOnlyReason] = [.daemonTooOld, .notOffered, .multiSelect, .severalQuestions, .notAnswerable,
                                                             .pageNotShowing, .answeredFromHere, .notListed]
        for reason in terminals {
            XCTAssertTrue(AgentAnswerPanel.answersInTerminal(policy(reason)), "\(reason)")
        }
        // A step that takes only Skip: its options are the terminal's.
        XCTAssertTrue(AgentAnswerPanel.answersInTerminal(policy(nil, optionsReadOnly: true)))
        // And beside a refusal that sends the user there.
        XCTAssertTrue(AgentAnswerFailure.changed.offersOpenPane)
        XCTAssertTrue(AgentAnswerFailure.notShowing.offersOpenPane)
        XCTAssertTrue(AgentAnswerFailure.unsupported.offersOpenPane)
        XCTAssertFalse(AgentAnswerFailure.busy.offersOpenPane)
    }

    func testAnOptionIsSpokenWithItsTag() throws {
        let policy = try XCTUnwrap(Self.agy().answerPolicy(canAnswer: true))
        XCTAssertEqual(policy.options.map { AgentAnswerOptionLabel.spoken($0) }, ["SQLite, Recommended", "PostgreSQL", "Plain JSON files"])
    }

    /// The bar's limit is worked out anew when the room the terminal gives changes (the height shared, or the
    /// terminal's font, which sets `least` and `keep`), and not when only the bar's own height does (Resolve, a note).
    func testTheBarsRoomIsWorkedOutAnewForTheTerminalsFont() {
        let line = { (size: CGFloat) in UIFont.monospacedSystemFont(ofSize: size, weight: .regular).lineHeight }
        func room(shared: CGFloat = 600, font: CGFloat = 13, bar: CGFloat = 0, compact: Bool = false) -> AnswerBarRoom {
            var room = AnswerBarRoom(shared: shared, least: ceil(line(font) * 2) + 8,
                                     page: ceil(line(font) * AnswerBarRoom.pageLines) + 8, compactHeight: compact)
            room.bar = bar
            return room
        }
        XCTAssertFalse(AnswerBarRoom.worksOutAnew(from: room(), to: room()))
        XCTAssertFalse(AnswerBarRoom.worksOutAnew(from: room(bar: 200), to: room(bar: 260)), "the bar's own height")
        XCTAssertTrue(AnswerBarRoom.worksOutAnew(from: room(), to: room(shared: 400)), "the height shared")
        XCTAssertTrue(AnswerBarRoom.worksOutAnew(from: room(font: 13), to: room(font: 20)), "a larger terminal font")
        XCTAssertTrue(AnswerBarRoom.worksOutAnew(from: room(font: 13, compact: true), to: room(font: 10, compact: true)),
                      "a smaller terminal font, held sideways")
        XCTAssertTrue(AnswerBarRoom.worksOutAnew(from: nil, to: room()), "the first room")
        XCTAssertTrue(AnswerBarRoom.worksOutAnew(from: room(), to: nil), "no room any more")
    }
}
