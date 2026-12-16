import ClothoKit
import Foundation
import SwiftUI
@preconcurrency import UserNotifications

/// One coding agent on one machine, for the Agents list. Keyed by (machine, pane), since pane ids are
/// only unique per daemon.
struct AgentRow: Identifiable, Hashable {
    let machineID: UUID
    let machineName: String
    let pane: PaneID
    let tab: TabID
    let workspace: String
    let title: String
    let info: AgentInfo
    /// How much changed in the pane's work tree, when the machine counts it (feature `git.changes`); the
    /// caption shows it.
    var changes: PaneGit.Changes? = nil
    /// How far the pane's program says it is (feature `pane.progress`), only from a machine that is connected
    /// now (`AgentRow.progress(of:features:live:)`): a thin bar under the caption. Only drawn and spoken on the
    /// row: no alert, banner, badge or widget entry reads it, and it has no part in the order.
    var progress: PaneProgress? = nil
    /// Effective alert tier resolved via `AlertCoordinator.effectiveTier` (machine/workspace/pane policy).
    var tier: AlertTier = .passive
    /// Per-pane notification mode override (`alerts.v2`).
    var notifyMode: NotifyMode? = nil
    /// One-shot "Watch until done" flag on this pane (`alerts.v2`).
    var watchOnce: Bool = false
    /// Snooze deadline on this pane (`alerts.v2`).
    var snoozeUntil: Double? = nil

    var id: String { "\(machineID.uuidString)/\(pane)" }
    var alertKey: AlertPaneKey { AlertPaneKey(machine: machineID.uuidString, pane: pane) }

    /// Coding agents reporting through their hooks accept quick replies on BOTH `waiting` AND `done` turns
    /// when attention is up (`AgentInfo.acceptsReplies`). Scripts and OSC notifications never take replies.
    var acceptsReply: Bool {
        (info.state == .waiting || info.state == .done) && info.acceptsReplies && wantsAttention
    }

    /// The daemon's `attention`: set when an agent reports it needs the user (or rings the bell), cleared when
    /// the agent starts working again or the user resolves it (agent.ack, on any device). Viewing, opening or
    /// typing doesn't clear it. A detected agent that just went quiet is waiting without it.
    /// A muted agent never wants it (AgentInfo.needsAttention).
    var wantsAttention: Bool { info.needsAttention }

    /// Muted by the user (agent.mute): it stays under Working and sends no notifications until unmuted or until
    /// this agent session ends.
    var isMuted: Bool { info.isMuted || notifyMode == .muted }

    /// Whether notifications for this pane are currently snoozed.
    func isSnoozed(at now: Date = Date()) -> Bool {
        snoozeUntil.map { $0 > now.timeIntervalSince1970 } ?? false
    }

    /// Anything wanting attention first (waiting, then errors, then finished), then the rest; newest first within each.
    /// The order of `Connections.agentRows`; the list's groups are `groups` (AgentGroups / AgentDirectory).
    static func sorted(_ rows: [AgentRow]) -> [AgentRow] {
        func rank(_ row: AgentRow) -> Int {
            switch (row.info.state, row.wantsAttention) {
            case (.waiting, true): return 0
            case (.error, true): return 1
            case (.done, true): return 2
            case (.waiting, false): return 3
            case (.running, _): return 4
            case (.starting, _): return 5
            case (.error, false): return 6
            case (.done, false): return 7
            case (.unknown, _): return 8
            }
        }
        return rows.sorted {
            (rank($0), -($0.info.since ?? 0), $0.id) < (rank($1), -($1.info.since ?? 0), $1.id)
        }
    }

    /// Agents with the daemon's `attention` (Needs you and Done together) and the rest. The list itself shows
    /// `groups` (AgentGroups), and the tab's badge counts Needs you only (`needsYouCount`). Resolving on any
    /// device clears attention everywhere; the agent comes back to the top when attention is raised again.
    static func split(_ rows: [AgentRow]) -> (attention: [AgentRow], quiet: [AgentRow]) {
        let sorted = sorted(rows)
        return (sorted.filter(\.wantsAttention), sorted.filter { !$0.wantsAttention })
    }

