import AppKit
import ClothoKit

// Answering the question an Antigravity agent's picker shows (`agent.answer`, clothod 0.1.40; a step at a
// time with `agent.answer.steps`, clothod 0.1.41).
//
// The app keeps one `AgentAnswerTracker` per Pane, so every surface that shows the question (the menu
// bar's Needs you card, the Pane's answer bar, the Overview's Quick Look) agrees on whether an answer
// is on its way, how the last one failed, and whether the question (or the step) was already answered
// from here. One press is one `agent.answer`. The only second send is the one retry after `busy`, with
// `agent.answer.steps`, for the same step: the daemon was still waiting for the screen to catch up.

/// The app's answer state, by Pane. Surfaces draw from `policy`, `isSending` and `failure`, and send
/// through `AppDelegate.answerQuestion`.
@MainActor
final class AgentAnswerCenter {
    /// How long an answer refused with `busy` waits before its one retry (with `agent.answer.steps`).
    static var busyRetryDelay: TimeInterval = 0.5

    private var trackers: [PaneKey: AgentAnswerTracker] = [:]

    /// Something a surface draws from changed for this Pane (an answer began, went or was refused).
    var onChange: ((PaneKey) -> Void)?

    /// How `info`'s picker question may be answered right now; nil unless it holds one. `canAnswer`:
    /// the Pane's daemon has `agent.answer` and this surface may send to it. Brings the Pane's tracker
    /// up to date with `info` first, so an answered mark or a failure about another question is gone.
    /// With everything the tracker knows: an answer on its way reads as that even when the daemon's
    /// event took the `question` back before its reply, and a way the daemon refused takes no press.
    /// `steps`: the daemon has `agent.answer.steps`, so the question is answered a step at a time;
    /// without it the policy is 1.0.31's.
    func policy(for info: AgentInfo, machine: MachineKey, pane: PaneID, canAnswer: Bool, steps: Bool) -> AgentAnswerPolicy? {
        let key = PaneKey(machine: machine, pane: pane)
        sync(key, with: info)
        return (trackers[key] ?? AgentAnswerTracker()).policy(for: info, canAnswer: canAnswer, steps: steps)
    }

    /// How the last answer for this Pane's question failed, until the question changes or another begins.
    func failure(for key: PaneKey) -> AgentAnswerFailure? { trackers[key]?.failure }

    /// Whether an answer for this Pane is on its way.
    func isSending(for key: PaneKey) -> Bool { trackers[key]?.isSending ?? false }

    /// Brings the Pane's tracker up to date with its agent (nil when it is gone). A Pane whose agent asks
    /// with its picker keeps one from the first sight of the question on (with `agent.answer.steps`,
    /// which question showed last is part of what is drawn, and a `stale` answer is judged against the
    /// `question` it was sent for). A Pane that asks nothing and has nothing on its way keeps none.
    func sync(_ key: PaneKey, with info: AgentInfo?) {
        guard var tracker = trackers[key] ?? (info?.holdsPickerQuestion == true ? AgentAnswerTracker() : nil) else { return }
        tracker.sync(with: info)
        if info?.holdsPickerQuestion != true, !tracker.isSending {
            trackers[key] = nil
        } else {
            trackers[key] = tracker
        }
    }

    /// Whether `answer` for `target` may go now (`AgentAnswerTracker.begin`). True marks it as on its way.
    func begin(_ key: PaneKey, target: AgentAnswerTarget, _ answer: AgentAnswer) -> Bool {
        var tracker = trackers[key] ?? AgentAnswerTracker()
        let begun = tracker.begin(target, answer)
        if begun { trackers[key] = tracker }
        return begun
    }

    /// How the answer begun for `target` ended; `questions` are the agent's when it was sent.
    func finish(_ key: PaneKey, target: AgentAnswerTarget, error: Error?, questions: [AskQuestion]) {
        trackers[key]?.finish(target, error: error, questions: questions)
    }
}

