import XCTest
@testable import ClothoKit

/// Unit tests for shared Phase 1 Foundation primitives: `AlertCoordinator`, `AlertSummaryHold`,
/// `AgentDirectory`, `RelativeTime`, `DecisionGuard`, and `AgentHistoryStore`.
final class SharedPrimitivesTests: XCTestCase {
    // MARK: RelativeTime

    func testRelativeTimeFormatting() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertEqual(RelativeTime.compact(interval: 0), "now")
        XCTAssertEqual(RelativeTime.compact(interval: 4.9), "now")
        XCTAssertEqual(RelativeTime.compact(interval: 5), "5s")
        XCTAssertEqual(RelativeTime.compact(interval: 59), "59s")
        XCTAssertEqual(RelativeTime.compact(interval: 60), "1m")
        XCTAssertEqual(RelativeTime.compact(interval: 3599), "59m")
        XCTAssertEqual(RelativeTime.compact(interval: 3600), "1h")
        XCTAssertEqual(RelativeTime.compact(interval: 86_400), "1d")
        XCTAssertEqual(RelativeTime.compact(since: 99_760, now: now), "4m")

        XCTAssertEqual(RelativeTime.ago(interval: 2), "just now")
        XCTAssertEqual(RelativeTime.ago(interval: 45), "45s ago")
        XCTAssertEqual(RelativeTime.ago(since: 99_760, now: now), "4m ago")