    /// What the row draws. The change counts compare without their token (`counts`): an edit that leaves every
    /// count as it was is no reason to redraw.
    static func == (a: AgentRow, b: AgentRow) -> Bool {
        a.id == b.id && a.info == b.info && a.title == b.title && a.changes?.counts == b.changes?.counts
            && a.progress == b.progress && a.notifyMode == b.notifyMode && a.watchOnce == b.watchOnce
            && a.snoozeUntil == b.snoozeUntil
    }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension MachineConnection {
    /// The agents in this machine's model, resolved through `ClothoKit`'s `AgentDirectory` / `AlertCoordinator`.
    /// With `-FakeAgents YES`, panes without an `agent` get a made-up one for testing/screenshots.
    var agentRows: [AgentRow] {
        let state = store.state
        let features = store.hello?.features
        let live = store.isConnected && !store.isSaved
        let now = Date()
        var rows: [AgentRow] = []
        for workspace in state.workspaces {
            for tab in workspace.tabs {
                for id in tab.layout.panes {
                    guard let pane = state.pane(id), let info = pane.agent ?? fakeAgent(for: pane) else { continue }
                    let changes = pane.agent == nil ? MachineConnection.fakeChanges(info) : AgentRow.changes(of: pane.git, features: features)
                    let progress = pane.agent == nil ? FakeAgents.progress(info, pane: id)
                        : AgentRow.progress(of: pane.progress, features: store.features, live: live)
                    let tier = AlertCoordinator.effectiveTier(for: info, pane: pane, workspace: workspace,
                                                              machine: store.settings, now: now)
                    rows.append(AgentRow(
                        machineID: machine.id, machineName: machine.displayName, pane: id, tab: tab.id,
                        workspace: workspace.name, title: store.displayTitle(of: tab), info: info,
                        changes: changes, progress: progress, tier: tier,
                        notifyMode: pane.notifyMode, watchOnce: pane.isWatchOnce, snoozeUntil: pane.snoozeUntil
                    ))
                }
            }
        }
        return rows
    }

    /// Whether this machine's daemon takes `agent.mute` (always for made-up agents).
    var canMute: Bool { FakeAgents.enabled || (store.hello?.features.contains(.agentMute) ?? false) }

    /// `agent.mute`: keeps the agent quiet (no attention, no notifications) until unmuted or until this agent
    /// session ends. The daemon owns it, so it applies on every device.
    func muteAgent(_ pane: PaneID, _ muted: Bool) {
        if store.state.pane(pane)?.agent == nil {
            if muted { fakeMuted.insert(pane) } else { fakeMuted.remove(pane) }
            objectWillChange.send()
            return
        }
        guard canMute else { return }
        run(muted ? "Mute" : "Unmute") { try await $0.muteAgent(pane, muted: muted) }
    }

    /// `agent.ack`: the user resolved this agent. The only place the app clears attention (Resolve).
    func ackAgent(_ pane: PaneID) {
        if store.state.pane(pane)?.agent == nil {
            fakeAcked.insert(pane)
            objectWillChange.send()
            return
        }
        run("Acknowledge") { try await $0.ackAgent(pane) }
    }

    /// `notify.set` (`alerts.v2`, clothod 0.1.34): updates machine, workspace, or pane notification policy.
    func setNotifyPolicy(scope: NotifyScope, id: UInt64? = nil, mode: NotifyMode?? = nil,
                         watchOnce: Bool? = nil, snoozeUntil: Double?? = nil) {
        guard store.features.contains(.alertsV2) else { return }
        run("Notification policy") { _ = try await $0.setNotifyPolicy(scope: scope, id: id, mode: mode,
                                                                      watchOnce: watchOnce, snoozeUntil: snoozeUntil) }
    }

    /// Whether this machine answers permission requests (`agent.decide`, clothod 0.1.13).
    var canDecide: Bool { store.isConnected && store.features.contains(.agentDecide) }

    enum DecideResult: Equatable {
        case done
        /// Answered already (here, on another device or in the terminal), or the request moved on.
        case alreadyAnswered
        case failed(String)
    }

    /// Answers one permission, question, or plan request, by its id, exactly once. A stale request is not an
    /// error to retry: someone answered it, or the turn moved on.
    func decide(_ pane: PaneID, request: String, decision: PermissionDecision, message: String? = nil,
                answers: [String: String]? = nil) async -> DecideResult {
        do {
            let reason = decision == .deny ? (message ?? "Denied from the phone") : nil
            let cleanAnswers = (answers?.isEmpty == false) ? answers : nil
            try await store.backend.decide(pane: pane, request: request, decision: decision,
                                           message: reason, answers: cleanAnswers)
            answered[pane] = decision
            objectWillChange.send()
            return .done
        } catch let error as BackendError where error.isStale {
            return .alreadyAnswered
        } catch {
            let code = (error as? BackendError)?.code ?? "?"
            log("[\(machine.displayName)] agent.decide {pane: \(pane), request: \(request), decision: \(decision.rawValue)} failed: code \(code), \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    /// Whether this machine's daemon takes `pane.keys`, which quick replies need.
    var canReply: Bool { store.hello?.features.contains(.paneKeys) ?? false }

    /// Answers an agent: `text` (pasted, bracketed if the app asked) and then `keys` such as ["enter"].
    func reply(to pane: PaneID, text: String?, keys: [String]) {
        guard canReply else { return }
        run("Reply") { try await $0.sendKeys(pane, text: text?.isEmpty == true ? nil : text, keys: keys) }
    }

    /// The made-up agent of a Pane that has none (`-FakeAgents YES`); under `-FakeAgentAnswer` (DEBUG) the
    /// scenario's Antigravity picker agent. `shownAgent` is what a surface asks.
    func fakeAgent(for pane: Pane) -> AgentInfo? {
        guard FakeAgents.enabled, pane.exited == nil else { return nil }
        #if DEBUG
        if let scenario = FakeAgents.answerScenario {
            return FakeAgents.answerAgent(scenario, pane: pane.id, answered: fakeAnswered.contains(pane.id),
                                          acked: fakeAcked.contains(pane.id), muted: fakeMuted.contains(pane.id),
                                          step: fakeStep[pane.id], ended: fakeEnded.contains(pane.id))
        }
        #endif
        let states: [AgentInfo.State] = [.waiting, .running, .done, .error, .starting]
        let state = states[Int((pane.id + UInt64(states.count) - 1) % UInt64(states.count))]
        let messages: [AgentInfo.State: String] = [
            .waiting: "Allow `cargo test --release`?", .running: "Editing src/protocol.rs",
            .done: "Finished: 3 files changed", .error: "API error: overloaded", .starting: "Starting",
        ]
        let needsUser: Bool?
        switch state {
        case .waiting, .error: needsUser = true
        case .done: needsUser = pane.id % 2 == 1
        default: needsUser = nil
        }
        let made = FakeAgents.kinds ? FakeAgents.kind(for: pane.id) : nil
        let kind = made?.kind ?? FakeAgents.onlyKind ?? (pane.id % 2 == 0 ? "codex" : "claude")
        return AgentInfo(kind: kind, state: state, source: made?.source ?? "hook",
                         message: made?.message ?? messages[state],
                         since: FakeAgents.started - Double(pane.id) * 90,
                         attention: state != .running && state != .starting && !fakeAcked.contains(pane.id)
                            && !fakeMuted.contains(pane.id),
                         muted: fakeMuted.contains(pane.id), needsUser: needsUser)
    }

    #if DEBUG
    /// The made-up `agent.answer` under `-FakeAgentAnswer`, like ClothoKit's `FakeBackend.answer` (which
    /// is macOS-only): `stale` unless `target`'s question is the id the Pane's made-up agent holds (and,
    /// in a `steps` scenario, its index the step shown); otherwise the answer is taken and the `question`
    /// leaves the agent (its `questions` stay). `refuse-<code>` throws that code and changes nothing;
    /// `slow` takes the question back first and replies 2 s later, as the daemon's event can come before
    /// its reply. Every call is counted in `fakeAnswerLog`, refused or not.
    ///
    /// In a `steps` scenario a taken answer takes only the `step` back; `FakeAgents.stepGap` later the
    /// next question of the call shows, or, after the last, the `question` goes. `steps-busy` refuses the
    /// first send for each step with `busy`, `steps-busy2` every one; `steps-stale` refuses step 1 with
    /// `stale` and shows step 2 after the gap; `steps-back` goes back to step 1 a second after step 2
    /// shows; `steps-slow` replies 2 s after the step was taken back; `steps-refused` and `steps-refused1`
    /// refuse every answer with `not_showing` once the test lets them (`refusalGate`), or 2.5 s after it was
    /// sent. `ends` takes the answer, and `stepGap` later the question ends. The made-up agents bypass the
    /// model store, so every change here brings the answer center up to date itself.
    func fakeAnswer(_ scenario: String, pane: PaneID, target: AgentAnswerTarget, _ answer: AgentAnswer) async throws {
        fakeAnswerCount += 1
        fakeAnswerLog = "sent \(fakeAnswerCount): \(FakeAgents.answerLogText(answer))" + (target.index.map { " #\($0)" } ?? "")
        objectWillChange.send()
        if let code = FakeAgents.refusalCode(scenario) {
            throw BackendError(code: code, message: "made-up refusal: \(code)")
        }
        guard let held = store.state.pane(pane).flatMap({ fakeAgent(for: $0) })?.question, held.id == target.questionID else {
            throw BackendError(code: "stale", message: "question \(target.questionID) was already answered or is gone")
        }
        guard FakeAgents.answersSteps(scenario) else {
            fakeAnswered.insert(pane)
            objectWillChange.send()
            answers.sync(pane, with: answerAgent(pane))
            if scenario == "slow" { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            if scenario == "ends" { fakeEnd(pane) }
            return
        }
        guard let step = held.step, target.index == step.index else {
            throw BackendError(code: "stale", message: "question \(target.index.map(String.init) ?? "-") is not the one showing")
        }
        if scenario == "steps-refused" || scenario == "steps-refused1" {
            // On its way until the test lets the refusal come (`-FakeRefusalGate`), so it sees the panel while
            // the answer is sending however slow the simulator is; without a gate, 2.5 s.
            if let gate = FakeAgents.refusalGate {
                await FakeAgents.waitForGate(gate)
            } else {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            }
            throw BackendError(code: "not_showing", message: "made-up refusal: the picker isn't on the Pane's screen")
        }
        let tries = fakeBusyCounts[target, default: 0] + 1
        fakeBusyCounts[target] = tries
        if scenario == "steps-busy2" || (scenario == "steps-busy" && tries == 1) {
            throw BackendError(code: "busy", message: "made-up refusal: the terminal is catching up")
        }
        if scenario == "steps-stale", step.index == 1 {
            // The page moved on before the answer got there: step 2 shows after the gap.
            fakeMoveStep(pane, to: 2, from: 1)
            throw BackendError(code: "stale", message: "question 1 is not the one showing")
        }
        fakeStep[pane] = 0
        objectWillChange.send()
        answers.sync(pane, with: answerAgent(pane))
        if scenario == "steps-slow" { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        let next = step.index + 1
        if next > (held.count ?? 1) {
            fakeMoveStep(pane, to: nil, from: 0)
        } else {
            fakeMoveStep(pane, to: next, from: 0, thenBackTo: scenario == "steps-back" && next == 2 ? 1 : nil)
        }
    }

    /// After `FakeAgents.stepGap`, the made-up agent's question ends: it runs on, asking nothing (`ends`).
    private func fakeEnd(_ pane: PaneID) {
        let gap = FakeAgents.stepGap
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))
            guard let self else { return }
            self.fakeEnded.insert(pane)
            self.objectWillChange.send()
            self.answers.sync(pane, with: self.answerAgent(pane))
        }
    }

    /// After `FakeAgents.stepGap`, while the made-up picker still shows `from` (0: no step), it shows
    /// question `to` of the call, or no `question` at all for nil (the call was answered). With
    /// `thenBackTo`, a second after that it goes back to that question, as `←` in the terminal does.
    private func fakeMoveStep(_ pane: PaneID, to: Int?, from: Int, thenBackTo back: Int? = nil) {
        let scenario = FakeAgents.answerScenario ?? ""
        let gap = FakeAgents.stepGap
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))
            guard let self, (self.fakeStep[pane] ?? FakeAgents.firstStep(scenario)) == from else { return }
            if let to { self.fakeStep[pane] = to } else { self.fakeAnswered.insert(pane) }
            self.objectWillChange.send()
            self.answers.sync(pane, with: self.answerAgent(pane))
            guard let back, let to else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard self.fakeStep[pane] == to else { return }
            self.fakeStep[pane] = back
            self.objectWillChange.send()
            self.answers.sync(pane, with: self.answerAgent(pane))
        }
    }
    #endif

