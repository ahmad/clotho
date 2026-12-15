import ClothoKit
import Foundation

// Answering the question an Antigravity agent's picker shows (`agent.answer`, clothod 0.1.40; a step at a
// time with `agent.answer.steps`, clothod 0.1.41).
//
// Each machine keeps one `AgentAnswerTracker` per Pane, so every surface that shows the question (the
// Pane's bar, the Briefing, the Agents card, the triage deck) agrees on whether an answer is on its
// way, how the last one failed, and whether the question (or the step) was already answered from here.
// One press is one `agent.answer`. The only second send is the one retry after `busy`, with
// `agent.answer.steps`, for the same step: the daemon was still waiting for the screen to catch up.

/// One machine's answer state, by Pane. Surfaces draw from `policy`, `isSending` and `failure`, and send
/// through `answer`. The iOS twin of the Mac's `AgentAnswerCenter`, with two differences: `policy` only
/// reads (a SwiftUI body calls it), and the trackers are brought up to date when the agent changes
/// (`sync`, from `MachineConnection`); and the retry after `busy` is here, around the one-send closure,
/// where the Mac's goes through ClothoKit's `SessionBackend.answer(pane:target:_:retryingBusy:)`.
@MainActor
final class AgentAnswerCenter: ObservableObject {
    /// How long an answer refused with `busy` waits before its one retry (with `agent.answer.steps`).
    /// Tests set it to 0.
    static var busyRetryDelay: TimeInterval = AgentAnswer.busyRetryDelay

    /// What is known about each Pane's question. A Pane whose agent asks with its picker keeps one from
    /// the first sight of the question; a Pane that asks nothing and has nothing on its way keeps none.
    @Published private(set) var trackers: [PaneID: AgentAnswerTracker] = [:]

    private let send: @MainActor (PaneID, AgentAnswerTarget, AgentAnswer) async throws -> Void
    private let agent: @MainActor (PaneID) -> AgentInfo?
    private let canAnswer: @MainActor () -> Bool
    private let steps: @MainActor () -> Bool

    /// `send`: one `agent.answer` (pane, the question and the step it answers, the answer). `agent`: the
    /// Pane's agent now, nil when it is gone. `canAnswer`: the machine's daemon has `agent.answer` and is
    /// connected, so a press can send. `steps`: its daemon also has `agent.answer.steps`, so a question
    /// is answered a step at a time; without it everything is as in 0.1.40.
    init(send: @escaping @MainActor (PaneID, AgentAnswerTarget, AgentAnswer) async throws -> Void,
         agent: @escaping @MainActor (PaneID) -> AgentInfo?,
         canAnswer: @escaping @MainActor () -> Bool,
         steps: @escaping @MainActor () -> Bool) {
        self.send = send
        self.agent = agent
        self.canAnswer = canAnswer
        self.steps = steps
    }

    /// How `info`'s picker question may be answered right now; nil unless it holds one. With everything
    /// the Pane's tracker knows: an answer on its way reads as that even when the daemon's event took
    /// the `question` back before its reply, a way the daemon refused takes no press, and (with steps)
    /// which question showed last. Changes nothing.
    func policy(for info: AgentInfo, pane: PaneID) -> AgentAnswerPolicy? {
        (trackers[pane] ?? AgentAnswerTracker()).policy(for: info, canAnswer: canAnswer(), steps: steps())
    }

    /// How the last answer for this Pane's question failed, until the question changes or another begins.
    func failure(for pane: PaneID) -> AgentAnswerFailure? { trackers[pane]?.failure }

    /// Whether an answer for this Pane is on its way.
    func isSending(_ pane: PaneID) -> Bool { trackers[pane]?.isSending ?? false }

    /// Brings the Pane's tracker up to date with its agent (nil when it is gone): an answered mark or a
    /// failure about another question is forgotten, and the tracker goes once the agent no longer holds
    /// a picker question and nothing is on its way. A Pane whose agent asks with its picker gets one from
    /// the first sight of the question (with `agent.answer.steps`, which question showed last is part of
    /// what is drawn, and a `stale` answer is judged against the `question` it was sent for). Publishes
    /// only when something changed.
    func sync(_ pane: PaneID, with info: AgentInfo?) {
        let existing = trackers[pane]
        guard var tracker = existing ?? (info?.holdsPickerQuestion == true ? AgentAnswerTracker() : nil) else { return }
        tracker.sync(with: info)
        if info?.holdsPickerQuestion != true, !tracker.isSending {
            if existing != nil { trackers[pane] = nil }
        } else if existing != tracker {
            trackers[pane] = tracker
        }
    }

