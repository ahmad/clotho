import AppKit
import ClothoFake
import ClothoKit
import UserNotifications
import XCTest
@testable import Clotho

/// Phase 1 macOS polish & signal-only notifications tests:
/// - Notification auto-clear on `agent.resolved` and attention drop
/// - Tier-1-only Dock badge (never plain `review`/`done`)
/// - Banner delivery (`threadIdentifier`, `.active` vs `.passive` — never `.timeSensitive` — and empty entitlements)
/// - Upgraded notification categories (`agent.permission`, `agent.question`, `agent.review`)
/// - Screen-lock `UserPresence` (`focused`, `present`, `away`, `reportAway`)
/// - Mute-gated `bell`
/// - New triage/navigation hotkeys (`⇧⌘J`, `⇧⌘E`, `⌥⌘1/2/3`, `⇧⌘Z` Zen Mode, `⇧⌘P` Command Palette)
/// - `ShortcutsOverlay` UIScale + AskBar/Overview documentation
/// - `AskBar` Deny-with-Reason (`⇧⌘.`) + `AskUserQuestion` `choices`
/// - Decoupled `Activity` inspector + `Changes (N)` segment badge
/// - Selectable `DiffTableView` & `ActivityView` text labels
@MainActor
final class Phase1PolishTests: XCTestCase {
    private var saved: [String: Any] = [:]

    override func tearDown() {
        ChangesFixture.restore(saved)
        UserPresence.shared?.stop()
    }

    // MARK: Notifications, Auto-Clear, Tier-1 Badge & Categories

    func testNotificationCategoriesHaveActionParityAndNoLegacyBlindKeystrokes() {
        let cats = AppDelegate.notificationCategories()
        let byID = Dictionary(uniqueKeysWithValues: cats.map { ($0.identifier, $0) })

        let perm = byID["agent.permission"]
        XCTAssertNotNil(perm)
        XCTAssertEqual(perm?.actions.map(\.identifier), ["allow", "deny", "deny_reason", "mute"])
        XCTAssertTrue(perm?.actions[2] is UNTextInputNotificationAction, "Deny with Reason… is text-input")

        let question = byID["agent.question"]
        XCTAssertNotNil(question)
        XCTAssertEqual(question?.actions.map(\.identifier), ["reply", "snooze_15m", "mute"])
        XCTAssertTrue(question?.actions[0] is UNTextInputNotificationAction)

        let review = byID["agent.review"]
        XCTAssertNotNil(review)
        XCTAssertEqual(review?.actions.map(\.identifier), ["resolve", "reply", "mute"])

        let allTitles = cats.flatMap(\.actions).map(\.title)
        XCTAssertFalse(allTitles.contains("Approve (1)"), "retired legacy blind keystroke")
        XCTAssertFalse(allTitles.contains("Deny (Esc)"), "retired legacy blind keystroke")
    }

    func testNotificationContentUsesActiveAndPassiveNeverTimeSensitive() {
        let notice = AgentNotice(kind: "claude", state: "waiting", machine: "devbox", workspace: "Core",
                                 project: "clotho", duration: nil, result: "Allow Bash?", tool: "Bash",
                                 toolInput: "cargo test", needsUser: true, tab: "tests",
                                 gitChanges: "+12 −3 · 2f", includeAgentInSubtitle: true)
        let actionContent = AppDelegate.makeNotificationContent(notice, machine: "devbox", workspaceID: 7, pane: 4,
                                                                tier: .action, category: "agent.permission",
                                                                request: "req-1", sound: true)
        XCTAssertEqual(actionContent.threadIdentifier, "devbox/7")
        XCTAssertEqual(actionContent.interruptionLevel, .active, "Tier-1 action uses .active — NEVER .timeSensitive on Mac")
        XCTAssertNotNil(actionContent.sound)
        XCTAssertEqual(actionContent.categoryIdentifier, "agent.permission")
        XCTAssertEqual(actionContent.userInfo["request"] as? String, "req-1")

        let reviewContent = AppDelegate.makeNotificationContent(notice, machine: "devbox", workspaceID: 7, pane: 4,
                                                                tier: .review, category: "agent.review",
                                                                request: nil, sound: true)
        XCTAssertEqual(reviewContent.interruptionLevel, .passive, "Tier-2 review uses .passive")
        XCTAssertNil(reviewContent.sound, "Tier-2 review is silent")
    }

