import ClothoKit
import CryptoKit
import SwiftUI
@testable import Clotho
import UIKit
import UserNotifications
import XCTest

/// Phase 1 unit tests: zero-noise v2 push pipeline, encrypted `/v1/clear`, `ny` reconciliation,
/// foreground suppression, policy/push-log/hooks helpers, calm navigation, QuickReply, DecisionGuard,
/// Glance Mode, and 390pt 2-layer KeyBar.
final class Phase1Tests: XCTestCase {
    private let machineA = UUID(uuidString: "00000000-0000-0000-0000-00000000C10D")!
    private let machineB = UUID(uuidString: "00000000-0000-0000-0000-00000000C20E")!
    private var labelA: String { PushLabel.make(machine: machineA, name: "devbox") }
    private var labelB: String { PushLabel.make(machine: machineB, name: "studio") }

    // MARK: - v2 Push Decryption, Top-Level `cid` AAD, Interruption Level & Batch

    func testDecryptV2UsesTopLevelCidAADAndSetsRichFields() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let collapse = PushLabel.collapseID(label: labelA, pane: 7)
        let alert = PushAlert(
            v: 2, m: labelA, p: 7, k: "claude", s: "waiting",
            msg: "Which database should I use?", t: 1_761_512_345,
            w: "Platform", wid: 3, tb: "api-server", pj: "clotho",
            d: 245, nu: true, tr: "a", src: "hook", replyable: true,
            gc: "+128 −32 · 6f", choices: ["Postgres", "SQLite"], ny: [7, 9]
        )
        let sealed = try PushAlert.seal(alert, collapseID: collapse, to: key.publicKey)

        // Top-level `cid` wins even when `threadIdentifier` differs (new relay decouples AAD from thread-id).
        let content = UNMutableNotificationContent()
        content.sound = .default
        content.threadIdentifier = "unrelated-thread-id"
        content.userInfo = ["e": sealed, "cid": collapse]

        let result = try XCTUnwrap(PushAlert.decryptWithPayload(content, key: key))
        XCTAssertEqual(result.target.machine, machineA)
        XCTAssertEqual(result.target.name, "devbox")
        XCTAssertEqual(result.payload.needsYouPanes, [7, 9])
        XCTAssertEqual(result.payload.choices, ["Postgres", "SQLite"])