        XCTAssertEqual(RelativeTime.spoken(interval: 30), "less than a minute")
        XCTAssertEqual(RelativeTime.spoken(interval: 60), "1 minute")
        XCTAssertEqual(RelativeTime.spoken(interval: 240), "4 minutes")
        XCTAssertEqual(RelativeTime.spoken(interval: 7200), "2 hours")
        XCTAssertEqual(RelativeTime.spoken(interval: 86_400), "1 day")
        XCTAssertEqual(RelativeTime.duration(240), "4m")
    }

    // MARK: AlertCoordinator & AlertSummaryHold

    func testNotificationAndThreadIdentifiersAndStaleDiffing() {
        XCTAssertEqual(AlertCoordinator.notificationIdentifier(machine: "dev.box", pane: 12), "agent.dev.box.12")
        let parsed = AlertCoordinator.parseNotificationIdentifier("agent.dev.box.12")
        XCTAssertEqual(parsed, AlertPaneKey(machine: "dev.box", pane: 12))
        XCTAssertNil(AlertCoordinator.parseNotificationIdentifier("other.dev.12"))
        XCTAssertNil(AlertCoordinator.parseNotificationIdentifier("agent.dev.notanumber"))

        XCTAssertEqual(AlertCoordinator.threadIdentifier(machine: "local", workspaceID: 7), "local/7")
        XCTAssertEqual(AlertCoordinator.threadIdentifier(machine: "local", workspaceID: nil), "local")

        let delivered = ["agent.mac.1", "agent.mac.2", "agent.linux.5", "unrelated.id"]
        let active: Set<AlertPaneKey> = [AlertPaneKey(machine: "mac", pane: 1)]
        XCTAssertEqual(
            AlertCoordinator.staleNotificationIdentifiers(delivered: delivered, activeAttentionKeys: active),
            ["agent.mac.2", "agent.linux.5"]
        )
        XCTAssertEqual(
            AlertCoordinator.staleNotificationIdentifiers(delivered: delivered, activeAttentionKeys: active, forMachines: ["mac"]),
            ["agent.mac.2"]
        )
    }

    func testTier1OnlyBadgeCountAndEffectiveTierPolicy() {
        let actionWait = AgentInfo(kind: "claude", state: .waiting, attention: true, needsUser: true, tier: .action)
        let actionQuestion = AgentInfo(kind: "claude", state: .done, attention: true, needsUser: true, tier: .action)
        let legacyAction = AgentInfo(kind: "claude", state: .waiting, attention: true)
        let reviewDone = AgentInfo(kind: "claude", state: .done, since: 120, attention: true, turnStarted: 100, needsUser: false, tier: .review)
        let legacyDone = AgentInfo(kind: "claude", state: .done, attention: true)
        let mutedAction = AgentInfo(kind: "claude", state: .waiting, attention: true, muted: true, tier: .action)
        let settling = AgentInfo(kind: "claude", state: .done, attention: true, needsUser: true, settling: true, tier: .action)
        let passive = AgentInfo(kind: "claude", state: .running, attention: false, tier: .passive)

        XCTAssertEqual(
            AlertCoordinator.badgeCount(of: [actionWait, actionQuestion, legacyAction, reviewDone, legacyDone, mutedAction, settling, passive]),
            3,
            "badge counts Tier-1 action/needsYou only — never plain done, muted, or settling"
        )

        let now = Date(timeIntervalSince1970: 500)
        let machine = DaemonSettings(scrollbackLines: 2000, limits: .init(scrollbackLines: .init(min: 0, max: 50000, default: 2000)),
                                     minTurnSecs: 30, notifyMode: .smart)

        // Authoritative clothod 0.1.34 `agent.tier == .review` (e.g., short turn elevated by git_delta > 0
        // or by a watch_once that clothod auto-disarmed on rise) is trusted in smart mode.
        let disarmedPane = Pane(id: 10, cols: 80, rows: 24, watchOnce: false)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: reviewDone, pane: disarmedPane, machine: machine, now: now), .review)
        // Authoritative clothod 0.1.34 `agent.tier == .passive` stays passive.
        let daemonPassiveDone = AgentInfo(kind: "claude", state: .done, since: 110, attention: true,
                                          turnStarted: 100, needsUser: false, tier: .passive)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: daemonPassiveDone, machine: machine, now: now), .passive)

        // Legacy daemon (`agent.tier == nil`): 20s turn < minTurnSecs 30s -> suppressed to passive in smart mode.
        let legacyShortDone = AgentInfo(kind: "claude", state: .done, since: 120, attention: true,
                                        turnStarted: 100, needsUser: false, tier: nil)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: legacyShortDone, machine: machine, now: now), .passive)
        // Watch once overrides minTurnSecs for legacy done turns.
        let watchedPane = Pane(id: 1, cols: 80, rows: 24, watchOnce: true)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: legacyShortDone, pane: watchedPane, machine: machine, now: now), .review)
        // notify_done mode overrides minTurnSecs.
        let notifyDoneWs = Workspace(id: 1, name: "W", tabs: [], notifyMode: .notifyDone)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: legacyShortDone, workspace: notifyDoneWs, machine: machine, now: now), .review)
        // action_only suppresses authoritative review too, while keeping action.
        let actionOnlyPane = Pane(id: 2, cols: 80, rows: 24, notifyMode: .actionOnly)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: reviewDone, pane: actionOnlyPane, workspace: notifyDoneWs, machine: machine, now: now), .passive)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: actionWait, pane: actionOnlyPane, workspace: notifyDoneWs, machine: machine, now: now), .action)
        // muted or snoozed suppresses everything (including authoritative review & action).
        let mutedPane = Pane(id: 4, cols: 80, rows: 24, notifyMode: .muted)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: reviewDone, pane: mutedPane, machine: machine, now: now), .passive)
        let snoozedPane = Pane(id: 3, cols: 80, rows: 24, snoozeUntil: 900)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: actionWait, pane: snoozedPane, machine: machine, now: now), .passive)
        XCTAssertEqual(AlertCoordinator.effectiveTier(for: reviewDone, pane: snoozedPane, machine: machine, now: now), .passive)
    }

    func testEnrichedNoticeSubtitleWithAgentShortNameAndGitDelta() {
        let info = AgentInfo(kind: "claude", state: .done, message: "All green.", since: 340, attention: true,
                             turnStarted: 100, needsUser: false, tier: .review)
        let changes = PaneGit.Changes(uncommitted: .init(files: 4, added: 100, removed: 20),
                                      branch: .init(base: "main", commits: 1, files: 2, added: 28, removed: 12))
        let notice = AlertCoordinator.notice(info: info, machine: "devbox", workspace: "Platform",
                                             cwd: "/Users/me/clotho", tab: "tests", gitChanges: changes)
        XCTAssertEqual(notice.title, "Done · Platform › tests")
        XCTAssertEqual(notice.subtitle, "Claude · devbox · clotho · 4m · +128 \u{2212}32 · 6f")
        XCTAssertEqual(ChangeCountText.compact(changes), "+128 \u{2212}32 · 6f")
        XCTAssertEqual(ChangeCountText.compactDelta(changes), "+128 \u{2212}32")
    }

    @MainActor
    func testAlertSummaryHoldReleasesOnceOrDropsOnResolve() async throws {
        let key = AlertPaneKey(machine: "local", pane: 10)
        var current: AgentInfo? = AgentInfo(kind: "claude", state: .done, attention: true, summary: "raw", summaryPending: true)
        var posted: [String] = []
        var dropped: [AlertPaneKey] = []

        let hold = AlertSummaryHold(current: { _ in current }, post: { _, info in posted.append(info.summary ?? "") })
        hold.wait = 10
        hold.onDrop = { dropped.append($0) }

        hold.hold(key, state: .done)
        XCTAssertTrue(hold.isHolding(key))

        current = AgentInfo(kind: "claude", state: .done, attention: true, summary: "clean summary", summaryPending: false)
        hold.agentChanged(key, to: current)
        XCTAssertEqual(posted, ["clean summary"])
        XCTAssertFalse(hold.isHolding)

        // Resolve while held drops cleanly without posting.
        current = AgentInfo(kind: "claude", state: .waiting, attention: true, summaryPending: true)
        hold.hold(key, state: .waiting)
        hold.resolve(key)
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(dropped, [key])
    }

    // MARK: AgentDirectory

    func testAgentDirectoryDeterministicSortingWithNilSinceLast() {
        func snapshot(machine: String, panes: [(PaneID, AgentInfo)]) -> AgentDirectory.MachineSnapshot {
            let tabs = panes.map { Tab(id: $0.0, activePane: $0.0, layout: .pane($0.0)) }
            let ws = Workspace(id: 1, name: "W", tabs: tabs)
            let modelPanes = panes.map { Pane(id: $0.0, cols: 80, rows: 24, agent: $0.1) }
            return .init(machineID: machine, machineName: machine,
                         state: ModelState(workspaces: [ws], panes: modelPanes), features: [.paneKeys])
        }

        let s1 = snapshot(machine: "b", panes: [
            (1, AgentInfo(kind: "claude", state: .waiting, since: nil, attention: true)),
            (2, AgentInfo(kind: "claude", state: .waiting, since: 200, attention: true)),
            (3, AgentInfo(kind: "claude", state: .done, since: 300, attention: true, needsUser: false)),
            (4, AgentInfo(kind: "claude", state: .running, since: nil)),
        ])
        let s2 = snapshot(machine: "a", panes: [
            (10, AgentInfo(kind: "codex", state: .waiting, since: 100, attention: true)),
            (11, AgentInfo(kind: "codex", state: .waiting, since: 200, attention: true)),
            (12, AgentInfo(kind: "codex", state: .running, since: 500)),
            (13, AgentInfo(kind: "codex", state: .running, since: 400)),
        ])

        let dir = AgentDirectory.build(from: [s1, s2], activeOnly: true)
        // Needs you: oldest since first (100, then tie 200 broken by machine "a" < "b", then nil since LAST!)
        XCTAssertEqual(dir.needsYou.map(\.key), [
            AlertPaneKey(machine: "a", pane: 10),
            AlertPaneKey(machine: "a", pane: 11),
            AlertPaneKey(machine: "b", pane: 2),
            AlertPaneKey(machine: "b", pane: 1),
        ])
        // Working: newest since first (500, 400), nil since LAST!
        XCTAssertEqual(dir.working.map(\.key), [
            AlertPaneKey(machine: "a", pane: 12),
            AlertPaneKey(machine: "a", pane: 13),
            AlertPaneKey(machine: "b", pane: 4),
        ])
        XCTAssertEqual(dir.done.map(\.key), [AlertPaneKey(machine: "b", pane: 3)])
        XCTAssertEqual(dir.badgeCount, 4, "badge counts needsYou only, not done")

        // Cycling nextNeedsYou
        XCTAssertEqual(dir.nextNeedsYou(after: nil)?.key, AlertPaneKey(machine: "a", pane: 10))
        XCTAssertEqual(dir.nextNeedsYou(after: AlertPaneKey(machine: "a", pane: 10))?.key, AlertPaneKey(machine: "a", pane: 11))
        XCTAssertEqual(dir.nextNeedsYou(after: AlertPaneKey(machine: "b", pane: 1))?.key, AlertPaneKey(machine: "a", pane: 10))
    }

    // MARK: DecisionGuard

    func testDecisionGuardSettleInFlightStaleAndRetry() {
        var guardState = DecisionGuard()
        let t0 = Date(timeIntervalSince1970: 1000)

        guardState.show(requestID: "r1", now: t0, settleDelay: 0.5)
        XCTAssertTrue(guardState.isSettling(at: t0.addingTimeInterval(0.2)))
        XCTAssertFalse(guardState.canDecide(requestID: "r1", at: t0.addingTimeInterval(0.2)))
        XCTAssertFalse(guardState.beginDecision(requestID: "r1", decision: .allow, now: t0.addingTimeInterval(0.2)))

        // After 0.5s settle delay, decision succeeds.
        let t1 = t0.addingTimeInterval(0.5)
        XCTAssertTrue(guardState.canDecide(requestID: "r1", at: t1))
        XCTAssertTrue(guardState.beginDecision(requestID: "r1", decision: .allow, now: t1))
        XCTAssertFalse(guardState.canDecide(requestID: "r1", at: t1), "cannot double-submit while sending")

        // Transient error disables until retryDelay.
        guardState.finishDecision(requestID: "r1", error: BackendError(code: "disconnected", message: "offline"), now: t1, retryDelay: 3.0)
        XCTAssertFalse(guardState.canDecide(requestID: "r1", at: t1.addingTimeInterval(1.0)))
        XCTAssertTrue(guardState.canDecide(requestID: "r1", at: t1.addingTimeInterval(3.0)))

        // Stale error locks out this request permanently until a new request arrives.
        XCTAssertTrue(guardState.beginDecision(requestID: "r1", decision: .deny, now: t1.addingTimeInterval(3.0)))
        guardState.finishDecision(requestID: "r1", error: BackendError(code: "stale", message: "already answered"), now: t1.addingTimeInterval(3.1))
        XCTAssertEqual(guardState.phase, .stale(requestID: "r1"))
        XCTAssertFalse(guardState.canDecide(requestID: "r1", at: t1.addingTimeInterval(100)))

        // New request resets phase and re-arms settle window.
        let t2 = t1.addingTimeInterval(10)
        guardState.show(requestID: "r2", now: t2, settleDelay: 0.5)
        XCTAssertEqual(guardState.phase, .idle)
        XCTAssertFalse(guardState.canDecide(requestID: "r2", at: t2.addingTimeInterval(0.1)))
        XCTAssertTrue(guardState.canDecide(requestID: "r2", at: t2.addingTimeInterval(0.5)))

        // Focusing surface re-arms settle delay.
        let t3 = t2.addingTimeInterval(2.0)
        guardState.becameActive(now: t3, settleDelay: 0.5)
        XCTAssertFalse(guardState.canDecide(requestID: "r2", at: t3.addingTimeInterval(0.2)))
        XCTAssertTrue(guardState.canDecide(requestID: "r2", at: t3.addingTimeInterval(0.5)))
    }

    // MARK: AgentHistoryStore

    func testAgentHistoryStoreDeduplicatesInclusiveSinceBoundary() {
        var store = AgentHistoryStore()
        let e1 = AgentHistoryEntry(at: 100, event: "state", state: "running", source: "hook")
        let e2 = AgentHistoryEntry(at: 105, event: "state", state: "waiting", from: "running", message: "Need input", source: "hook")
        let e3 = AgentHistoryEntry(at: 105, event: "attention", source: "hook", attention: true)
        let e4 = AgentHistoryEntry(at: 110, event: "state", state: "done", from: "waiting", message: "All done", source: "hook")

        store.replace(with: AgentHistory(pane: 1, max: 200, entries: [e1, e2, e3]))
        XCTAssertEqual(store.entries.count, 3)
        XCTAssertEqual(store.lastTimestamp, 105)

        // Incremental poll with since=105 returns inclusive boundary entries [e2, e3] plus new e4.
        let added = store.merge(AgentHistory(pane: 1, max: 200, entries: [e2, e3, e4]))
        XCTAssertEqual(added, 1)
        XCTAssertEqual(store.entries, [e1, e2, e3, e4])

        // Re-merging identical poll adds 0.
        XCTAssertEqual(store.merge(AgentHistory(pane: 1, max: 200, entries: [e4])), 0)
        XCTAssertEqual(store.entries.count, 4)

        // Switching panes replaces cleanly.
        let other = AgentHistoryEntry(at: 200, event: "state", state: "starting")
        store.merge(AgentHistory(pane: 2, max: 200, entries: [other]))
        XCTAssertEqual(store.pane, 2)
        XCTAssertEqual(store.entries, [other])

        // Formatting preserves plain text for OSC entries and strips Markdown for hooks.
        let osc = AgentHistoryEntry(at: 1, event: "state", state: "waiting", message: "**bold** [x](http://example.invalid)", source: "osc")
        XCTAssertEqual(AgentHistoryStore.describe(osc).detail, "**bold** [x](http://example.invalid) (from a terminal notification)")
        let hooked = AgentHistoryEntry(at: 1, event: "state", state: "waiting", message: "**bold**", source: "hook")
        XCTAssertEqual(AgentHistoryStore.describe(hooked).detail, "bold (from hook)")
    }
}