extension AppDelegate {
    /// Answers the question the Pane's Antigravity agent shows in its picker, without switching to the
    /// Pane: one `agent.answer` for one press. Nothing goes unless the machine's daemon has
    /// `agent.answer` (hello's features, never its version) and the Pane's tracker allows it: not while
    /// an answer is on its way, not for a question (or step) already answered from here, not after
    /// `stale` for the same question, and not a way the daemon refused for it with `unsupported`. A
    /// refusal is kept for the surfaces to show (`agentAnswers.failure`). After any refusal the user may
    /// press again, and that press is a new send.
    ///
    /// With `agent.answer.steps` the answer is for `target`'s step, and `index` always goes (a target
    /// without one sends nothing). A `busy` refusal there is sent once more after
    /// `AgentAnswerCenter.busyRetryDelay`, unless the agent moved on meanwhile; the answer stays on its
    /// way through the wait. Without the feature it is 1.0.31's send: no `index`, and no retry.
    func answerQuestion(machine: MachineKey, pane: PaneID, target: AgentAnswerTarget, _ answer: AgentAnswer) {
        let what = "answer to \(machine)/\(pane) question \(target.questionID)" + (target.index.map { " step \($0)" } ?? "")
        guard let session = connections[machine], canAnswerQuestions(on: machine) else {
            return log("\(what): this clothod can't answer an agent's question")
        }
        let steps = canAnswerSteps(on: machine)
        if steps, target.index == nil {
            return log("\(what): not sent (this clothod answers a step at a time, and no step was given)")
        }
        // Without steps the daemon takes no `index`: the question as a whole, as 1.0.31 sends it.
        let sent = steps ? target : AgentAnswerTarget(questionID: target.questionID, index: nil)
        let key = PaneKey(machine: machine, pane: pane)
        let info = session.store.state.pane(pane)?.agent
        agentAnswers.sync(key, with: info)
        guard agentAnswers.begin(key, target: sent, answer) else {
            return log("\(what): not sent (one is on its way, or this question was answered or this way refused)")
        }
        let backend = session.store.backend
        let questions = info?.questions ?? []
        let retryDelay = AgentAnswerCenter.busyRetryDelay
        log("\(what): \(Self.answerLogText(answer))")
        Task { @MainActor [weak self] in
            // After the press returns: the surfaces show the answer as on its way.
            self?.agentAnswers.onChange?(key)
            var failure: Error?
            do {
                try await backend.answer(pane: pane, target: sent, answer, retryingBusy: steps, retryDelay: retryDelay,
                                         shouldRetry: { @MainActor [weak self] in
                    // The same step is still the one asked: a retry can't land on another.
                    let agent = self?.connections[machine]?.store.state.pane(pane)?.agent
                    let retry = AppDelegate.stillAsks(agent?.question, target: sent)
                    log("\(what): busy; " + (retry ? "sending once more" : "not sent again, the question moved on"))
                    return retry
                })
            } catch {
                failure = error
                log("\(what) failed: \(error.localizedDescription)")
            }
            guard let self else { return }
            self.agentAnswers.finish(key, target: sent, error: failure, questions: questions)
            // The Pane may have closed or moved on meanwhile: its tracker goes with the question.
            self.agentAnswers.sync(key, with: self.connections[machine]?.store.state.pane(pane)?.agent)
            self.agentAnswers.onChange?(key)
        }
    }

    /// Whether the agent's `question` is still the one `target` answers, for the retry after `busy`: not
    /// once it has another id, or a `step` with another index.
    static func stillAsks(_ question: AgentQuestion?, target: AgentAnswerTarget) -> Bool {
        guard let question else { return true }
        if question.id != target.questionID { return false }
        if let step = question.step, step.index != target.index { return false }
        return true
    }

    /// An answer for the log: a Write-in as its length and ticked options as their count, never the text.
    static func answerLogText(_ answer: AgentAnswer) -> String {
        switch answer {
        case .option(let index): return "option \(index)"
        case .options(let indices): return "options (\(indices.count))"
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

    /// Whether this machine's daemon answers a picker question a step at a time (`agent.answer.steps`,
    /// clothod 0.1.41): its hello in this connection says so. Without it every surface is as in 1.0.31.
    func canAnswerSteps(on machine: MachineKey) -> Bool {
        connections[machine]?.store.hello?.features.contains(.agentAnswerSteps) == true
    }

    /// `chrome` with what the Pane's answer bar draws: how its agent's picker question may be answered,
    /// whether an answer is on its way, and how the last one was refused. Unchanged for any other agent.
    func withAnswer(_ chrome: PaneChrome, machine: MachineKey, pane: PaneID) -> PaneChrome {
        guard let agent = chrome.agent, agent.holdsPickerQuestion else { return chrome }
        var chrome = chrome
        let key = PaneKey(machine: machine, pane: pane)
        chrome.answerPolicy = agentAnswers.policy(for: agent, machine: machine, pane: pane,
                                                  canAnswer: canAnswerQuestions(on: machine),
                                                  steps: canAnswerSteps(on: machine))
        chrome.answerSending = agentAnswers.isSending(for: key)
        chrome.answerFailure = agentAnswers.failure(for: key)
        return chrome
    }
}

extension AgentAnswerPolicy {
    /// What a press on this question's controls answers: its step with `agent.answer.steps`, the
    /// question as a whole (no index) without it; nil without `question`.
    var answerTarget: AgentAnswerTarget? {
        target ?? questionID.map { AgentAnswerTarget(questionID: $0, index: nil) }
    }
}
