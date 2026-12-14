import ClothoKit
import XCTest
@testable import Clotho

/// Answering an Antigravity agent's picker question from the phone (`agent.answer`, clothod 0.1.40),
/// without a daemon: the per-Pane answer state every surface draws from (`AgentAnswerCenter`, with a
/// send that the test holds, refuses or lets through), the made-up scenarios of `-FakeAgentAnswer`,
/// and the Write-in's limit.
@MainActor
final class AgentAnswerTests: XCTestCase {
    // MARK: Helpers

    private typealias Sent = (pane: PaneID, question: String, answer: AgentAnswer)

    /// Every send the center made, in order.
    private var sent: [Sent] = []
    /// The Panes' agents, as the center's `agent` closure reads them.
    private var agents: [PaneID: AgentInfo] = [:]
    private var canAnswer = true
    /// The error every send throws; nil lets it through.
    private var refusal: BackendError?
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

    private func makeCenter() -> AgentAnswerCenter {
        AgentAnswerCenter(
            send: { [unowned self] pane, question, answer in
                self.sent.append((pane, question, answer))
                if self.takesQuestion { self.agents[pane]?.question = nil }
                if self.holds { await withCheckedContinuation { self.held = $0 } }
                if let refusal = self.refusal { throw refusal }
            },
            agent: { [unowned self] in self.agents[$0] },
            canAnswer: { [unowned self] in self.canAnswer }
        )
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
        for name in ["options", "slow", "refuse-stale", "refuse-not_showing", "refuse-unsupported", "refuse-busy"] {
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
            XCTAssertTrue(AgentAnswerPanel.answersInTerminal(policy.viewOnly), name)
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
        XCTAssertFalse(AgentAnswerPanel.answersInTerminal(nil))
        XCTAssertFalse(AgentAnswerPanel.answersInTerminal(.answered))
        XCTAssertFalse(AgentAnswerPanel.answersInTerminal(.sending))
        for reason in [AgentAnswerPolicy.ViewOnlyReason.daemonTooOld, .notOffered, .multiSelect, .severalQuestions, .notAnswerable] {
            XCTAssertTrue(AgentAnswerPanel.answersInTerminal(reason))
        }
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
}