    /// Made-up change counts for a made-up agent: on the waiting and the finished ones.
    private static func fakeChanges(_ info: AgentInfo) -> PaneGit.Changes? {
        switch info.state {
        case .waiting: return PaneGit.Changes(uncommitted: .init(files: 6, added: 128, removed: 32))
        case .done: return PaneGit.Changes(uncommitted: .init(files: 3, added: 41, removed: 7))
        default: return nil
        }
    }
}

enum FakeAgents {
    /// Off unless asked for (`-FakeAgents YES` as a launch argument), so made-up agents never sit next to real ones.
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "FakeAgents") }
    /// What the made-up agents' `since` counts back from: fixed once, as a real agent's is. Counted from "now"
    /// on every look, each row changed each time the list was built, and a List closes a row's open swipe
    /// actions when the row changes (a UI test's Resolve then had nothing to tap, or tapped nothing).
    static let started = Date().timeIntervalSince1970

    /// With `-FakeAgentKinds YES` as well, the made-up agents are of every kind and the running ones show a
    /// progress, so screenshots need no typing. Off by default: the plain fakes stay Claude and Codex.
    static var kinds: Bool { enabled && UserDefaults.standard.bool(forKey: "FakeAgentKinds") }

    /// With `-FakeAgentKind <kind>` (DEBUG builds), every made-up agent is that kind, reporting through its hook,
    /// with the plain fakes' messages and no made-up progress: one kind's rows in every state. `kinds` stays
    /// off, and wins when both are given.
    static var onlyKind: String? {
        #if DEBUG
        guard enabled, let kind = UserDefaults.standard.string(forKey: "FakeAgentKind"), !kind.isEmpty else { return nil }
        return kind
        #else
        return nil
        #endif
    }

    /// With `-FakeAgentAnswer <scenario>` (DEBUG builds), every made-up agent is a hook-reported Antigravity
    /// that asks with its picker (`answerAgent`), and answers go to a made-up sender
    /// (`MachineConnection.fakeAnswer`), so every answer surface can be looked at and tested without
    /// Antigravity. See `answerScenarios`.
    static var answerScenario: String? {
        #if DEBUG
        guard enabled, let name = UserDefaults.standard.string(forKey: "FakeAgentAnswer"), !name.isEmpty else { return nil }
        return name
        #else
        return nil
        #endif
    }

    /// With `-FakeAgentBriefing YES` as well (DEBUG builds), a Pane whose only agent is the made-up picker
    /// agent offers the Briefing, as a Pane with an agent of its own does, so the Briefing's answer bar can be
    /// tested. Off by default: the other answer tests' Panes keep the layout they were written for.
    static var briefing: Bool {
        #if DEBUG
        answerScenario != nil && UserDefaults.standard.bool(forKey: "FakeAgentBriefing")
        #else
        false
        #endif
    }

    /// With `-AnswerSettle <seconds>` (DEBUG builds), how long a newly shown picker question takes no
    /// press, in place of `DecisionGuard.defaultSettleDelay` (the settle test).
    static var answerSettle: TimeInterval? {
        #if DEBUG
        let seconds = UserDefaults.standard.double(forKey: "AnswerSettle")
        return seconds > 0 ? seconds : nil
        #else
        return nil
        #endif
    }

    /// With `-FakeRefusalGate <path>` (DEBUG builds), a `steps-refused` answer stays on its way until a file is
    /// at that path (the UI test makes it), which it then takes away, and only then is refused. A test that
    /// never makes it gets the refusal after a minute.
    static var refusalGate: String? {
        #if DEBUG
        guard let path = UserDefaults.standard.string(forKey: "FakeRefusalGate"), path.hasPrefix("/tmp/") else { return nil }
        return path
        #else
        return nil
        #endif
    }

    /// Waits until the file at `path` is there, then takes it away (`refusalGate`); a minute at most.
    static func waitForGate(_ path: String) async {
        let deadline = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: path), Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// With `-FakeStepGap <seconds>` (DEBUG builds), how long a made-up picker of several questions shows
    /// no step after an answer before the next question (or none) shows; 1 s otherwise.
    static var stepGap: TimeInterval {
        #if DEBUG
        let seconds = UserDefaults.standard.double(forKey: "FakeStepGap")
        return seconds > 0 ? seconds : 1
        #else
        return 1
        #endif
    }

    /// The `-FakeAgentAnswer` scenarios. A name not listed here is `options`.
    /// - `options`: one question, three options, answerable by option, Write-in and Skip.
    /// - `long`: a 300-character question and six 120-character options of the picker's eight.
    /// - `viewonly`: the question without `question` (the picker isn't up, or the daemon can't offer it).
    /// - `multi`: a multi-select question; `several`: two questions. Both view-only.
    /// - `running`: the agent runs another tool while it still holds the question, without `question`.
    /// - `offline`: `options`, on a machine that can't take `agent.answer`.
    /// - `slow`: `options`; the reply comes 2 s after the question was taken back.
    /// - `refuse-stale`, `refuse-not_showing`, `refuse-unsupported`, `refuse-busy`: `options`; every
    ///   answer is refused with that code.
    ///
    /// The `steps` scenarios are on a machine with `agent.answer.steps` (`answersSteps`); every other one
    /// is on a machine without it, so `multi` and `several` show what an older daemon gives.
    /// - `steps`: the user's own ask (`stepsQuestions`), a step at a time: question 1 takes an option, a
    ///   Write-in or Skip; question 2 is multi-select and takes ticked options or Skip. After an answer
    ///   no step shows for `stepGap`, then the next question does; after question 2's, the `question` goes.
    /// - `steps-skiponly`: starts at question 2, which takes Skip only.
    /// - `steps-pagenotshowing`: no step from the start (the list isn't on the Pane's screen).
    /// - `steps-notlisted`: four questions listed of five, on the fifth: nothing to draw.
    /// - `steps-notanswerable`: question 1 with no way to answer it.
    /// - `steps-back`: `steps`, and a second after question 2 shows the picker goes back to question 1.
    /// - `steps-stale`: question 1's answer is refused `stale`, and question 2 shows after `stepGap`.
    /// - `steps-busy`: the first send for each question is refused `busy`, the retry goes through.
    /// - `steps-busy2`: every send is refused `busy`.
    /// - `steps-slow`: the reply comes 2 s after the step was taken back.
    /// - `steps-offline`: `steps`, on a machine that can't take `agent.answer`.
    /// - `steps-refused`: starts at question 2 (multi-select), and every answer is refused `not_showing`,
    ///   which offers Open Pane, once the test lets it (`refusalGate`) or 2.5 s after it was sent (so the
    ///   answer is seen on its way).
    /// - `steps-refused1`: the same, starting at question 1 (single-select, with the Write-in).
    ///
    /// - `ends`: `options`, and `stepGap` after an answer went the question ends: the agent runs on, asking
    ///   nothing, and the panel goes.
    static let answerScenarios = ["options", "long", "viewonly", "multi", "several", "running", "offline", "slow",
                                  "refuse-stale", "refuse-not_showing", "refuse-unsupported", "refuse-busy", "ends",
                                  "steps", "steps-skiponly", "steps-pagenotshowing", "steps-notlisted", "steps-notanswerable",
                                  "steps-back", "steps-stale", "steps-busy", "steps-busy2", "steps-slow", "steps-offline",
                                  "steps-refused", "steps-refused1"]

    /// The error code every answer is refused with in a `refuse-<code>` scenario; nil in any other.
    static func refusalCode(_ scenario: String) -> String? {
        let prefix = "refuse-"
        guard scenario.hasPrefix(prefix), scenario.count > prefix.count else { return nil }
        return String(scenario.dropFirst(prefix.count))
    }

    /// Whether the scenario's machine takes `agent.answer` (`MachineConnection.canAnswerQuestions`).
    static func canAnswer(_ scenario: String) -> Bool { scenario != "offline" && scenario != "steps-offline" }

    /// Whether the scenario's machine answers a step at a time (`agent.answer.steps`,
    /// `MachineConnection.canAnswerSteps`, when it can answer at all): the `steps` scenarios only.
    static func answersSteps(_ scenario: String) -> Bool {
        scenario.hasPrefix("steps") && answerScenarios.contains(scenario)
    }

    /// Which question of the call the scenario's picker shows first; 0 is no step.
    static func firstStep(_ scenario: String) -> Int {
        switch scenario {
        case "steps-skiponly", "steps-refused": return 2
        case "steps-pagenotshowing": return 0
        case "steps-notlisted": return 5
        default: return 1
        }
    }

    /// What the made-up sender was told, for `fakeAnswerLog`: the answer itself, a Write-in's text included
    /// (made-up agents only; the real log keeps a Write-in's length).
    static func answerLogText(_ answer: AgentAnswer) -> String {
        switch answer {
        case .option(let index): return "option \(index)"
        case .options(let indices): return "options " + indices.map(String.init).joined(separator: ",")
        case .text(let text): return "text \(text)"
        case .skip: return "skip"
        }
    }

    /// The ask of the `steps` scenarios: the user's own two questions, as clothod's fixture has them
    /// (`antigravity/pre_ask_user.json`).
    static let stepsQuestions = [
        AskQuestion(question: "What editor theme do you prefer?",
                    options: ["(Recommended) Dark", "Light", "High contrast"].map { AskQuestionOption(label: $0) }),
        AskQuestion(question: "Which languages do you use most?", multiSelect: true,
                    options: ["Rust", "Swift", "Go", "Python"].map { AskQuestionOption(label: $0) }),
    ]

    static let answerQuestionText = "Which test option would you like to pick?"
    static let answerLabels = ["(Recommended) Option A – everything looks good", "Option B – testing another choice",
                               "Option C – just checking the layout"]

    /// A text of exactly `count` characters that starts with `start`, in whole words, so it wraps, and ends in
    /// "(end)", so a screenshot shows whether all of it is drawn.
    static func padded(_ start: String, to count: Int) -> String {
        let tail = " (end)"
        var text = start
        var word = 0
        let words = ["and", "then", "some", "more", "words", "that", "keep", "going", "until", "the", "limit"]
        while text.count + 1 + words[word % words.count].count + tail.count <= count {
            text += " " + words[word % words.count]
            word += 1
        }
        return text + String(repeating: ".", count: max(0, count - text.count - tail.count)) + tail
    }

    /// The scenario's agent for `pane`: a hook-reported Antigravity with `questions`, and the `question`
    /// its picker would be answered by unless the scenario has none or it was `answered` from here.
    /// `step`: in a `steps` scenario, which question of the call the picker shows (0: none, so no
    /// `question.step`); nil is the scenario's first (`firstStep`). `ended`: the question is over, and the
    /// agent runs on asking nothing.
    static func answerAgent(_ scenario: String, pane: PaneID, answered: Bool = false, acked: Bool = false,
                            muted: Bool = false, step: Int? = nil, ended: Bool = false) -> AgentInfo {
        if ended {
            return AgentInfo(kind: "antigravity", state: .running, source: "hook", message: "Writing the notes app",
                             since: started - Double(pane) * 90, attention: false, muted: muted, needsUser: nil)
        }
        let all = ["option", "text", "skip"]
        func ask(_ text: String, _ labels: [String], multiSelect: Bool = false) -> AskQuestion {
            AskQuestion(question: text, multiSelect: multiSelect, options: labels.map { AskQuestionOption(label: $0) })
        }
        var questions = [ask(answerQuestionText, answerLabels)]
        var question: AgentQuestion? = AgentQuestion(id: "fake-question-\(pane)", answer: all, options: answerLabels.count)
        var state = AgentInfo.State.waiting
        var tool: String?
        switch scenario {
        case "long":
            let labels = (1...6).map { padded($0 == 1 ? "(Recommended) Option 1 is a long one" : "Option \($0) is a long one", to: 120) }
            questions = [ask(padded("Which of these rather long ways should the notes app take to keep its data", to: 300), labels)]
            question?.options = 8
        case "viewonly":
            question = nil
        case "multi":
            questions = [ask("Which checks should run before a release?", ["Unit tests", "Lint", "A full build"], multiSelect: true)]
            question?.answer = []
        case "several":
            questions.append(ask("Which language should it be written in?", ["(Recommended) Rust", "Go", "Python"]))
            question?.answer = []
        case "running":
            state = .running
            tool = "run_command"
            question = nil
        default:
            break
        }
        if answersSteps(scenario) {
            questions = stepsQuestions
            var count = questions.count
            if scenario == "steps-notlisted" {
                questions += [ask("Which test runner should it use?", ["(Recommended) The built-in one", "A third-party one"]),
                              ask("How should errors be reported?", ["Inline", "In a summary"])]
                count = 5
            }
            let index = step ?? firstStep(scenario)
            var shown: AgentQuestion.Step?
            if index > 0 {
                let asked = index <= questions.count ? questions[index - 1] : nil
                let multi = asked?.multiSelect ?? false
                let ways: [String]
                switch scenario {
                case "steps-notanswerable": ways = []
                case "steps-skiponly" where multi: ways = ["skip"]
                default: ways = multi ? ["options", "skip"] : ["option", "text", "skip"]
                }
                shown = AgentQuestion.Step(index: index, multi: multi, options: asked?.options.count ?? 3, answer: ways)
            }
            // 0.1.40's `answer` offers nothing for a call of several questions.
            question = AgentQuestion(id: "fake-question-\(pane)", answer: [], options: questions[0].options.count,
                                     count: count, step: shown)
        }
        if answered { question = nil }
        return AgentInfo(kind: "antigravity", state: state, source: "hook", message: questions[0].question,
                         since: started - Double(pane) * 90,
                         attention: state == .waiting && !acked && !muted, muted: muted, tool: tool,
                         needsUser: state == .waiting ? true : nil, questions: questions, question: question)
    }

    static let made: [(kind: String, source: String, message: String?)] = [
        ("antigravity", "hook", nil), ("opencode", "hook", nil), ("copilot", "hook", nil), ("aider", "hook", nil),
        ("amp", "hook", nil), ("cursor", "hook", nil), ("deploy", "hook", nil),
        ("other", "osc", "**Build** finished: see [log](http://x)"),
    ]

    static func kind(for pane: PaneID) -> (kind: String, source: String, message: String?) {
        made[Int(pane % UInt64(made.count))]
    }

    static func progress(_ info: AgentInfo, pane: PaneID, kinds: Bool = FakeAgents.kinds) -> PaneProgress? {
        guard kinds, info.state == .running else { return nil }
        let turn = pane / 5
        if turn % 2 == 0 { return PaneProgress(state: .running, percent: 40) }
        return (turn / 2) % 2 == 0 ? PaneProgress(state: .indeterminate) : PaneProgress(state: .error, percent: 55)
    }
}

