import ClothoKit
import Foundation

// Answering the question an Antigravity agent's picker shows (`agent.answer`, clothod 0.1.40).
//
// Each machine keeps one `AgentAnswerTracker` per Pane, so every surface that shows the question (the
// Pane's bar, the Briefing, the Agents card, the triage deck) agrees on whether an answer is on its
// way, how the last one failed, and whether the question was already answered from here.
// One press is one `agent.answer`: nothing here sends twice and nothing retries.

/// One machine's answer state, by Pane. Surfaces draw from `policy`, `isSending` and `failure`, and send
/// through `answer`. The iOS twin of the Mac's `AgentAnswerCenter`, with one difference: `policy` only
/// reads (a SwiftUI body calls it), and the trackers are brought up to date when the agent changes
/// (`sync`, from `MachineConnection`).
@MainActor
final class AgentAnswerCenter: ObservableObject {
    /// What is known about each Pane's question. A Pane that asks nothing and has nothing on its way
    /// keeps no tracker.
    @Published private(set) var trackers: [PaneID: AgentAnswerTracker] = [:]

    private let send: @MainActor (PaneID, String, AgentAnswer) async throws -> Void
    private let agent: @MainActor (PaneID) -> AgentInfo?
    private let canAnswer: @MainActor () -> Bool

    /// `send`: one `agent.answer` (pane, the agent's `question.id`, the answer). `agent`: the Pane's
    /// agent now, nil when it is gone. `canAnswer`: the machine's daemon has `agent.answer` and is
    /// connected, so a press can send.
    init(send: @escaping @MainActor (PaneID, String, AgentAnswer) async throws -> Void,
         agent: @escaping @MainActor (PaneID) -> AgentInfo?,
         canAnswer: @escaping @MainActor () -> Bool) {
        self.send = send
        self.agent = agent
        self.canAnswer = canAnswer
    }

    /// How `info`'s picker question may be answered right now; nil unless it holds one. With everything
    /// the Pane's tracker knows: an answer on its way reads as that even when the daemon's event took
    /// the `question` back before its reply, and a way the daemon refused takes no press. Changes nothing.
    func policy(for info: AgentInfo, pane: PaneID) -> AgentAnswerPolicy? {
        (trackers[pane] ?? AgentAnswerTracker()).policy(for: info, canAnswer: canAnswer())
    }

    /// How the last answer for this Pane's question failed, until the question changes or another begins.
    func failure(for pane: PaneID) -> AgentAnswerFailure? { trackers[pane]?.failure }

    /// Whether an answer for this Pane is on its way.
    func isSending(_ pane: PaneID) -> Bool { trackers[pane]?.isSending ?? false }

    /// Brings the Pane's tracker up to date with its agent (nil when it is gone): an answered mark or a
    /// failure about another question is forgotten, and the tracker goes once the agent no longer holds
    /// a picker question and nothing is on its way. Publishes only when something changed.
    func sync(_ pane: PaneID, with info: AgentInfo?) {
        guard var tracker = trackers[pane] else { return }
        tracker.sync(with: info)
        if info?.holdsPickerQuestion != true, !tracker.isSending {
            trackers[pane] = nil
        } else if trackers[pane] != tracker {
            trackers[pane] = tracker
        }
    }

    /// How one press ended.
    enum Outcome: Equatable {
        /// The daemon took the answer.
        case sent
        /// The daemon refused it (or it never arrived); also kept as the Pane's `failure`.
        case refused(AgentAnswerFailure)
        /// Nothing was sent: the daemon can't take answers, or the Pane's tracker didn't allow this one.
        case notSent
    }

    /// Answers the question the Pane's agent shows in its picker: one `agent.answer` for one press.
    /// Nothing goes unless the daemon can take it (`canAnswer`) and the Pane's tracker allows it: not
    /// while an answer is on its way, not for a question already answered from here, not after `stale`
    /// for the same question, and not a way the daemon refused for it with `unsupported`. A refusal is
    /// kept for the surfaces to show (`failure`) and is never retried: after any other refusal the user
    /// may press again, and that press is a new send. Returns once the answer went or was refused.
    @discardableResult
    func answer(pane: PaneID, question: String, _ answer: AgentAnswer) async -> Outcome {
        let what = "answer to pane \(pane) question \(question)"
        guard canAnswer() else {
            log("\(what): this clothod can't answer an agent's question")
            return .notSent
        }
        let info = agent(pane)
        sync(pane, with: info)
        var tracker = trackers[pane] ?? AgentAnswerTracker()
        guard tracker.begin(questionID: question, answer) else {
            log("\(what): not sent (one is on its way, or this question was answered or this way refused)")
            return .notSent
        }
        trackers[pane] = tracker
        let questions = info?.questions ?? []
        log("\(what): \(Self.logText(answer))")
        var failure: Error?
        do {
            try await send(pane, question, answer)
        } catch {
            failure = error
            log("\(what) failed: \(error.localizedDescription)")
        }
        trackers[pane]?.finish(questionID: question, error: failure, questions: questions)
        // The Pane may have closed or moved on meanwhile: its tracker goes with the question.
        sync(pane, with: agent(pane))
        return failure.map { .refused(AgentAnswerFailure($0)) } ?? .sent
    }

    /// An answer for the log: a Write-in as its length, never its text.
    static func logText(_ answer: AgentAnswer) -> String {
        switch answer {
        case .option(let index): return "option \(index)"
        case .text(let text): return "write-in (\(text.count) chars)"
        case .skip: return "skip"
        }
    }
}