        let out = result.content
        XCTAssertEqual(out.title, "Platform › api-server")
        XCTAssertEqual(out.subtitle, "Claude · devbox · clotho · 4m · +128 −32 · 6f")
        XCTAssertEqual(out.body, "Which database should I use?")
        XCTAssertEqual(out.interruptionLevel, .timeSensitive)
        XCTAssertEqual(out.threadIdentifier, "\(machineA.uuidString)/3")
        XCTAssertEqual(out.categoryIdentifier, AlertActions.questionCategory)
        XCTAssertEqual(out.userInfo["choices"] as? [String], ["Postgres", "SQLite"])
        XCTAssertEqual(out.userInfo["tier"] as? String, AlertTier.action.rawValue)
        XCTAssertNil(out.userInfo["e"], "ciphertext must be stripped after decrypt")
        XCTAssertNil(out.userInfo["cid"], "cid must be stripped after decrypt")
    }

    func testDecryptV2ReviewPassiveVsActiveAndBatchSuffix() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let collapse = PushLabel.collapseID(label: labelA, pane: 4)
        let batch = [
            PushBatchItem(pane: 4, tab: "api", kind: "claude", summary: "API tests pass"),
            PushBatchItem(pane: 5, tab: "web", kind: "codex", summary: "Web build ok"),
            PushBatchItem(pane: 6, tab: "ios", kind: "claude", summary: "iOS lint clean"),
        ]
        let alert = PushAlert(
            v: 2, m: labelA, p: 4, k: "claude", s: "done",
            msg: "All tests pass.", t: 1_761_512_345,
            w: "Platform", wid: 2, tb: "api", nu: false,
            tr: "r", src: "hook", replyable: true, ny: [], batch: batch
        )
        let sealed = try PushAlert.seal(alert, collapseID: collapse, to: key.publicKey)

        // Silent review from relay (no sound, passive interruption).
        let silent = UNMutableNotificationContent()
        silent.sound = nil
        silent.interruptionLevel = .passive
        silent.userInfo = ["e": sealed, "cid": collapse]
        let silentOut = try XCTUnwrap(PushAlert.decryptWithPayload(silent, key: key)).content
        XCTAssertEqual(silentOut.interruptionLevel, .passive)
        XCTAssertNil(silentOut.sound)
        XCTAssertEqual(silentOut.categoryIdentifier, AlertActions.reviewCategory)
        XCTAssertEqual(silentOut.body, "All tests pass. (+2 more finished)")

        // Opted-in active review (watch_once / notify_done: relay sets sound + active).
        let active = UNMutableNotificationContent()
        active.sound = .default
        active.interruptionLevel = .active
        active.userInfo = ["e": sealed, "cid": collapse]
        let activeOut = try XCTUnwrap(PushAlert.decryptWithPayload(active, key: key)).content
        XCTAssertEqual(activeOut.interruptionLevel, .active)
        XCTAssertNotNil(activeOut.sound)
    }

    func testDecryptV2RespectsExplicitSourceAndReplyableFlags() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let collapse = PushLabel.collapseID(label: labelA, pane: 8)
        // Even with kind="claude", `src: "osc"` renders plain text and `replyable: false` suppresses reply category.
        let alert = PushAlert(
            v: 2, m: labelA, p: 8, k: "claude", s: "waiting",
            msg: "**keep raw** `code`", t: 1_761_512_345,
            w: "W", wid: 1, tb: "T", nu: true, tr: "a", src: "osc", replyable: false
        )
        let content = UNMutableNotificationContent()
        content.userInfo = ["e": try PushAlert.seal(alert, collapseID: collapse, to: key.publicKey), "cid": collapse]
        let out = try XCTUnwrap(PushAlert.decrypt(content, key: key))
        XCTAssertEqual(out.body, "**keep raw** `code`")
        XCTAssertEqual(out.categoryIdentifier, "")
    }

    // MARK: - `ny` Reconciliation, `AgentsSummary`, `DeliveredAlertMatcher` & `/v1/clear`

    func testAgentsSummaryReconcilingAndTotalBadgeCount() {
        let a1 = AgentsSummary.Agent(machine: machineA, machineName: "devbox", pane: 1, workspace: "W", kind: "claude", state: "waiting", since: 100, needsUser: true)
        let a2 = AgentsSummary.Agent(machine: machineA, machineName: "devbox", pane: 2, workspace: "W", kind: "claude", state: "waiting", since: 110, needsUser: true)
        let b1 = AgentsSummary.Agent(machine: machineB, machineName: "studio", pane: 9, workspace: "App", kind: "codex", state: "waiting", since: 120, needsUser: true)
        let initial = AgentsSummary(updated: 120, agents: [a1, a2, b1])
        XCTAssertEqual(initial.totalBadgeCount, 3)

        // Machine A reports ny=[2, 3] with arriving pane 3: pane 1 is pruned, machine B stays intact, total = 2 + 1 = 3.
        let a3 = AgentsSummary.Agent(machine: machineA, machineName: "devbox", pane: 3, workspace: "W", kind: "claude", state: "waiting", since: 130, needsUser: true)
        let reconciled = initial.reconciling(machine: machineA, needsYouPanes: [2, 3], adding: a3, now: 130)
        XCTAssertEqual(Set(reconciled.agents.filter { $0.machine == machineA }.map(\.pane)), [2, 3])
        XCTAssertEqual(reconciled.agents.filter { $0.machine == machineB }.map(\.pane), [9])
        XCTAssertEqual(reconciled.totalBadgeCount, 3)

        // Plain Done arriving with ny=[2, 3] does NOT increase badge count.
        let done4 = AgentsSummary.Agent(machine: machineA, machineName: "devbox", pane: 4, workspace: "W", kind: "claude", state: "done", since: 140, needsUser: false)
        let withDone = reconciled.reconciling(machine: machineA, needsYouPanes: [2, 3], adding: done4, now: 140)
        XCTAssertEqual(withDone.totalBadgeCount, 3)

        // When a fresh Tier-1 action arrives on pane 2 with ny=[2], stale Tier-1 pane 3 IS pruned while
        // unread Tier-2 review (plain done) on pane 4 MUST survive!
        let freshAction = AgentsSummary.Agent(machine: machineA, machineName: "devbox", pane: 2, workspace: "W", kind: "claude", state: "waiting", since: 145, needsUser: true)
        let afterNextAction = withDone.reconciling(machine: machineA, needsYouPanes: [2], adding: freshAction, now: 145)
        XCTAssertTrue(afterNextAction.agents.contains { $0.machine == machineA && $0.pane == 4 },
                      "unread Tier-2 review entry on pane 4 must survive ny=[2] reconciliation")
        XCTAssertFalse(afterNextAction.agents.contains { $0.machine == machineA && $0.pane == 3 },
                       "stale Tier-1 entry on pane 3 must be pruned when absent from ny")
        XCTAssertEqual(afterNextAction.totalBadgeCount, 2, "1 Tier-1 on machine A + 1 on machine B (review excluded)")

        // Removing plain Done does NOT decrement Tier-1 count; removing waiting pane 2 DOES decrement it.
        let afterRemoveDone = afterNextAction.removing(machine: machineA, pane: 4, now: 146)
        XCTAssertEqual(afterRemoveDone.totalBadgeCount, 2)
        let afterRemoveAction = afterRemoveDone.removing(machine: machineA, pane: 2, now: 147)
        XCTAssertEqual(afterRemoveAction.totalBadgeCount, 1)
    }

    func testDeliveredAlertMatcherStaleAndClearIdentifiers() {
        let delivered: [(identifier: String, userInfo: [AnyHashable: Any])] = [
            ("apns-uuid-1", ["machine": machineA.uuidString, "pane": NSNumber(value: 1), "tier": "action"]),
            ("apns-uuid-2", ["machine": machineA.uuidString, "pane": NSNumber(value: 2), "tier": "action"]),
            ("apns-uuid-review", ["machine": machineA.uuidString, "pane": NSNumber(value: 3), "tier": "review"]),
            ("apns-uuid-other", ["machine": machineB.uuidString, "pane": NSNumber(value: 1), "tier": "action"]),
            (AlertCoordinator.notificationIdentifier(machine: machineA.uuidString, pane: 4), [:]),
        ]

        // Full live attention reconciliation (`tier1Only: false`) removes any pane not in keepPanes except exceptPane.
        let stale = Set(DeliveredAlertMatcher.staleIdentifiers(delivered: delivered, machine: machineA, keepPanes: [2], exceptPane: 3))
        XCTAssertEqual(stale, ["apns-uuid-1", AlertCoordinator.notificationIdentifier(machine: machineA.uuidString, pane: 4)])

        // NSE `ny` piggyback reconciliation (`tier1Only: true`): an action alert arriving on pane 2 with ny=[2]
        // prunes stale action pane 1 and canonical pane 4, while PRESERVING unread Tier-2 review alert on pane 3.
        let staleTier1 = Set(DeliveredAlertMatcher.staleIdentifiers(
            delivered: delivered,
            machine: machineA,
            keepPanes: [2],
            exceptPane: 2,
            tier1Only: true
        ))
        XCTAssertEqual(staleTier1, ["apns-uuid-1", AlertCoordinator.notificationIdentifier(machine: machineA.uuidString, pane: 4)])
        XCTAssertFalse(staleTier1.contains("apns-uuid-review"), "unread review alert on pane 3 must survive ny=[2]")

        let cleared = Set(DeliveredAlertMatcher.clearIdentifiers(
            delivered: delivered,
            machine: machineA,
            machineLabel: labelA,
            cleared: [1],
            needsYouPanes: [2]
        ))
        XCTAssertTrue(cleared.contains("apns-uuid-1"))
        XCTAssertTrue(cleared.contains(AlertCoordinator.notificationIdentifier(machine: machineA.uuidString, pane: 1)))
        XCTAssertTrue(cleared.contains(PushLabel.collapseID(label: labelA, pane: 1)))
        XCTAssertFalse(cleared.contains("apns-uuid-2"), "still active in ny")
        XCTAssertFalse(cleared.contains("apns-uuid-review"), "review tier kept unless explicitly cleared")
        XCTAssertFalse(cleared.contains("apns-uuid-other"), "other machine untouched")
    }

    func testPushClearHandlerDecryptsAndReconciles() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let clearCid = PushLabel.clearCollapseID(label: labelA)
        let payload = PushClearPayload(machine: labelA, cleared: [7], needsYouPanes: [9])
        let sealed = try PushCrypto.seal(payload, collapseID: clearCid, to: key.publicKey)

        let summary = AgentsSummary(updated: 100, agents: [
            .init(machine: machineA, machineName: "devbox", pane: 7, workspace: "W", kind: "claude", state: "waiting", since: 90, needsUser: true),
            .init(machine: machineA, machineName: "devbox", pane: 9, workspace: "W", kind: "claude", state: "waiting", since: 95, needsUser: true),
            .init(machine: machineB, machineName: "studio", pane: 2, workspace: "App", kind: "codex", state: "waiting", since: 98, needsUser: true),
        ])

        let outcome = try XCTUnwrap(PushClearHandler.decodeAndReconcile(
            userInfo: ["aps": ["content-available": 1], "e": sealed, "cid": clearCid],
            key: key,
            summary: summary,
            now: 200
        ))
        XCTAssertEqual(outcome.machine, machineA)
        XCTAssertEqual(outcome.payload.cleared, [7])
        XCTAssertEqual(outcome.payload.needsYouPanes, [9])
        XCTAssertEqual(outcome.badgeCount, 2, "1 remaining on machine A + 1 on machine B")
        XCTAssertFalse(outcome.updatedSummary.agents.contains { $0.machine == machineA && $0.pane == 7 })
        XCTAssertTrue(outcome.updatedSummary.agents.contains { $0.machine == machineA && $0.pane == 9 })

        // Rejects wrong cid, wrong key, missing cid, and non-clear alert payloads.
        XCTAssertNil(PushClearHandler.decodeAndReconcile(userInfo: ["e": sealed, "cid": "00000000000000000000000000000000"], key: key, summary: summary))
        XCTAssertNil(PushClearHandler.decodeAndReconcile(userInfo: ["e": sealed, "cid": clearCid], key: Curve25519.KeyAgreement.PrivateKey(), summary: summary))
        XCTAssertNil(PushClearHandler.decodeAndReconcile(userInfo: ["e": sealed], key: key, summary: summary))

        let alertCollapse = PushLabel.collapseID(label: labelA, pane: 7)
        let alertSealed = try PushAlert.seal(PushAlert(m: labelA, p: 7, k: "claude", s: "waiting", t: 100), collapseID: alertCollapse, to: key.publicKey)
        XCTAssertNil(PushClearHandler.decodeAndReconcile(userInfo: ["e": alertSealed, "cid": alertCollapse], key: key, summary: summary))
    }

    @MainActor
    func testPushRegistrarDonePushPreferencePersists() {
        let original = PushRegistrar.shared.donePush
        defer { PushRegistrar.shared.donePush = original }
        PushRegistrar.shared.donePush = .never
        XCTAssertEqual(UserDefaults.standard.string(forKey: "PushDonePreference"), DonePushPreference.never.rawValue)
        PushRegistrar.shared.donePush = .always
        XCTAssertEqual(PushRegistrar.shared.donePush, .always)
        PushRegistrar.shared.donePush = .auto
        XCTAssertEqual(PushRegistrar.shared.donePush, .auto)
    }

    // MARK: - Foreground Banner Suppression & 3-Tier Filtering

    @MainActor
    func testAgentNotifierThreeTierAndActivePaneSuppression() throws {
        let machine = Machine(id: machineA, name: "devbox", host: "devbox", user: "user")
        let changes = PaneGit.Changes(uncommitted: .init(files: 2, added: 12, removed: 3))
        let place = AgentNotifier.Place(workspace: "Platform", workspaceID: 3, tab: "api", gitChanges: changes)

        // Tier-3 passive agent (explicit daemon tier) -> no banner.
        let passive = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":false,"tier":"passive"}"#.utf8)
        )
        XCTAssertNil(AgentNotifier.banner(machine: machine, pane: 7, place: place, before: nil, after: passive))

        // Action-only machine policy suppresses review done turns while allowing action turns.
        let actionOnly = try JSONDecoder().decode(
            DaemonSettings.self,
            from: Data(#"{"scrollback_lines":2000,"limits":{"scrollback_lines":{"min":0,"max":50000,"default":2000}},"notify_mode":"action_only"}"#.utf8)
        )
        let done = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"kind":"claude","state":"done","source":"hook","attention":true,"needs_user":false,"message":"All pass"}"#.utf8)
        )
        XCTAssertNil(AgentNotifier.banner(machine: machine, pane: 7, place: place, before: nil, after: done, settings: actionOnly))

        // Action turn -> .timeSensitive + enriched subtitle with agent short name and git delta.
        let waiting = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"needs_user":true,"message":"Which branch?"}"#.utf8)
        )
        let actionBanner = try XCTUnwrap(AgentNotifier.banner(machine: machine, pane: 7, place: place, before: nil, after: waiting, settings: actionOnly))
        XCTAssertEqual(actionBanner.content.interruptionLevel, .timeSensitive)
        XCTAssertEqual(actionBanner.content.subtitle, "Claude · devbox · +12 −3 · 2f")

        // Watch-once escalates review turn to .active with sound.
        var watchedPane = Pane(id: 7, cols: 80, rows: 24)
        watchedPane.watchOnce = true
        let watchedBanner = try XCTUnwrap(AgentNotifier.banner(machine: machine, pane: 7, place: place, before: nil, after: done, paneModel: watchedPane))
        XCTAssertEqual(watchedBanner.content.interruptionLevel, .active)
        XCTAssertNotNil(watchedBanner.content.sound)

        // Active-pane suppression check + owner-token lifecycle: overlapping appear-then-disappear must NOT
        // wipe the newly-appeared pane's active state (e.g. iPad detail switch or Quick Open replacement).
        let prevActive = AgentNotifier.shared.activePane
        defer { AgentNotifier.shared.activePane = prevActive }
        let connections = Connections()
        let ownerA = UUID()
        let ownerB = UUID()
        connections.setActivePane(machine: machineA, pane: 7, owner: ownerA)
        XCTAssertTrue(AgentNotifier.shared.isShowingPane(machine: machineA, pane: 7))
        XCTAssertFalse(AgentNotifier.shared.isShowingPane(machine: machineA, pane: 8))
        XCTAssertFalse(AgentNotifier.shared.isShowingPane(machine: machineB, pane: 7))

        // Pane B appears BEFORE Pane A disappears: Pane A's disappear must not clear Pane B!
        connections.setActivePane(machine: machineA, pane: 9, owner: ownerB)
        connections.clearActivePane(owner: ownerA)
        XCTAssertEqual(connections.activePane?.machine, machineA)
        XCTAssertEqual(connections.activePane?.pane, 9)
        XCTAssertTrue(AgentNotifier.shared.isShowingPane(machine: machineA, pane: 9))

        // Pane B disappears -> clears cleanly.
        connections.clearActivePane(owner: ownerB)
        XCTAssertNil(connections.activePane)
        XCTAssertFalse(AgentNotifier.shared.isShowingPane(machine: machineA, pane: 9))
    }

    func testLockScreenSensitiveActionsRequireAuthentication() throws {
        let byCategory = Dictionary(uniqueKeysWithValues: AlertActions.categories.map { ($0.identifier, $0.actions) })
        let permission = try XCTUnwrap(byCategory[AlertActions.permissionCategory])
        let question = try XCTUnwrap(byCategory[AlertActions.questionCategory])
        let review = try XCTUnwrap(byCategory[AlertActions.reviewCategory])
        let legacyReply = try XCTUnwrap(byCategory[AlertActions.replyCategory])

        for actions in [permission, question, review, legacyReply] {
            for action in actions where [AlertActions.allow, AlertActions.reply, AlertActions.denyWithReason].contains(action.identifier) {
                XCTAssertTrue(action.options.contains(.authenticationRequired),
                              "Lock Screen action \(action.identifier) must require authentication")
            }
        }
    }

    // MARK: - Calm Navigation, QuickReply, History & DecisionGuard

    func testNavigatorDefaultsToAgentsOutsideUITesting() {
        XCTAssertEqual(Navigator.defaultTab(uiTesting: false, startTab: nil, savedTab: nil), .agents)
        XCTAssertEqual(Navigator.defaultTab(uiTesting: false, startTab: nil, savedTab: "machines"), .machines)
        XCTAssertEqual(Navigator.defaultTab(uiTesting: false, startTab: nil, savedTab: "settings"), .settings)
        XCTAssertEqual(Navigator.defaultTab(uiTesting: true, startTab: nil, savedTab: nil), .machines)
        XCTAssertEqual(Navigator.defaultTab(uiTesting: true, startTab: "agents", savedTab: nil), .agents)
    }

    @MainActor
    func testNavigatorInteractiveSelectionNormalizesZeroPaneAndClearsOnSidebarSwitch() {
        let nav = Navigator()
        nav.regular = true
        nav.open(.pane(machineA, 5, 0), interactive: true)
        XCTAssertNil(nav.initialPane, "pane 0 sentinel must normalize to nil")
        XCTAssertTrue(nav.isInteractiveSelection(.tab(machineA, 5)))
        // Switching to an existing sidebar tab must clear interactive mode so existing panes open in Glance Mode.
        nav.selection = .tab(machineA, 6)
        XCTAssertFalse(nav.isInteractiveSelection(.tab(machineA, 6)))
        XCTAssertFalse(nav.isInteractiveSelection(.tab(machineA, 5)))
    }

    func testQuickReplyChoicesExtraction() throws {
        // Structured AskUserQuestion choices take precedence.
        let askUser = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"kind":"claude","state":"waiting","source":"hook","attention":true,"choices":["Postgres","SQLite"]}"#.utf8)
        )
        XCTAssertEqual(QuickReplyChoices.extract(from: askUser).map(\.label), ["Postgres", "SQLite"])

        // Numbered list in waiting message exposes 1/2/3/Enter/Esc.
        let numbered = AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Choose:\n1. Fast\n2. Thorough", attention: true)
        XCTAssertEqual(QuickReplyChoices.extract(from: numbered).map(\.label), ["1", "2", "3", "Enter", "Esc"])

        // Freeform question without numbered list shows NO bogus 1/2/3 buttons.
        let freeform = AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "What API name do you prefer?", attention: true)
        XCTAssertTrue(QuickReplyChoices.extract(from: freeform).isEmpty)

        // Finished (done) turn never shows bogus numbered choices even if the summary has numbered points.
        let doneNumbered = AgentInfo(kind: "claude", state: .done, source: "hook", message: "Completed:\n1. Built\n2. Tested", attention: true)
        XCTAssertTrue(QuickReplyChoices.extract(from: doneNumbered).isEmpty)
    }

    func testAgentHistoryStoreDeduplicatesInclusiveSinceBoundary() throws {
        let first = try JSONDecoder().decode(
            AgentHistory.self,
            from: Data(#"{"pane":7,"max":200,"entries":[{"at":100,"event":"state","state":"running"},{"at":105,"event":"state","state":"done","message":"All pass"}]}"#.utf8)
        )
        let overlapping = try JSONDecoder().decode(
            AgentHistory.self,
            from: Data(#"{"pane":7,"max":200,"entries":[{"at":105,"event":"state","state":"done","message":"All pass"},{"at":110,"event":"state","state":"waiting","message":"Next?"}]}"#.utf8)
        )
        var store = AgentHistoryStore()
        store.replace(with: first)
        XCTAssertEqual(store.lastTimestamp, 105)
        store.merge(overlapping)
        XCTAssertEqual(store.entries.count, 3, "boundary entry at timestamp 105 must not duplicate")
        XCTAssertEqual(store.entries.map(\.at), [100, 105, 110])
    }

    @MainActor
    func testDecisionGuardModelBlocksAccidentalTapDuringSettleWindow() async {
        let guardModel = DecisionGuardModel()
        guardModel.sync(requestID: "req-1", settleDelay: 0.25)
        XCTAssertTrue(guardModel.isSettling)
        XCTAssertFalse(guardModel.canDecide(requestID: "req-1"))
        XCTAssertFalse(guardModel.begin(requestID: "req-1", decision: .allow))

        try? await Task.sleep(nanoseconds: 320_000_000)
        XCTAssertFalse(guardModel.isSettling)
        XCTAssertTrue(guardModel.canDecide(requestID: "req-1"))

        // Returning from background / unlocking (`becameActive`) must re-arm the accidental-tap settle window.
        guardModel.becameActive(settleDelay: 0.25)
        XCTAssertTrue(guardModel.isSettling)
        XCTAssertFalse(guardModel.canDecide(requestID: "req-1"))
        try? await Task.sleep(nanoseconds: 320_000_000)
        XCTAssertFalse(guardModel.isSettling)
        XCTAssertTrue(guardModel.canDecide(requestID: "req-1"))

        XCTAssertTrue(guardModel.begin(requestID: "req-1", decision: .allow))
        XCTAssertFalse(guardModel.canDecide(requestID: "req-1"), "single-flight lock while sending")
        guardModel.finish(requestID: "req-1", error: nil)
    }

    // MARK: - Policy, Push Log & Remote Hooks Helpers

    func testMinTurnChoicesValuesAndLabels() throws {
        let range = try JSONDecoder().decode(DaemonSettings.Range.self, from: Data(#"{"min":0,"max":300,"default":30}"#.utf8))
        XCTAssertEqual(MinTurnChoices.values(current: 45, range: range), [0, 10, 15, 30, 45, 60, 120, 300])
        XCTAssertEqual(MinTurnChoices.label(0, default: 30), "Off (alert all)")
        XCTAssertEqual(MinTurnChoices.label(30, default: 30), "30s (default)")
        XCTAssertEqual(MinTurnChoices.label(120, default: 30), "2m")
    }

    @MainActor
    func testPushLogFormatAndTargetResolution() throws {
        let sentSilent = try JSONDecoder().decode(
            PushDecisionEntry.self,
            from: Data(#"{"at":100,"decision":"sent","pane":7,"agent":"claude","state":"done","label":"done","tier":"review","silent":true,"devices":1}"#.utf8)
        )
        XCTAssertEqual(PushLogFormat.decision(sentSilent), "Sent (silent)")
        XCTAssertEqual(PushLogFormat.target(sentSilent, in: nil), "Pane 7 · Claude (done)")
        XCTAssertEqual(PushLogFormat.reason(sentSilent), "1 device")
        XCTAssertEqual(PushLogFormat.tier(sentSilent), "review")

        let cleared = try JSONDecoder().decode(
            PushDecisionEntry.self,
            from: Data(#"{"at":105,"decision":"cleared","pane":7,"agent":"-","state":"clear","label":"unknown","tier":"unknown","reason":"acknowledged","devices":2}"#.utf8)
        )
        XCTAssertEqual(PushLogFormat.decision(cleared), "Cleared")
        XCTAssertEqual(PushLogFormat.target(cleared, in: nil), "Pane 7")
        XCTAssertEqual(PushLogFormat.reason(cleared), "acknowledged · 2 devices")
        XCTAssertNil(PushLogFormat.tier(cleared))
    }

    func testRemoteHooksHelperAndConfirmationFiles() throws {
        let hooks = try JSONDecoder().decode([AgentHookStatus].self, from: Data("""
        [
            {"agent":"claude","status":"not_installed","installed":false,"up_to_date":false,"file":"~/.claude/settings.json","dir_exists":true},
            {"agent":"codex","status":"outdated","installed":true,"up_to_date":false,"file":"~/.codex/config.toml","dir_exists":true},
            {"agent":"antigravity","status":"conflict","installed":false,"up_to_date":false,"file":"~/.gemini/config/hooks.json","dir_exists":true}
        ]
        """.utf8))

        XCTAssertEqual(RemoteHooksHelper.statusLabel(for: hooks[0]).text, "Not Installed")
        XCTAssertEqual(RemoteHooksHelper.statusLabel(for: hooks[1]).text, "Update Available")
        XCTAssertEqual(RemoteHooksHelper.statusLabel(for: hooks[2]).text, "Conflict")

        let installable = RemoteHooksHelper.installableTargets(from: hooks)
        XCTAssertEqual(installable.map(\.agent), ["claude", "codex"], "conflicts are never batch-installed")
        XCTAssertEqual(RemoteHooksHelper.summary(hooks), "1 update available")
        XCTAssertFalse(RemoteHooksHelper.shouldSuggestSetup(hooks), "codex is already installed")
        XCTAssertTrue(RemoteHooksHelper.shouldSuggestSetup([hooks[0]]), "present agent dir with zero hooks suggests setup")

        let installConfirm = HookConfirmAction(operation: .install, targets: installable)
        XCTAssertEqual(installConfirm.files, ["~/.claude/settings.json", "~/.codex/config.toml"])
        XCTAssertEqual(installConfirm.buttonTitle, "Install Hooks")

        let updateConfirm = HookConfirmAction(operation: .install, targets: [hooks[1]])
        XCTAssertEqual(updateConfirm.buttonTitle, "Update Hooks")

        let uninstallConfirm = HookConfirmAction(operation: .uninstall, targets: [hooks[1]])
        XCTAssertEqual(uninstallConfirm.files, ["~/.codex/config.toml"])
        XCTAssertEqual(uninstallConfirm.buttonTitle, "Uninstall Hooks")
    }

    // MARK: - Glance Mode & 390pt Compact 2-Layer KeyBar

    @MainActor
    func testGlanceModeSuppressesFirstResponderAndFocusUntilEngaged() {
        let terminal = PaneTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        XCTAssertTrue(terminal.glanceMode)
        XCTAssertFalse(terminal.canBecomeFirstResponder, "Glance Mode must not auto-focus keyboard")
        terminal.glanceMode = false
        XCTAssertTrue(terminal.canBecomeFirstResponder)

        let backend = ClothodBackend(configuration: .init(transport: StubTransport()))
        let store = ModelStore(backend: backend)
        let pane = Pane(id: 1, cols: 120, rows: 40)
        let host = PaneHostView(pane: pane, store: store)
        var focusCount = 0
        var glanceEvents: [Bool] = []
        host.onFocusSent = { focusCount += 1 }
        host.onGlanceModeChange = { glanceEvents.append($0) }

        XCTAssertTrue(host.glanceMode)
        XCTAssertNil(host.sentViewport)

        host.engageInteractive(showKeyboard: false)
        XCTAssertFalse(host.glanceMode)
        XCTAssertEqual(glanceEvents, [false])

        host.enterGlanceMode()
        XCTAssertTrue(host.glanceMode)
        XCTAssertEqual(glanceEvents, [false, true])
        XCTAssertEqual(focusCount, 0, "no immediate focusPane fired without live connection")
    }

    @MainActor
    func testKeyBarFitsAllEssentialsOn390ptWithoutScrolling() {
        let bar = KeyBar(frame: CGRect(x: 0, y: 0, width: 390, height: KeyBar.height))
        bar.setNeedsLayout()
        bar.layoutIfNeeded()

        XCTAssertFalse(bar.isShowingSecondaryLayer)
        let essentials = bar.essentialButtons
        // Esc, Ctrl, Tab, Up, Down, Left, Right, Newline, Paste, More, Hide = 11 controls across 7 essential groups + toggle.
        XCTAssertEqual(essentials.count, 11)

        var previousMaxX: CGFloat = -1
        for button in essentials {
            let rect = button.convert(button.bounds, to: bar)
            XCTAssertGreaterThan(rect.width, 18, "\(button.accessibilityIdentifier ?? "?") too narrow: \(rect)")
            XCTAssertGreaterThanOrEqual(rect.height, 40, "\(button.accessibilityIdentifier ?? "?") too short: \(rect)")
            XCTAssertGreaterThanOrEqual(rect.minX, 0, "\(button.accessibilityIdentifier ?? "?") clipped left: \(rect)")
            XCTAssertLessThanOrEqual(rect.maxX, 390.5, "\(button.accessibilityIdentifier ?? "?") overflowed 390pt: \(rect)")
            XCTAssertGreaterThanOrEqual(rect.minX + 0.5, previousMaxX, "\(button.accessibilityIdentifier ?? "?") overlaps previous key")
            previousMaxX = rect.maxX
        }

        let ctrl = essentials.first { $0.accessibilityIdentifier == "key.ctrl" } as? UIButton
        XCTAssertNotNil(ctrl?.menu, "Ctrl offers quick ^C/^D/^Z/^L menu")
        let paste = essentials.first { $0.accessibilityIdentifier == "key.paste" }
        XCTAssertTrue(paste is UIPasteControl, "Paste uses native UIPasteControl for zero-dialog single clipboard read")

        // Layer 2: symbols (| ~ / - \ "), Copy Text, Prev/Next Command, Photo Paste, Snippets/History, and Back toggle fit within 390pt.
        bar.toggleLayer()
        bar.setNeedsLayout()
        bar.layoutIfNeeded()
        XCTAssertTrue(bar.isShowingSecondaryLayer)
        XCTAssertGreaterThanOrEqual(bar.secondaryButtons.count, 12)
        for button in bar.secondaryButtons {
            let rect = button.convert(button.bounds, to: bar)
            XCTAssertGreaterThan(rect.width, 18, "layer 2 \(button.accessibilityIdentifier ?? "?") width \(rect)")
            XCTAssertLessThanOrEqual(rect.maxX, 390.5, "layer 2 \(button.accessibilityIdentifier ?? "?") overflowed 390pt: \(rect)")
        }
    }

    // MARK: - GitStrip Changes & Multi-Tab Page Dots

    @MainActor
    func testGitStripRendersChangesAndTabPageDots() throws {
        let git = PaneGit(
            repo: "clotho", branch: "ios/phase1", head: "a1b2c3d",
            changes: PaneGit.Changes(uncommitted: .init(files: 6, added: 128, removed: 32))
        )
        let view = GitStrip(git: git, tabCount: 3, tabIndex: 1)
            .frame(width: 390)
            .background(Color(.systemBackground))
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertEqual(image.size.height, GitStrip.height)

        let pager = TabPagerStrip(tabCount: 3, tabIndex: 1) { _ in }
            .frame(width: 390)
        let pagerImage = try XCTUnwrap(ImageRenderer(content: pager).uiImage)
        XCTAssertEqual(pagerImage.size.height, 22)
    }
}

/// Minimal disconnected `ClothodTransport` stub for instantiating `ModelStore` in pure UIKit unit tests.
private final class StubTransport: ClothodTransport {
    var name: String { "stub" }
    var maxReconnectDelay: TimeInterval { 5 }
    var heartbeatInterval: TimeInterval? { nil }
    func open(progress: @escaping @Sendable (String) -> Void) throws -> ByteStream {
        throw CancellationError()
    }
}