// MARK: - Notifications

/// Local notifications when an agent starts needing the user, while the app is running. Uses ClothoKit's
/// `AlertCoordinator` and `AlertSummaryHold`, suppresses banners when the user is already viewing `(machine, pane)`
/// in `PaneScreen`, skips Tier-3 `.passive` alerts, auto-clears on `agent.resolved`, and syncs the app icon badge
/// to Tier-1 (`needsYou`) count only.
@MainActor
final class AgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentNotifier()
    /// The user tapped a notification; RootView opens that pane (or stages it immediately while reconnecting).
    var onOpen: ((UUID, PaneID, AlertPreview?) -> Void)?
    /// The user picked one of a notification's actions (Allow, Deny, Reply, Resolve, Snooze, Mute); RootView
    /// carries it out. Actions arriving before it's set wait for it.
    var onAction: ((AlertAction) async -> Void)? {
        didSet {
            guard let onAction else { return }
            let waiting = pendingActions
            pendingActions = []
            for (action, done) in waiting {
                Task { await onAction(action); done() }
            }
        }
    }
    private var pendingActions: [(AlertAction, () -> Void)] = []
    /// Whether the app has a live connection to a machine, whose own notifications make its pushes redundant.
    var isLive: ((UUID) -> Bool)?
    /// The pane currently displayed in `PaneScreen`, if any. Used ONLY to suppress redundant banners — NEVER
    /// clears `agent.attention` (PLAN.md:227-230).
    var activePane: (machine: UUID, pane: PaneID)?
    private var authorized = false
    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    /// While the welcome guide shows, contextual prompts wait.
    var deferPrompt = false

    /// How long a banner waits for the machine's summary: synced with `AlertSummaryHold.wait`.
    static var summaryWait: TimeInterval = AlertCoordinator.defaultSummaryHoldDelay {
        didSet { shared.summaryHold.wait = summaryWait }
    }

    private struct HeldContext {
        var machine: Machine
        var place: Place
        var pane: Pane?
        var workspace: Workspace?
        var settings: DaemonSettings?
        var agent: AgentInfo?
    }

    private var heldContexts: [AlertPaneKey: HeldContext] = [:]
    private lazy var summaryHold: AlertSummaryHold = {
        let hold = AlertSummaryHold(
            current: { [weak self] key in self?.heldContexts[key]?.agent },
            post: { [weak self] key, agent in
                guard let self, let ctx = self.heldContexts.removeValue(forKey: key) else { return }
                self.post(machine: ctx.machine, pane: key.pane, place: ctx.place, agent: agent,
                          paneModel: ctx.pane, workspace: ctx.workspace, settings: ctx.settings)
            }
        )
        hold.wait = Self.summaryWait
        hold.onDrop = { [weak self] key in self?.heldContexts.removeValue(forKey: key) }
        return hold
    }()

    /// Becomes the notification delegate and reads the current permission.
    func setUp() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { @MainActor in
            let existing = await center.notificationCategories()
            center.setNotificationCategories(AlertActions.mergedCategories(existing: existing, adding: nil))
        }
        refreshAuthorization()
        // UI tests other than the guide's expect the prompt at launch, as before the guide had a step for it.
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-UITesting") && !arguments.contains("-CleanState") { Task { await requestPermission() } }
    }

    /// The user can change the permission in Settings while the app is in the background.
    func refreshAuthorization() {
        Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            authorizationStatus = status
            authorized = [.authorized, .provisional, .ephemeral].contains(status)
        }
    }

    /// Asks for permission (the system prompt shows once per install) and returns whether it was given.
    @discardableResult
    func requestPermission() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        authorized = granted
        authorizationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return granted
    }

    /// Syncs the iOS app icon badge count to Tier-1 (`needsYou`) alerts only.
    func syncBadgeCount(_ count: Int) {
        let safe = max(0, count)
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(safe) }
    }

    /// Whether foreground banner presentation should be suppressed because `PaneScreen` is already showing
    /// `(machine, pane)`. Presence/viewing NEVER clears `agent.attention`.
    func isShowingPane(machine: UUID, pane: PaneID) -> Bool {
        guard let active = activePane else { return false }
        return active.machine == machine && active.pane == pane
    }

    /// Where the agent is: its workspace and tab, from the machine's model.
    struct Place: Equatable {
        var workspace: String?
        var workspaceID: WorkspaceID?
        var tab: String
        /// The pane's cwd, whose last part names the project.
        var cwd: String? = nil
        /// Optional git changes for rich subtitle delta (`+128 −32 · 6f`).
        var gitChanges: PaneGit.Changes? = nil
    }

    func agentChanged(machine: Machine, pane: PaneID, place: Place, before: AgentInfo?, after: AgentInfo?,
                      paneModel: Pane? = nil, workspace: Workspace? = nil, settings: DaemonSettings? = nil) {
        let key = AlertPaneKey(machine: machine.id.uuidString, pane: pane)
        if summaryHold.isHolding(key) {
            heldContexts[key] = HeldContext(machine: machine, place: place, pane: paneModel,
                                            workspace: workspace, settings: settings, agent: after)
            summaryHold.agentChanged(key, to: after)
            return
        }
        guard authorized, let after, after.notifiesRise(from: before) else { return }
        // Suppress foreground banner if the user is already viewing this exact pane in `PaneScreen`.
        guard !isShowingPane(machine: machine.id, pane: pane) else { return }
        // Skip Tier 3 `.passive` alerts completely.
        let tier = AlertCoordinator.effectiveTier(for: after, pane: paneModel, workspace: workspace, machine: settings)
        guard tier != .passive else { return }
        if after.isSummaryPending {
            heldContexts[key] = HeldContext(machine: machine, place: place, pane: paneModel,
                                            workspace: workspace, settings: settings, agent: after)
            summaryHold.hold(key, state: after.state)
            return
        }
        post(machine: machine, pane: pane, place: place, agent: after,
             paneModel: paneModel, workspace: workspace, settings: settings)
    }

    /// Called on `agent.resolved` (clothod 0.1.34): cancels any pending summary hold and immediately removes
    /// delivered alerts for `(machine, pane)`.
    func agentResolved(machine: Machine, pane: PaneID) {
        let key = AlertPaneKey(machine: machine.id.uuidString, pane: pane)
        summaryHold.resolve(key)
        let label = PushLabel.make(machine: machine.id, name: machine.displayName)
        Task { await removeDelivered(machine: machine.id, machineLabel: label, panes: [pane]) }
    }

    private func post(machine: Machine, pane: PaneID, place: Place, agent: AgentInfo,
                      paneModel: Pane? = nil, workspace: Workspace? = nil, settings: DaemonSettings? = nil) {
        guard authorized, !isShowingPane(machine: machine.id, pane: pane),
              let request = Self.banner(machine: machine, pane: pane, place: place, before: nil, after: agent,
                                        paneModel: paneModel, workspace: workspace, settings: settings) else { return }
        let center = UNUserNotificationCenter.current()
        let head = agent.state == .waiting ? agent.pendingRequests.first : nil
        let questions = agent.pendingQuestions
        let reqKind: PermissionRequestKind? = head?.reqKind ?? (questions.isEmpty ? nil : .question)
        let dynamicCategory: UNNotificationCategory?
        if let head, reqKind == .question {
            dynamicCategory = AlertActions.dynamicQuestionCategory(requestID: head.id, questions: questions)
        } else {
            dynamicCategory = nil
        }
        if let dynamicCategory {
            Task { @MainActor in
                let existing = await center.notificationCategories()
                center.setNotificationCategories(AlertActions.mergedCategories(existing: existing, adding: dynamicCategory))
                try? await center.add(request)
            }
        } else {
            center.add(request)
        }
    }

    /// The local banner for an agent change, if it calls for one: uses `AlertCoordinator` for 3-tier filtering
    /// (skips `.passive`), sets `interruptionLevel` (`.timeSensitive` for `.action`, `.passive` for silent `.review`,
    /// `.active` for opted-in `.review`), canonical `threadIdentifier`, rich subtitle, and expanded categories.
    static func banner(machine: Machine, pane: PaneID, place: Place, before: AgentInfo?, after: AgentInfo?,
                       paneModel: Pane? = nil, workspace: Workspace? = nil, settings: DaemonSettings? = nil) -> UNNotificationRequest? {
        guard let after, after.notifiesRise(from: before) else { return nil }
        let tier = AlertCoordinator.effectiveTier(for: after, pane: paneModel, workspace: workspace, machine: settings)
        guard tier != .passive else { return nil }

        let content = UNMutableNotificationContent()
        let rendered = notice(machine: machine, place: place, agent: after)
        AlertText.apply(rendered, state: after.state.rawValue, needsUser: after.needsUser,
                        workspace: place.workspace, tab: place.tab, to: content)
        if let wid = place.workspaceID {
            content.threadIdentifier = AlertCoordinator.threadIdentifier(machine: machine.id.uuidString, workspaceID: wid)
        } else {
            content.threadIdentifier = AlertText.thread(machine: machine.id, workspace: place.workspace)
        }

        switch tier {
        case .action:
            content.interruptionLevel = .timeSensitive
            content.sound = after.playsSound ? .default : nil
        case .review:
            let watchOrNotifyDone = AlertCoordinator.isWatchOnce(pane: paneModel, workspace: workspace, machine: settings)
                || AlertCoordinator.effectiveMode(pane: paneModel, workspace: workspace, machine: settings) == .notifyDone
            let loudReview = watchOrNotifyDone || after.playsSound
            content.interruptionLevel = loudReview ? .active : .passive
            content.sound = loudReview ? .default : nil
        case .passive:
            return nil
        }

        var info: [String: Any] = [
            "machine": machine.id.uuidString,
            "machineName": machine.displayName,
            "pane": pane,
            "tier": tier.rawValue,
            "kind": after.kind,
            "state": after.state.rawValue,
            "previewTitle": content.title,
            "previewSubtitle": content.subtitle,
            "previewBody": content.body,
        ]
        let head = after.state == .waiting ? after.pendingRequests.first : nil
        let request = head?.id
        let questions = after.pendingQuestions
        let reqKind: PermissionRequestKind? = head?.reqKind ?? (questions.isEmpty ? nil : .question)
        if let request {
            info["request"] = request
            if let reqKind { info["rk"] = reqKind.pushCode }
        }
        if !questions.isEmpty, let encoded = AlertPreview.encodeQuestions(questions) {
            info["qs"] = encoded
        }
        if !after.pendingChoices.isEmpty { info["choices"] = after.pendingChoices }
        content.userInfo = info

        content.categoryIdentifier = AlertActions.category(
            state: after.state.rawValue,
            request: request,
            acceptsReplies: after.acceptsReplies,
            tier: tier,
            reqKind: reqKind,
            questions: questions.isEmpty ? nil : questions
        )
        let label = PushLabel.make(machine: machine.id, name: machine.displayName)
        return UNNotificationRequest(identifier: PushLabel.collapseID(label: label, pane: pane), content: content, trigger: nil)
    }

    /// As the push for the same rise reads; includes agent short name in subtitle when using `placeTitle`,
    /// compact git delta, and Phase 4 structured question / plan metadata when available.
    static func notice(machine: Machine, place: Place, agent: AgentInfo) -> AgentNotice {
        // An idle agent's notice (never shown as a banner: it has no attention) says "is idle" and takes no place title.
        let usedPlaceTitle = !agent.isIdle && !place.tab.isEmpty
            && AgentNotice.placeTitle(state: agent.state.rawValue, needsUser: agent.needsUser,
                                      workspace: place.workspace, tab: place.tab) != nil
        let head = agent.pendingRequests.first
        let questions = agent.pendingQuestions
        let choices = agent.pendingChoices
        let reqKind: PermissionRequestKind? = head?.reqKind ?? (questions.isEmpty ? nil : .question)
        return AgentNotice(
            kind: agent.kind,
            state: agent.state.rawValue,
            machine: machine.displayName,
            workspace: place.workspace,
            project: place.cwd.flatMap(AgentNotice.project),
            duration: agent.turnDuration,
            result: agent.message,
            tool: head?.tool ?? agent.tool,
            toolInput: head?.summary ?? agent.toolInput,
            fallback: agent.prompt ?? place.tab,
            summary: agent.summary,
            needsUser: agent.needsUser,
            tab: place.tab,
            plainText: agent.drawsPlainText,
            gitChanges: ChangeCountText.compact(place.gitChanges),
            includeAgentInSubtitle: usedPlaceTitle,
            reqKind: reqKind,
            questions: questions.isEmpty ? nil : questions,
            choices: choices.isEmpty ? nil : choices,
            idle: agent.isIdle
        )
    }

    /// Removes delivered agent notifications (local or pushed) for a machine's panes that no longer want attention.
    func removeDelivered(machine: UUID, except attention: Set<PaneID>) {
        let center = UNUserNotificationCenter.current()
        Task { @MainActor in
            let delivered = await center.deliveredNotifications()
            let items = delivered.map { ($0.request.identifier, $0.request.content.userInfo) }
            let stale = DeliveredAlertMatcher.staleIdentifiers(delivered: items, machine: machine, keepPanes: attention)
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
        }
    }

    /// Removes delivered agent notifications for specific panes on `machine` (used by `agent.resolved` and
    /// `AlertActionRunner`).
    func removeDelivered(machine: UUID, machineLabel: String? = nil, panes: Set<PaneID>) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let items = delivered.map { ($0.request.identifier, $0.request.content.userInfo) }
        let matched = DeliveredAlertMatcher.clearIdentifiers(
            delivered: items,
            machine: machine,
            machineLabel: machineLabel,
            cleared: panes
        )
        if !matched.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: matched)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let content = notification.request.content
        let info = content.userInfo
        let pushed = notification.request.trigger is UNPushNotificationTrigger
        let machine = (info["machine"] as? String).flatMap(UUID.init(uuidString:))
        let pane = (info["pane"] as? NSNumber)?.uint64Value
        let passive = content.interruptionLevel == .passive
        Task { @MainActor in
            if let machine, let pane, self.isShowingPane(machine: machine, pane: pane) {
                completionHandler([])
                return
            }
            if pushed, let machine, self.isLive?(machine) == true {
                completionHandler([])
                return
            }
            if passive {
                completionHandler([.list])
            } else {
                completionHandler([.banner, .sound, .list])
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let info = content.userInfo
        guard let machine = (info["machine"] as? String).flatMap(UUID.init(uuidString:)),
              let pane = (info["pane"] as? NSNumber)?.uint64Value else { return completionHandler() }
        let request = info["request"] as? String
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let preview = AlertPreview(userInfo: info, fallbackTitle: content.title, fallbackSubtitle: content.subtitle, fallbackBody: content.body)
        let kind = Self.actionKind(for: response.actionIdentifier, userText: text, userInfo: info)
        guard let kind else {
            Task { @MainActor in self.onOpen?(machine, pane, preview) }
            return completionHandler()
        }
        let action = AlertAction(machine: machine, pane: pane, request: request, kind: kind)
        Task { @MainActor in
            if let onAction = self.onAction {
                await onAction(action)
                completionHandler()
            } else {
                self.pendingActions.append((action, completionHandler))
            }
        }
    }

    /// Pure mapper from a notification action identifier + optional user text + `userInfo` into an `AlertAction.Kind`.
    nonisolated static func actionKind(
        for actionIdentifier: String,
        userText: String?,
        userInfo: [AnyHashable: Any]
    ) -> AlertAction.Kind? {
        switch actionIdentifier {
        case AlertActions.allow, AlertActions.approvePlan:
            return .allow
        case AlertActions.deny:
            return .deny(reason: nil)
        case AlertActions.denyWithReason, AlertActions.requestChanges:
            return .deny(reason: userText)
        case AlertActions.choiceOther:
            let trimmed = userText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty,
                  let question = AlertPreview.decodeQuestions(from: userInfo["qs"]).first else { return nil }
            return .answerQuestion(answers: [question.question: trimmed])
        case AlertActions.reply:
            return .reply(userText ?? "")
        case AlertActions.resolve:
            return .resolve
        case AlertActions.snooze15m:
            return .snooze(minutes: 15)
        case AlertActions.mute:
            return .mute
        default:
            if let idx = AlertActions.choiceIndex(from: actionIdentifier),
               let question = AlertPreview.decodeQuestions(from: userInfo["qs"]).first,
               question.options.indices.contains(idx) {
                return .answerQuestion(answers: [question.question: question.options[idx].label])
            }
            return nil
        }
    }
}

/// A notification action to carry out on a machine.
struct AlertAction: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case allow
        case deny(reason: String?)
        case answerQuestion(answers: [String: String])
        case reply(String)
        case resolve
        case snooze(minutes: Int)
        case mute
    }

    var machine: UUID
    var pane: PaneID
    /// The permission request it answers (Allow, Deny).
    var request: String?
    var kind: Kind
}
