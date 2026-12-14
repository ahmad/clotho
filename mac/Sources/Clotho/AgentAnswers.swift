import AppKit
import ClothoKit

// Answering the question an Antigravity agent's picker shows (`agent.answer`, clothod 0.1.40).
//
// The app keeps one `AgentAnswerTracker` per Pane, so every surface that shows the question (the menu
// bar's Needs you card, the Pane's answer bar, the Overview's Quick Look) agrees on whether an answer
// is on its way, how the last one failed, and whether the question was already answered from here.
// One press is one `agent.answer`: nothing here sends twice and nothing retries.

/// The app's answer state, by Pane. Surfaces draw from `policy`, `isSending` and `failure`, and send
/// through `AppDelegate.answerQuestion`.
@MainActor
final class AgentAnswerCenter {
    private var trackers: [PaneKey: AgentAnswerTracker] = [:]

    /// Something a surface draws from changed for this Pane (an answer began, went or was refused).
    var onChange: ((PaneKey) -> Void)?

    /// How `info`'s picker question may be answered right now; nil unless it holds one. `canAnswer`:
    /// the Pane's daemon has `agent.answer` and this surface may send to it. Brings the Pane's tracker
    /// up to date with `info` first, so an answered mark or a failure about another question is gone.
    /// With everything the tracker knows: an answer on its way reads as that even when the daemon's
    /// event took the `question` back before its reply, and a way the daemon refused takes no press.
    func policy(for info: AgentInfo, machine: MachineKey, pane: PaneID, canAnswer: Bool) -> AgentAnswerPolicy? {
        let key = PaneKey(machine: machine, pane: pane)
        sync(key, with: info)
        return (trackers[key] ?? AgentAnswerTracker()).policy(for: info, canAnswer: canAnswer)
    }

    /// How the last answer for this Pane's question failed, until the question changes or another begins.
    func failure(for key: PaneKey) -> AgentAnswerFailure? { trackers[key]?.failure }

    /// Whether an answer for this Pane is on its way.
    func isSending(for key: PaneKey) -> Bool { trackers[key]?.isSending ?? false }

    /// Brings the Pane's tracker up to date with its agent (nil when it is gone). A Pane that asks
    /// nothing and has nothing on its way keeps no tracker.
    func sync(_ key: PaneKey, with info: AgentInfo?) {
        guard var tracker = trackers[key] else { return }
        tracker.sync(with: info)
        if info?.holdsPickerQuestion != true, !tracker.isSending {
            trackers[key] = nil
        } else {
            trackers[key] = tracker
        }
    }

    /// Whether `answer` for `question` may go now (`AgentAnswerTracker.begin`). True marks it as on its way.
    func begin(_ key: PaneKey, question: String, _ answer: AgentAnswer) -> Bool {
        var tracker = trackers[key] ?? AgentAnswerTracker()
        let begun = tracker.begin(questionID: question, answer)
        if begun { trackers[key] = tracker }
        return begun
    }

    /// How the answer begun for `question` ended; `questions` are the agent's when it was sent.
    func finish(_ key: PaneKey, question: String, error: Error?, questions: [AskQuestion]) {
        trackers[key]?.finish(questionID: question, error: error, questions: questions)
    }
}

extension AppDelegate {
    /// Answers the question the Pane's Antigravity agent shows in its picker, without switching to the
    /// Pane: one `agent.answer` for one press. Nothing goes unless the machine's daemon has
    /// `agent.answer` (hello's features, never its version) and the Pane's tracker allows it: not while
    /// an answer is on its way, not for a question already answered from here, not after `stale` for
    /// the same question, and not a way the daemon refused for it with `unsupported`. A refusal is
    /// kept for the surfaces to show (`agentAnswers.failure`) and is never retried: after any other
    /// refusal the user may press again, and that press is a new send.
    func answerQuestion(machine: MachineKey, pane: PaneID, question: String, _ answer: AgentAnswer) {
        let what = "answer to \(machine)/\(pane) question \(question)"
        guard let session = connections[machine], canAnswerQuestions(on: machine) else {
            return log("\(what): this clothod can't answer an agent's question")
        }
        let key = PaneKey(machine: machine, pane: pane)
        let info = session.store.state.pane(pane)?.agent
        agentAnswers.sync(key, with: info)
        guard agentAnswers.begin(key, question: question, answer) else {
            return log("\(what): not sent (one is on its way, or this question was answered or this way refused)")
        }
        let backend = session.store.backend
        let questions = info?.questions ?? []
        log("\(what): \(Self.answerLogText(answer))")
        Task { @MainActor [weak self] in
            // After the press returns: the surfaces show the answer as on its way.
            self?.agentAnswers.onChange?(key)
            var failure: Error?
            do {
                try await backend.answer(pane: pane, question: question, answer)
            } catch {
                failure = error
                log("\(what) failed: \(error.localizedDescription)")
            }
            guard let self else { return }
            self.agentAnswers.finish(key, question: question, error: failure, questions: questions)
            // The Pane may have closed or moved on meanwhile: its tracker goes with the question.
            self.agentAnswers.sync(key, with: self.connections[machine]?.store.state.pane(pane)?.agent)
            self.agentAnswers.onChange?(key)
        }
    }

    /// An answer for the log: a Write-in as its length, never its text.
    static func answerLogText(_ answer: AgentAnswer) -> String {
        switch answer {
        case .option(let index): return "option \(index)"
        case .text(let text): return "write-in (\(text.count) chars)"
        case .skip: return "skip"
        }
    }
}

extension AppDelegate {
    /// Whether `agent.answer` can go to this machine now: its daemon said so in this connection's hello
    /// (never a remembered feature list, and never its version). What `answerQuestion` itself requires,
    /// so a surface shows a button only where a press can send.
    func canAnswerQuestions(on machine: MachineKey) -> Bool {
        connections[machine]?.store.hello?.features.contains(.agentAnswer) == true
    }

    /// `chrome` with what the Pane's answer bar draws: how its agent's picker question may be answered,
    /// whether an answer is on its way, and how the last one was refused. Unchanged for any other agent.
    func withAnswer(_ chrome: PaneChrome, machine: MachineKey, pane: PaneID) -> PaneChrome {
        guard let agent = chrome.agent, agent.holdsPickerQuestion else { return chrome }
        var chrome = chrome
        let key = PaneKey(machine: machine, pane: pane)
        chrome.answerPolicy = agentAnswers.policy(for: agent, machine: machine, pane: pane,
                                                  canAnswer: canAnswerQuestions(on: machine))
        chrome.answerSending = agentAnswers.isSending(for: key)
        chrome.answerFailure = agentAnswers.failure(for: key)
        return chrome
    }
}