    func testDockBadgeCountsTier1ActionOnly() {
        _ = NSApplication.shared
        let app = AppDelegate()
        let make = { (pane: PaneID, info: AgentInfo) in
            AgentEntry(machine: "local", machineName: "Mac", pane: pane, workspace: nil, tab: nil,
                       paneTitle: nil, tabTitle: nil, info: info, canReply: false)
        }
        let entries = [
            make(1, AgentInfo(kind: "claude", state: .done, attention: true, needsUser: false, tier: .review)),
            make(2, AgentInfo(kind: "claude", state: .done, attention: true)), // legacy plain done
            make(3, AgentInfo(kind: "claude", state: .running, attention: false)),
        ]
        app.updateDockBadge(entries)
        XCTAssertNil(NSApp.dockTile.badgeLabel, "plain done/review items never badge the Dock")

        let withAction = entries + [
            make(4, AgentInfo(kind: "claude", state: .waiting, attention: true, needsUser: true, tier: .action)),
            make(5, AgentInfo(kind: "claude", state: .done, attention: true, needsUser: true, tier: .action)),
            make(6, AgentInfo(kind: "claude", state: .waiting, attention: true, muted: true, tier: .action)),
        ]
        app.updateDockBadge(withAction)
        XCTAssertEqual(NSApp.dockTile.badgeLabel, "2", "counts unmuted Tier-1 action/needsYou only")
        app.updateDockBadge([])
        XCTAssertNil(NSApp.dockTile.badgeLabel)
    }

    func testAutoClearOnAgentResolvedAndAttentionDrop() async throws {
        saved = ChangesFixture.prepare(features: "presence,alerts.v2,agent.rich,agent.decide")
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a live pane") { app.store.phase == .live && app.store.isConnected && app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)

        var cleared: [[String]] = []
        app.removeDeliveredNotifications = { cleared.append($0) }

        fake.setAgent(pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Approve?", attention: true, needsUser: true, tier: .action))
        try await ChangesFixture.wait("agent waiting") { app.store.state.pane(pane)?.agent?.needsAttention == true }

        // Resolve via daemon ack -> triggers both `agent.resolved` and attention drop -> removes `agent.local.<pane>`.
        try await fake.ackAgent(pane)
        try await ChangesFixture.wait("cleared notification") { !cleared.isEmpty }
        XCTAssertTrue(cleared.flatMap { $0 }.contains("agent.local.\(pane)"))

        // Direct `agent.resolved` (e.g. resolved on iOS while pane state catches up) also clears immediately.
        cleared.removeAll()
        fake.emitAgentResolved(pane, attentionId: 99)
        try await ChangesFixture.wait("direct resolved clear") { !cleared.isEmpty }
        XCTAssertEqual(cleared.last, ["agent.local.\(pane)"])
    }

    // MARK: Screen-Lock Presence & Mute-Gated Bell

    func testScreenLockAndStructuredPresenceStates() {
        var front = true
        var idle: TimeInterval = 5
        var locked = false
        let clock = Date(timeIntervalSince1970: 2000)
        var calls: [(MachineKey, PresenceState, [PaneID])] = []

        let presence = UserPresence(
            isFront: { front },
            idleSeconds: { idle },
            isScreenLocked: { locked },
            focusedPanes: { _ in [42] },
            machines: { [UserPresence.Target(key: "local", connected: true, features: [.alerts, .presence])] },
            send: { _ in XCTFail("should use client.presence when .presence feature is advertised") },
            sendPresence: { calls.append(($0, $1, $2)) }
        )
        presence.now = { clock }

        // Front & active (< 60s) -> focused with active pane ID.
        presence.check()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.last?.1, .focused)
        XCTAssertEqual(calls.last?.2, [42])

        // Another app in front, unlocked, idle < 90s -> present with empty focusedPanes.
        front = false
        idle = 75
        presence.check()
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.last?.1, .present)
        XCTAssertEqual(calls.last?.2, [])