    /// How one press ended.
    enum Outcome: Equatable {
        /// The daemon took the answer.
        case sent
        /// The daemon refused it (or it never arrived). Kept as the Pane's `failure`, except `stale` for a
        /// step, which only means the page moved on (`AgentAnswerPolicy.ViewOnlyReason.movedOn`).
        case refused(AgentAnswerFailure)
        /// Nothing was sent: the daemon can't take answers, or the Pane's tracker didn't allow this one.
        case notSent
    }

    /// Answers the question the Pane's agent shows in its picker: one `agent.answer` for one press.
    /// Nothing goes unless the daemon can take it (`canAnswer`) and the Pane's tracker allows it: not
    /// while an answer is on its way, not for a question (or step) already answered from here, not after
    /// `stale` for the same question, not while the page has moved on, and not a way the daemon refused
    /// for it with `unsupported`. A refusal is kept for the surfaces to show (`failure`); after it the
    /// user may press again, and that press is a new send. Returns once the answer went or was refused.
    ///
    /// With `agent.answer.steps` the answer is for `target`'s step, and its `index` always goes (a target
    /// without one sends nothing). A `busy` refusal there is sent once more after `busyRetryDelay`,
    /// unless the agent moved on meanwhile (`stillAsks`); the answer stays on its way through the wait.
    /// Without the feature it is 0.1.40's send: no `index`, and no retry.
    @discardableResult
    func answer(pane: PaneID, target: AgentAnswerTarget, _ answer: AgentAnswer) async -> Outcome {
        let what = "answer to pane \(pane) question \(target.questionID)" + (target.index.map { " step \($0)" } ?? "")
        guard canAnswer() else {
            log("\(what): this clothod can't answer an agent's question")
            return .notSent
        }
        let steps = self.steps()
        if steps, target.index == nil {
            log("\(what): not sent (this clothod answers a step at a time, and no step was given)")
            return .notSent
        }
        // Without steps the daemon takes no `index`: the question as a whole, as 0.1.40 sends it.
        let sent = steps ? target : AgentAnswerTarget(questionID: target.questionID, index: nil)
        let info = agent(pane)
        sync(pane, with: info)
        var tracker = trackers[pane] ?? AgentAnswerTracker()
        guard tracker.begin(sent, answer) else {
            log("\(what): not sent (one is on its way, or this question was answered or this way refused)")
            return .notSent
        }
        trackers[pane] = tracker
        let questions = info?.questions ?? []
        log("\(what): \(Self.logText(answer))")

        func attempt() async -> Error? {
            do {
                try await send(pane, sent, answer)
                return nil
            } catch {
                return error
            }
        }
        var failure = await attempt()
        if steps, let busy = failure as? BackendError, busy.code == "busy" {
            let delay = Self.busyRetryDelay
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            // The same step is still the one asked: a retry can't land on another.
            let retry = !Task.isCancelled && Self.stillAsks(agent(pane)?.question, target: sent)
            log("\(what): busy; " + (retry ? "sending once more" : "not sent again, the question moved on"))
            if retry { failure = await attempt() }
        }
        if let failure { log("\(what) failed: \(failure.localizedDescription)") }
        trackers[pane]?.finish(sent, error: failure, questions: questions)
        // The Pane may have closed or moved on meanwhile: its tracker goes with the question.
        sync(pane, with: agent(pane))
        return failure.map { .refused(AgentAnswerFailure($0)) } ?? .sent
    }

    /// 0.1.40's answer to the question as a whole (no step): `answer(pane:target:_:)` with a nil index.
    /// With `agent.answer.steps` that sends nothing.
    @discardableResult
    func answer(pane: PaneID, question: String, _ answer: AgentAnswer) async -> Outcome {
        await self.answer(pane: pane, target: AgentAnswerTarget(questionID: question, index: nil), answer)
    }

    /// Whether the agent's `question` is still the one `target` answers, for the retry after `busy`: not
    /// once it has another id, or a `step` with another index. No `question` (the daemon took it back) or
    /// no `step` still is.
    static func stillAsks(_ question: AgentQuestion?, target: AgentAnswerTarget) -> Bool {
        guard let question else { return true }
        if question.id != target.questionID { return false }
        if let step = question.step, step.index != target.index { return false }
        return true
    }

    /// An answer for the log: a Write-in as its length and ticked options as their count, never the text.
    static func logText(_ answer: AgentAnswer) -> String {
        switch answer {
        case .option(let index): return "option \(index)"
        case .options(let indices): return "options (\(indices.count))"
        case .text(let text): return "write-in (\(text.count) chars)"
        case .skip: return "skip"
        }
    }
}

extension AgentAnswerPolicy {
    /// What a press on this question's controls answers: its step with `agent.answer.steps`, the
    /// question as a whole (no index) without it; nil without `question`.
    var answerTarget: AgentAnswerTarget? {
        target ?? questionID.map { AgentAnswerTarget(questionID: $0, index: nil) }
    }
}