        // Idle >= 90s -> away.
        idle = 90
        presence.check()
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.last?.1, .away)

        // Active again, then screen locks -> immediately away.
        front = true
        idle = 1
        locked = false
        presence.check()
        XCTAssertEqual(calls.last?.1, .focused)

        locked = true
        presence.reportAway()
        XCTAssertEqual(calls.last?.1, .away)
        XCTAssertEqual(calls.last?.2, [])
    }

    func testUserPresenceUpdatesImmediatelyOnPaneAndMachineSwitch() async throws {
        saved = ChangesFixture.prepare(features: "presence,alerts.v2")
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a live pane") { app.store.phase == .live && app.store.isConnected && app.store.focusedPane != nil }
        let localFake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane1 = try XCTUnwrap(app.store.focusedPane?.id)

        // Wire real AppDelegate presence with deterministic front/unlocked/non-idle overrides.
        app.installUserPresence()
        let presence = try XCTUnwrap(UserPresence.shared)
        presence.isFront = { true }
        presence.idleSeconds = { 0 }
        presence.isScreenLocked = { false }
        presence.check()
        try await ChangesFixture.wait("initial presence on pane1") {
            localFake.presenceCalls.last?.focusedPanes == [pane1] && localFake.presenceCalls.last?.state == .focused
        }

        // Switching splits updates `focused_panes` immediately without waiting for the 60 s timer.
        let split = try await localFake.split(pane1, direction: .right)
        try await ChangesFixture.wait("split pane exists") { app.store.state.pane(split.pane) != nil }
        app.focusNow(.pane(split.pane), on: AppDelegate.localKey, trace: "test-split")
        try await ChangesFixture.wait("presence updated to split pane") {
            localFake.presenceCalls.last?.focusedPanes == [split.pane]
        }

        // Connect a second remote machine with `.presence` and switch to it.
        let remoteFake = FakeBackend(extraFeatures: ["presence", "alerts.v2"])
        let remoteMachine = Machine(id: "remote-1", label: "Studio", target: "studio.invalid", isEnabled: true)
        let remoteConn = MachineConnection(machine: remoteMachine, backend: remoteFake)
        app.addSession(remoteConn)
        defer { remoteConn.store.stop() }
        try await remoteConn.store.start()
        let remoteWS = try await remoteFake.createWorkspace(name: "RemoteWork")
        try await ChangesFixture.wait("remote pane ready") {
            remoteConn.store.isConnected && remoteConn.store.focusedPane?.id == remoteWS.pane
        }
        // Connecting the new machine sends its initial presence immediately.
        try await ChangesFixture.wait("initial remote presence") { !remoteFake.presenceCalls.isEmpty }
        XCTAssertEqual(remoteFake.presenceCalls.last?.focusedPanes, [])

        // Switching focus to the remote machine clears local `focused_panes` and focuses the remote pane.
        app.focus(machine: remoteMachine.key)
        try await ChangesFixture.wait("presence swapped on machine switch") {
            localFake.presenceCalls.last?.focusedPanes == [] && remoteFake.presenceCalls.last?.focusedPanes == [remoteWS.pane]
        }
    }

    func testPresenceSenderSerializesAndCoalescesPerMachine() async throws {
        let sender = PresenceSender()
        var delivered: [(PresenceState, [PaneID])] = []
        var releaseFirst: CheckedContinuation<Void, Never>?

        // First send suspends while newer rapid updates arrive; intermediate stale states coalesce
        // and the final state always lands strictly AFTER the first send completes.
        sender.send(to: "local", state: .away, panes: []) { state, panes in
            await withCheckedContinuation { cont in releaseFirst = cont }
            delivered.append((state, panes))
        }
        try await ChangesFixture.wait("first presence send in flight") { releaseFirst != nil }

        sender.send(to: "local", state: .focused, panes: [1]) { delivered.append(($0, $1)) }
        sender.send(to: "local", state: .focused, panes: [2]) { delivered.append(($0, $1)) }
        sender.send(to: "local", state: .focused, panes: [3]) { delivered.append(($0, $1)) }

        releaseFirst?.resume()
        try await ChangesFixture.wait("final presence delivered in order") { delivered.count == 2 }
        XCTAssertEqual(delivered[0].0, .away)
        XCTAssertEqual(delivered[0].1, [])
        XCTAssertEqual(delivered[1].0, .focused)
        XCTAssertEqual(delivered[1].1, [3], "latest state wins and never gets overwritten by an earlier send")
    }

    func testPushLogFormattingMatchesClothodV2Schema() async throws {
        saved = ChangesFixture.prepare(features: "alerts.v2")
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a live pane") { app.store.phase == .live && app.store.isConnected && app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        let wsID = try XCTUnwrap(app.store.focusedWorkspace?.id)
        let tabID = try XCTUnwrap(app.store.focusedTab?.id)
        try await fake.renameWorkspace(wsID, name: "Platform")
        try await fake.renameTab(tabID, title: "tests")
        try await ChangesFixture.wait("renamed workspace & tab") {
            app.store.focusedWorkspace?.name == "Platform" && app.store.focusedTab?.title == "tests"
        }

        // `clothod 0.1.34` emits `decision: "cleared"` with `agent: "-"`, `state: "clear"`, `label: "unknown"`.
        let cleared = PushDecisionEntry(at: 100, decision: "cleared", pane: 99, agent: "-", state: "clear",
                                        tier: "unknown", label: "unknown", devices: 1)
        XCTAssertEqual(PushLogWindowController.formatDecision(cleared), "Cleared")
        XCTAssertEqual(PushLogWindowController.decisionColor(cleared.decision), Theme.accent)
        XCTAssertEqual(PushLogWindowController.formatTarget(cleared, in: app.store), "Pane 99")

        // Exited pane with `label: "done"` still shows `Pane <id>`, never replacing it with `"done"`.
        let exitedDone = PushDecisionEntry(at: 101, decision: "dropped", pane: 88, agent: "claude", state: "done",
                                           tier: "passive", label: "done", reason: "turn shorter than 30s")
        XCTAssertEqual(PushLogWindowController.formatDecision(exitedDone), "Suppressed")
        XCTAssertEqual(PushLogWindowController.formatTarget(exitedDone, in: app.store), "Pane 88 · Claude (done)")

        // Live pane resolves locally to `Workspace › Tab` and surfaces `needs-you` classification cleanly.
        let liveNeedsYou = PushDecisionEntry(at: 102, decision: "sent", pane: pane, agent: "claude", state: "done",
                                             tier: "action", label: "needs-you", devices: 1)
        XCTAssertEqual(PushLogWindowController.formatDecision(liveNeedsYou), "Sent")
        XCTAssertEqual(PushLogWindowController.formatTarget(liveNeedsYou, in: app.store), "Platform › tests · Claude (done, needs-you)")
    }

    func testMuteGatedBell() async throws {
        saved = ChangesFixture.prepare(features: "alerts.v2,agent.mute")
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a live pane") { app.store.phase == .live && app.store.isConnected && app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)

        XCTAssertTrue(app.shouldBounceForBell(machine: AppDelegate.localKey, pane: pane), "default smart pane bounces")

        // Muted pane policy blocks bell bounce.
        _ = try await fake.setNotifyPolicy(scope: .pane, id: pane, mode: .some(.muted))
        try await ChangesFixture.wait("pane muted") { app.store.state.pane(pane)?.notifyMode == .muted }
        XCTAssertFalse(app.shouldBounceForBell(machine: AppDelegate.localKey, pane: pane))

        // action_only policy also blocks bell bounce.
        _ = try await fake.setNotifyPolicy(scope: .pane, id: pane, mode: .some(.actionOnly))
        try await ChangesFixture.wait("pane action_only") { app.store.state.pane(pane)?.notifyMode == .actionOnly }
        XCTAssertFalse(app.shouldBounceForBell(machine: AppDelegate.localKey, pane: pane))

        // Reset to inherit; muted agent blocks bell bounce.
        _ = try await fake.setNotifyPolicy(scope: .pane, id: pane, mode: .some(nil))
        fake.setAgent(pane, AgentInfo(kind: "claude", state: .running, source: "hook", muted: true))
        try await ChangesFixture.wait("agent muted") { app.store.state.pane(pane)?.agent?.isMuted == true }
        XCTAssertFalse(app.shouldBounceForBell(machine: AppDelegate.localKey, pane: pane))
    }

    // MARK: Hotkeys (⇧⌘J, ⇧⌘E, ⌥⌘1/2/3, ⇧⌘Z, ⇧⌘P) & ShortcutsOverlay Scaling

    func testTriageHotkeysZenModeAndCommandPalette() async throws {
        saved = ChangesFixture.prepare(features: "git.changes,agent.history,alerts.v2")
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a live pane") { app.store.phase == .live && app.store.isConnected && app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let firstPane = try XCTUnwrap(app.store.focusedPane?.id)
        let ws2 = try await fake.createWorkspace(name: "Second")
        let split = try await fake.split(ws2.pane, direction: .right)
        try await ChangesFixture.wait("second pane") { app.store.state.pane(split.pane) != nil }

        // ⇧⌘J cycles across Needs You agents.
        let prevBringForward = AppDelegate.openingAgentBringsAppForward
        AppDelegate.openingAgentBringsAppForward = false
        defer { AppDelegate.openingAgentBringsAppForward = prevBringForward }

        fake.setAgent(firstPane, AgentInfo(kind: "claude", state: .waiting, source: "hook", since: 100, attention: true))
        fake.setAgent(ws2.pane, AgentInfo(kind: "codex", state: .waiting, source: "hook", since: 200, attention: true))
        try await ChangesFixture.wait("both waiting") {
            app.store.state.pane(firstPane)?.agent?.needsAttention == true && app.store.state.pane(ws2.pane)?.agent?.needsAttention == true
        }
        app.jumpToNextNeedsYou(nil)
        try await ChangesFixture.wait("jumped to oldest") { app.store.focusedPane?.id == firstPane }
        app.jumpToNextNeedsYou(nil)
        try await ChangesFixture.wait("cycled to second") { app.store.focusedPane?.id == ws2.pane }

        // ⇧⌘E resolves the active pane's agent.
        app.resolveActiveAgent(nil)
        try await ChangesFixture.wait("resolved active") { app.store.state.pane(ws2.pane)?.agent?.needsAttention == false }

        // ⌥⌘3 opens inspector directly to Activity even if closed.
        XCTAssertFalse(app.isFileSidebarShown)
        app.showInspectorActivity(nil)
        XCTAssertTrue(app.isFileSidebarShown)
        XCTAssertEqual(app.fileSidebar.shown, .activity)

        // ⇧⌘Z Zen Mode hides both sidebars & maximizes active pane, then restores prior state cleanly.
        XCTAssertFalse(app.isSidebarHidden)
        XCTAssertTrue(app.isFileSidebarShown)
        app.toggleZenMode(nil)
        XCTAssertTrue(app.isSidebarHidden)
        XCTAssertFalse(app.isFileSidebarShown)
        let tabID = try XCTUnwrap(app.store.focusedTab?.id)
        XCTAssertEqual(app.maximized[app.tabKey(tabID)], ws2.pane)
        app.toggleZenMode(nil)
        XCTAssertFalse(app.isSidebarHidden)
        XCTAssertTrue(app.isFileSidebarShown)
        XCTAssertNil(app.maximized[app.tabKey(tabID)])

        // ⇧⌘P opens QuickOpen directly in `>` command mode.
        app.showCommandPalette(nil)
        let bar = try XCTUnwrap(app.quickOpen)
        XCTAssertTrue(bar.isCommandMode)
        XCTAssertEqual(bar.query, ">")
        app.showCommandPalette(nil)
        XCTAssertNil(app.quickOpen)
    }

    func testShortcutsOverlayScalesWithUIScaleAndDocumentsAskBarAndOverview() {
        _ = NSApplication.shared
        let savedFactor = UIScale.factor
        defer { UIScale.factor = savedFactor }

        UIScale.factor = 1.0
        let w1 = ShortcutsOverlay.columnWidth
        let f1 = ShortcutsOverlay.label("Test", size: 13, weight: .regular, color: .labelColor).font!.pointSize
        UIScale.factor = 1.5
        let w2 = ShortcutsOverlay.columnWidth
        let f2 = ShortcutsOverlay.label("Test", size: 13, weight: .regular, color: .labelColor).font!.pointSize
        XCTAssertGreaterThan(w2, w1)
        XCTAssertGreaterThan(f2, f1)

        XCTAssertNotNil(ShortcutsOverlay.extraSections["Permission Bar"])
        XCTAssertNotNil(ShortcutsOverlay.extraSections["Overview"])
    }

    // MARK: AskBar Deny-with-Reason (⇧⌘.) & Choices

    func testAskBarDenyWithReasonAndChoices() async throws {
        _ = NSApplication.shared
        let savedSettle = AskBar.settleDelay
        AskBar.settleDelay = 0
        defer { AskBar.settleDelay = savedSettle }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let backend = FakeBackend(extraFeatures: ["agent.decide", "agent.rich"])
        let store = ModelStore(backend: backend)
        defer { store.stop() }
        try await store.start()
        let created = try await backend.createWorkspace(name: "One", spawn: SpawnOptions(command: ["/bin/sleep", "30"]))
        try await ChangesFixture.wait("pane") { store.state.pane(created.pane) != nil }

        let host = PaneHostView(pane: try XCTUnwrap(store.state.pane(created.pane)), store: store,
                                font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
        window.contentView!.addSubview(host)

        var decided: [(String, PermissionDecision, String?)] = []
        var chosen: [String] = []
        host.onDecide = { decided.append(($0, $1, $2)) }
        host.onChoose = { chosen.append($0) }

        let req = PermissionRequest(id: "r1", tool: "AskUserQuestion", summary: "Pick database", choices: ["Postgres", "SQLite"])
        host.chrome = PaneChrome(agent: AgentInfo(kind: "claude", state: .waiting, source: "hook", requests: [req], choices: ["Postgres", "SQLite"]),
                                 command: ["/bin/zsh"], cwd: "/tmp", canDecide: true)
        host.layoutSubtreeIfNeeded()

        let bar = try XCTUnwrap(host.askBar)
        XCTAssertEqual(bar.choiceButtons.map(\.title), ["Postgres", "SQLite"])
        bar.choiceButtons[0].performClick(nil)
        XCTAssertEqual(chosen, ["Postgres"])

        // ⇧⌘. opens inline Deny with Reason… and submitting sends the message.
        XCTAssertTrue(window.makeFirstResponder(host.terminal))
        let shiftCmdPeriod = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: ">",
            charactersIgnoringModifiers: ".", isARepeat: false, keyCode: 47))
        XCTAssertTrue(PaneHostView.handleAskKey(shiftCmdPeriod, firstResponder: window.firstResponder))
        XCTAssertTrue(bar.isDenyingWithReason)
        bar.reasonField.stringValue = "Use SQLite instead"
        bar.reasonSubmit.performClick(nil)
        XCTAssertFalse(bar.isDenyingWithReason)
        XCTAssertEqual(decided.count, 1)
        XCTAssertEqual(decided[0].0, "r1")
        XCTAssertEqual(decided[0].1, .deny)
        XCTAssertEqual(decided[0].2, "Use SQLite instead")
    }

    // MARK: Decoupled Activity Inspector, Changes (N) Badge & Selectable Diff/Activity

    func testActivityDecoupledFromGitChangesAndChangesCountBadge() async throws {
        saved = ChangesFixture.prepare(features: "agent.history")
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("live pane") { app.store.phase == .live && app.store.isConnected && app.store.focusedPane != nil }
        let files = try XCTUnwrap(app.fileSidebar)

        XCTAssertTrue(files.available, "Activity alone enables the inspector segmented control")
        XCTAssertFalse(files.changesAvailable)
        XCTAssertTrue(files.activityAvailable)
        XCTAssertFalse(files.segmented.isEnabled(forSegment: 0), "Changes segment disabled without git.changes")
        XCTAssertTrue(files.segmented.isEnabled(forSegment: 2), "Activity segment enabled with agent.history alone")

        app.showInspector(.activity, takeKeyboard: false)
        XCTAssertEqual(files.shown, .activity)
        XCTAssertFalse(files.activityView.isHidden)

        // Changes (N) badge appears when count > 0 at normal width.
        files.setAvailability(changes: true, activity: true)
        files.setChangesCount(7)
        files.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
        files.layoutSubtreeIfNeeded()
        XCTAssertEqual(files.segmented.label(forSegment: 0), "Changes (7)")
        files.setChangesCount(0)
        XCTAssertEqual(files.segmented.label(forSegment: 0), "Changes")
    }

    func testDiffTableAndActivityDetailLabelsAreSelectable() {
        _ = NSApplication.shared
        let diffTable = DiffTableView(mode: .unified)
        let lineRow = diffTable.rowView(for: .line(GitDiff.Line(kind: .added, old: nil, new: 10, text: "let answer = 42")))
        let labels = lineRow.subviews.compactMap { $0 as? NSTextField }
        let codeLabel = labels.first { $0.stringValue == "let answer = 42" }
        XCTAssertEqual(codeLabel?.isSelectable, true, "diff code lines must be selectable & copyable")
        XCTAssertEqual(codeLabel?.allowsEditingTextAttributes, false)

        let hunkRow = diffTable.rowView(for: .hunk("@@ −1,2 +1,3 @@ func foo()"))
        let hunkLabel = hunkRow.subviews.compactMap { $0 as? NSTextField }.first
        XCTAssertEqual(hunkLabel?.isSelectable, true)

        let entry = AgentHistoryEntry(at: 1700000000, event: "state", state: "done", message: "Fixed bug #123", source: "hook")
        let activityCell = ActivityView.cell(for: entry)
        let detailLabel = activityCell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("Fixed bug #123") }
        XCTAssertEqual(detailLabel?.isSelectable, true, "activity detail labels must be selectable & copyable")
        XCTAssertEqual(detailLabel?.allowsEditingTextAttributes, false)
    }

    func testMacEntitlementsStayEmptyForDeveloperID() throws {
        // Guardrail: mac/Resources/Clotho.entitlements MUST stay empty (<dict/>), never adding
        // com.apple.developer.usernotifications.time-sensitive.
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ClothoTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // mac
            .appendingPathComponent("Resources/Clotho.entitlements")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("time-sensitive"), "Mac entitlements must NEVER contain time-sensitive")
        XCTAssertTrue(text.contains("<dict/>"), "Mac entitlements must remain empty <dict/>")
    }
}
