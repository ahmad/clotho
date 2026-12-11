import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// Phase 2 Mac UX, Menu Bar Command Center, Sidebar/Tab Bar 2.0, Diff-to-Agent Review Loop,
/// Turn Cards & Turn Review Drawer, Overview 2.0, 4-Tab Settings, Curated Themes, Vibrancy,
/// User-Confirmed `PostToolUseFailure`, and Unified Machine Sheet tests.
@MainActor
final class Phase2MacTests: XCTestCase {
    private var savedTheme: Any?
    private var savedVibrancy: Any?
    private var savedKeepRunning: Any?
    private var savedAppearance: NSAppearance?

    override func setUp() {
        _ = NSApplication.shared
        savedTheme = UserDefaults.standard.object(forKey: Theme.themeDefaultsKey)
        savedVibrancy = UserDefaults.standard.object(forKey: Theme.vibrancyDefaultsKey)
        savedKeepRunning = UserDefaults.standard.object(forKey: MenuBarController.keepRunningKey)
        savedAppearance = NSApp.appearance
        UserDefaults.standard.removeObject(forKey: Theme.themeDefaultsKey)
    }

    override func tearDown() {
        if let savedTheme {
            UserDefaults.standard.set(savedTheme, forKey: Theme.themeDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Theme.themeDefaultsKey)
        }
        if let savedVibrancy {
            UserDefaults.standard.set(savedVibrancy, forKey: Theme.vibrancyDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Theme.vibrancyDefaultsKey)
        }
        if let savedKeepRunning {
            UserDefaults.standard.set(savedKeepRunning, forKey: MenuBarController.keepRunningKey)
        } else {
            UserDefaults.standard.removeObject(forKey: MenuBarController.keepRunningKey)
        }
        NSApp.appearance = savedAppearance
        Theme.followAppAppearance()
    }

    // MARK: 1. Menu Bar Command Center & Triage Popover

    func testMenuBarStatusPresentationAndKeepRunningPolicy() {
        let ws = Workspace(id: 1, name: "clotho", tabs: [], activeTab: nil)
        let doneEntry = AgentEntry(
            machine: "local", machineName: "Mac", pane: 1, workspace: ws, tab: nil, paneTitle: "a", tabTitle: "a",
            info: AgentInfo(kind: "claude", state: .done, source: "hook", attention: true, needsUser: false),
            canReply: true, canMute: true
        )
        let urgentEntry = AgentEntry(
            machine: "local", machineName: "Mac", pane: 2, workspace: ws, tab: nil, paneTitle: "b", tabTitle: "b",
            info: AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, needsUser: true),
            canReply: true, canMute: true
        )

        let calm = MenuBarController.statusPresentation(entries: [doneEntry], paused: false)
        XCTAssertEqual(calm.title, "")
        XCTAssertEqual(calm.symbol, "terminal")
        XCTAssertFalse(calm.isUrgent)

        let urgent = MenuBarController.statusPresentation(entries: [urgentEntry, doneEntry], paused: false)
        XCTAssertEqual(urgent.title, " 1")
        XCTAssertEqual(urgent.symbol, "hand.raised.fill")
        XCTAssertTrue(urgent.isUrgent)

        let paused = MenuBarController.statusPresentation(entries: [urgentEntry], paused: true)
        XCTAssertEqual(paused.symbol, "bell.slash.fill")
        XCTAssertFalse(paused.isUrgent)

        let app = AppDelegate()
        let prevEnabled = MenuBarController.isEnabled
        defer { MenuBarController.isEnabled = prevEnabled }
        MenuBarController.isEnabled = true
        MenuBarController.keepsRunningWhenWindowClosed = true
        XCTAssertFalse(app.applicationShouldTerminateAfterLastWindowClosed(NSApp))
        MenuBarController.keepsRunningWhenWindowClosed = false
        XCTAssertTrue(app.applicationShouldTerminateAfterLastWindowClosed(NSApp))

        XCTAssertEqual(GlobalHotKeyPreset.allCases.count, 4)
        XCTAssertNil(GlobalHotKeyPreset.off.carbonSpec)
        XCTAssertNotNil(GlobalHotKeyPreset.controlOptionSpace.carbonSpec)
    }

    func testTriagePopoverEnforcesDecisionGuardSettleDelay() {
        let app = AppDelegate()
        let req = PermissionRequest(id: "req-42", tool: "Bash", summary: "cargo test --workspace")
        let info = AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Allow Bash", attention: true,
                             requests: [req], needsUser: true)
        let entry = AgentEntry(machine: "local", machineName: "Mac", pane: 7, workspace: Workspace(id: 1, name: "clotho", tabs: [], activeTab: nil),
                               tab: nil, paneTitle: "tests", tabTitle: "tests", info: info, canReply: true, canMute: true)
        var decisions: [(String, PermissionDecision, String?)] = []
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let popover = TriagePopoverController(app: app)
        popover.onDecide = { _, _, reqID, dec, msg in decisions.append((reqID, dec, msg)) }
        _ = popover.view
        let cardKey = "local|7"
        popover.armGuard(cardKey: cardKey, requestID: "req-42", now: t0)

        // Immediately after arming (0.1s < 0.5s settle delay), performDecision must reject accidental clicks.
        XCTAssertFalse(popover.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .allow, message: nil, now: t0.addingTimeInterval(0.1)))
        XCTAssertTrue(decisions.isEmpty)

        // After 0.6s settle delay, performDecision succeeds exactly once and blocks duplicate in-flight submits.
        XCTAssertTrue(popover.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .deny, message: "run unit tests only", now: t0.addingTimeInterval(0.6)))
        XCTAssertEqual(decisions.count, 1)
        XCTAssertEqual(decisions.first?.0, "req-42")
        XCTAssertEqual(decisions.first?.1, .deny)
        XCTAssertEqual(decisions.first?.2, "run unit tests only")
        XCTAssertFalse(popover.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .allow, message: nil, now: t0.addingTimeInterval(0.7)))
    }

    // MARK: 2. Sidebar 2.0 Keyed Diffing, Collapsed Urgent Chip, Overview Badge & Tab Bar Overflow

    func testSidebarKeyedDiffingReusesRowsAndShowsFooterOverviewBadge() {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: SidebarView.width, height: 600))
        let ws = Workspace(id: 1, name: "clotho", tabs: [Tab(id: 10, title: "api", activePane: 1, layout: .pane(1))], activeTab: 10)
        let group = SidebarGroup(key: "local", title: "Mac", status: (nil, nil), workspaces: [ws], selected: 1, isConnected: true, isLocal: true)
        func waiting(_ msg: String) -> AgentEntry {
            AgentEntry(machine: "local", machineName: "Mac", pane: 1, workspace: ws, tab: ws.tabs[0],
                       paneTitle: "api", tabTitle: "api",
                       info: AgentInfo(kind: "claude", state: .waiting, source: "hook", message: msg, since: 1000, attention: true, needsUser: true),
                       canReply: true, canMute: true)
        }

        sidebar.update(agents: [waiting("Allow Bash: cargo test")], groups: [group])
        let createdInitial = sidebar.rowCreationCount
        XCTAssertGreaterThan(createdInitial, 0)
        XCTAssertEqual(sidebar.footer.overviewBadge.stringValue, " 1 ")
        XCTAssertFalse(sidebar.footer.overviewBadge.isHidden)

        // Updating message text in place reuses the existing AgentRow and WorkspaceRow without reallocating.
        sidebar.update(agents: [waiting("Allow Bash: git status")], groups: [group])
        XCTAssertEqual(sidebar.rowCreationCount, createdInitial, "keyed diffing must reuse AgentRow & WorkspaceRow in place")

        // Clearing urgent agents hides the Overview amber badge.
        sidebar.update(agents: [], groups: [group])
        XCTAssertTrue(sidebar.footer.overviewBadge.isHidden)
    }

    func testCollapsedMachineHeaderShowsUrgentChipAndVibrancyToggles() {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: SidebarView.width, height: 500))
        let ws = Workspace(id: 1, name: "clotho", tabs: [Tab(id: 10, title: "api", activePane: 1, layout: .pane(1))], activeTab: 10)
        let group = SidebarGroup(key: "remote-1", title: "devbox", status: (Theme.success, nil), workspaces: [ws], selected: nil,
                                 isConnected: true, isLocal: false, marks: [1: AgentMarkCount(mark: .needsYou, count: 2)])
        if !sidebar.isCollapsed("remote-1") { sidebar.toggleCollapsed("remote-1") }
        defer { if sidebar.isCollapsed("remote-1") { sidebar.toggleCollapsed("remote-1") } }

        sidebar.update(agents: [], groups: [group])
        let header = sidebar.firstDescendant(of: MachineHeader.self)
        XCTAssertNotNil(header?.urgentChip)
        XCTAssertEqual(header?.urgentChip?.isHidden, false)

        // Sidebar vibrancy toggles cleanly between translucent NSVisualEffectView and solid fallback.
        sidebar.setVibrancy(true)
        XCTAssertTrue(sidebar.vibrancyEnabled)
        sidebar.setVibrancy(false)
        XCTAssertFalse(sidebar.vibrancyEnabled)
    }

    func testTabBarContextMenuAndOverflowScroll() {
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 320, height: TabBarView.height))
        var menuRequestedFor: TabID?
        bar.tabContextMenu = { id in
            menuRequestedFor = id
            let menu = NSMenu()
            menu.addItem(withTitle: "Duplicate in Folder", action: nil, keyEquivalent: "")
            return menu
        }
        let specs: [(id: TabID, title: String, custom: String?, maximized: Bool, mark: AgentMark?, agent: String?)] =
            (1...10).map { (TabID($0), "tab-\($0)", nil, false, nil, nil) }
        bar.update(tabs: specs, selected: 1)
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(bar.tabItems.count, 10)
        let menu = bar.tabItems.first?.contextMenu?()
        XCTAssertEqual(menuRequestedFor, 1)
        XCTAssertEqual(menu?.items.first?.title, "Duplicate in Folder")
    }

    // MARK: 3. Expandable AskBar & Non-Modal QuickReplyBar

    func testQuickReplyBarChoicesAndSubmit() {
        let bar = QuickReplyBar(placeholder: "Claude asks", choices: ["Yes, continue", "Skip tests"])
        var sent: String?
        var cancelled = false
        bar.onSend = { sent = $0 }
        bar.onCancel = { cancelled = true }
        XCTAssertEqual(bar.choiceButtons.count, 2)
        bar.choiceButtons[1].performClick(nil)
        XCTAssertEqual(sent, "Skip tests")
        bar.cancelButton.performClick(nil)
        XCTAssertTrue(cancelled)
    }

    // MARK: 4. Diff-to-Agent Review Loop, Syntax Highlighting, Hunk Navigation & Find-in-Diff

    func testDiffSyntaxWordDiffHunkNavigationAndFind() throws {
        let diff = GitDiff(path: "src/auth.swift", status: .modified, added: 2, removed: 1, hunks: [
            .init(oldStart: 10, oldLines: 2, newStart: 10, newLines: 3, header: "func login() {", lines: [
                .init(kind: .removed, old: 10, text: "let token = fetchOld()\u{1b}[31m"),
                .init(kind: .added, new: 10, text: "let token = fetchNew()\u{1b}[31m"),
                .init(kind: .added, new: 11, text: "return token // ok"),
            ]),
            .init(oldStart: 40, oldLines: 1, newStart: 41, newLines: 2, header: "func logout() {", lines: [
                .init(kind: .added, new: 41, text: "clearSession()"),
            ]),
        ])
        XCTAssertEqual(DiffTableView.hunkNewLineRange(from: "@@ \u{2212}10,2 +10,3 @@ func login() {")?.start, 10)
        XCTAssertEqual(DiffTableView.hunkNewLineRange(from: "@@ \u{2212}10,2 +10,3 @@ func login() {")?.end, 12)
        XCTAssertEqual(DiffTableView.hunkNewLineRange(from: "@@ \u{2212}40,1 +41,2 @@")?.start, 41)

        // Syntax tinting operates strictly post-DiffText.display and never introduces links.
        let safe = DiffTableView.display(diff.hunks[0].lines[1])
        XCTAssertTrue(safe.contains("\u{241B}[31m"), "ESC must remain visibly sanitized")
        let styled = DiffTableView.styledCode(safe, path: "src/auth.swift", font: .monospacedSystemFont(ofSize: 11, weight: .regular),
                                              wordDiffRange: NSRange(location: 17, length: 3), wordDiffKind: .added,
                                              searchQuery: "token", isActiveMatch: true)
        XCTAssertEqual(styled.string, safe)
        var foundLink = false
        styled.enumerateAttribute(.link, in: NSRange(location: 0, length: styled.length)) { val, _, _ in
            if val != nil { foundLink = true }
        }
        XCTAssertFalse(foundLink, "diff code must never attach clickable links")

        // Hunk navigation & Find in Diff.
        let table = DiffTableView(mode: .unified)
        var commented: (Int?, Int?)?
        table.onCommentHunk = { start, end, _ in commented = (start, end) }
        table.show(diff)
        XCTAssertEqual(table.hunkIndices, [0, 4])
        XCTAssertEqual(table.jumpToNextHunk(), 0)
        XCTAssertEqual(table.jumpToNextHunk(), 4)
        XCTAssertEqual(table.jumpToNextHunk(), 0, "wraps around")
        XCTAssertEqual(table.jumpToPreviousHunk(), 4)

        let hunkRow = table.rowView(for: table.items[0], rowIndex: 0)
        XCTAssertNotNil(hunkRow.commentButton)
        hunkRow.commentButton?.performClick(nil)
        XCTAssertEqual(commented?.0, 10)
        XCTAssertEqual(commented?.1, 12)

        table.setSearchQuery("token")
        XCTAssertEqual(table.searchMatchRows, [1, 2, 3])
        XCTAssertEqual(table.stepSearch(by: 1), 2)
        XCTAssertEqual(table.stepSearch(by: -1), 1)
    }

    func testTurnCardsAndTurnReviewDrawerSafeMarkdown() {
        let turn = AgentTurn(
            turnId: 9,
            prompt: "Fix auth retry loop",
            startedAt: 1000,
            endedAt: 1125,
            state: "done",
            tier: .review,
            summary: "Fixed retry backoff",
            fullReply: "### Summary\n\nUpdated `retry()` with [safe docs](https://example.com) and blocked [xss](javascript:alert(1)).",
            tools: [
                AgentTurnTool(name: "Edit", ok: true),
                AgentTurnTool(name: "Bash", ok: true),
                AgentTurnTool(name: "Bash", ok: false),
            ],
            diffDelta: TurnDiffDelta(files: 2, added: 42, removed: 7, paths: ["src/auth.swift", "tests/AuthTests.swift"])
        )
        let card = BriefingTurnCard(turn: turn)
        XCTAssertEqual(card.toolPills.count, 2)
        XCTAssertEqual(card.toolPills[1].label, "Bash ×2 (1 failed)")
        XCTAssertEqual(card.diffBadge, "+42 \u{2212}7 · 2f")

        var copied = false
        var openedDrawer = false
        let cell = ActivityView.turnCardCell(for: card, onCopySummary: { copied = true }, onOpenDrawer: { openedDrawer = true })
        let buttons = cell.descendants(of: NSButton.self)
        buttons.first { $0.title == "Copy Summary" }?.performClick(nil)
        buttons.first { $0.title == "Review…" }?.performClick(nil)
        XCTAssertTrue(copied)
        XCTAssertTrue(openedDrawer)

        let drawer = TurnReviewDrawerView(frame: NSRect(x: 0, y: 0, width: 440, height: 500))
        var openedFile: String?
        drawer.onOpenChangedFile = { openedFile = $0 }
        drawer.show(card: card, agentTitle: "Claude Code", changedPaths: [])
        let attr = drawer.replyTextView.attributedString()
        var urls: [String] = []
        attr.enumerateAttribute(.link, in: NSRange(location: 0, length: attr.length)) { val, _, _ in
            if let u = val as? URL { urls.append(u.absoluteString) }
        }
        XCTAssertEqual(urls, ["https://example.com"], "unsafe javascript: links must be stripped")
        drawer.filesStack.arrangedSubviews.compactMap { $0 as? NSButton }.first?.performClick(nil)
        XCTAssertEqual(openedFile, "src/auth.swift")
    }

    // MARK: 5. Overview 2.0 (Lane/Machine Pills, Bulk Resolve all Done, Spacebar Quick Look)

    func testOverview2FilterPillsBulkResolveAndQuickLookGuard() {
        let overview = OverviewView(frame: NSRect(x: 0, y: 0, width: 1100, height: 640))
        let req = PermissionRequest(id: "ql-1", tool: "Bash", summary: "rm -rf /tmp/build")
        let needsEntry = AgentEntry(
            machine: "local", machineName: "Mac", pane: 1,
            workspace: Workspace(id: 1, name: "clotho", tabs: [], activeTab: nil), tab: nil,
            paneTitle: "build", tabTitle: "build",
            info: AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Allow Bash", attention: true, requests: [req], needsUser: true),
            canReply: true, canMute: true
        )
        let doneEntry = AgentEntry(
            machine: "devbox", machineName: "devbox", pane: 2,
            workspace: Workspace(id: 2, name: "api", tabs: [], activeTab: nil), tab: nil,
            paneTitle: "tests", tabTitle: "tests",
            info: AgentInfo(kind: "codex", state: .done, source: "hook", message: "All tests pass", attention: true, needsUser: false),
            canReply: true, canMute: true
        )
        let lanes = OverviewModel.lanes([needsEntry, doneEntry])
        overview.update(lanes: lanes)
        XCTAssertEqual(overview.lanePillButtons.count, 4, "All, Needs you, Working, Done")
        XCTAssertEqual(overview.machinePillButtons.count, 3, "All Machines + Mac + devbox")
        XCTAssertEqual(overview.resolvableDoneKeys, [PaneKey(machine: "devbox", pane: 2)])

        var bulkResolved: [PaneKey] = []
        overview.onResolveAllDone = { bulkResolved = $0 }
        overview.resolveAllDoneButton.performClick(nil)
        XCTAssertEqual(bulkResolved, [PaneKey(machine: "devbox", pane: 2)])

        // Lane & machine pill filtering.
        overview.setLaneFilter(.done)
        XCTAssertEqual(overview.shownCards.map(\.key), [PaneKey(machine: "devbox", pane: 2)])
        overview.setLaneFilter(nil)
        overview.setMachineFilter("local")
        XCTAssertEqual(overview.shownCards.map(\.key), [PaneKey(machine: "local", pane: 1)])
        overview.setMachineFilter(nil)

        // Spacebar Quick Look + DecisionGuard 0.5s settle guard + sanitized 12-line peek.
        overview.select(PaneKey(machine: "local", pane: 1))
        overview.toggleQuickLook()
        XCTAssertEqual(overview.quickLookKey, PaneKey(machine: "local", pane: 1))
        XCTAssertFalse(overview.quickLookDrawer.isHidden)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var decided: PermissionDecision?
        overview.quickLookDrawer.onDecide = { _, _, dec, _ in decided = dec }
        let card = overview.shownCards.first { $0.key == PaneKey(machine: "local", pane: 1) }!
        overview.quickLookDrawer.update(
            OverviewQuickLookDetail(card: card, agent: needsEntry.info, canDecide: true, canReply: true,
                                    peekLines: (1...12).map { "line \($0) \u{1b}[32mok" }, changedFiles: []),
            now: t0
        )
        XCTAssertTrue(overview.quickLookDrawer.peekTextView.string.contains("\u{241B}[32m"), "peek text sanitized")
        XCTAssertFalse(overview.quickLookDrawer.submitDecision(.allow, message: nil, now: t0.addingTimeInterval(0.1)))
        XCTAssertNil(decided)
        XCTAssertTrue(overview.quickLookDrawer.submitDecision(.allow, message: nil, now: t0.addingTimeInterval(0.6)))
        XCTAssertEqual(decided, .allow)

        overview.closeQuickLook()
        XCTAssertNil(overview.quickLookKey)
        XCTAssertTrue(overview.quickLookDrawer.isHidden)
    }

    // MARK: 6. Curated ClothoThemes, Terminal Prefs, PostToolUseFailure & Unified Machine Sheet

    func testCuratedThemesTerminalPreferencesAndResetConfirmations() {
        let app = AppDelegate()
        app.setColorTheme(.tokyoNight)
        XCTAssertEqual(Theme.activeTheme?.id, .tokyoNight)
        XCTAssertEqual(Theme.palette(for: NSAppearance(named: .darkAqua)!).background, ClothoTheme.tokyoNight.palette.background)

        app.setColorTheme(.catppuccinMocha)
        XCTAssertEqual(Theme.activeTheme?.id, .catppuccinMocha)

        app.setColorTheme(nil)
        XCTAssertNil(Theme.activeTheme)

        UserDefaults.standard.set(true, forKey: "SkipCloseConfirm.Pane")
        UserDefaults.standard.set(true, forKey: "SkipCloseConfirm.Tab")
        app.resetCloseConfirmations()
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "SkipCloseConfirm.Pane"))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "SkipCloseConfirm.Tab"))

        XCTAssertTrue(AppDelegate.hooksPreviewLead("claude").contains("PostToolUseFailure"))
        XCTAssertTrue(AgentHooksSheet.intro.contains("PostToolUseFailure"))
    }

    func testSSHConfigParsingAndUnifiedMachineEditorSheet() async throws {
        let config = """
        # Personal hosts
        Host *
            ServerAliveInterval 60

        Host devbox build-mac # inline comment
            User dev
        Host *.internal !excluded staging-01
            Port 2222
        Host devbox
            ForwardAgent no
        """
        XCTAssertEqual(SSHConfigHosts.parse(config), ["devbox", "build-mac", "staging-01"])

        let sheet = MachineEditorSheet(editing: nil, sshHosts: ["devbox", "build-mac"])
        XCTAssertEqual(sheet.targetField.numberOfItems, 2)
        sheet.targetField.stringValue = "devbox"
        sheet.nameField.stringValue = "Dev Box"
        sheet.runSSHCheck = { _ in .failed(.authRejected) }
        sheet.testConnection()
        let deadline = Date().addingTimeInterval(3)
        while sheet.statusLabel.stringValue.contains("Checking"), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(sheet.statusLabel.stringValue, SSHDiagnosis.authRejected.title)
        XCTAssertFalse(sheet.adviceLabel.isHidden)

        sheet.runSSHCheck = { _ in .ok }
        sheet.testConnection()
        let deadline2 = Date().addingTimeInterval(3)
        while !sheet.statusLabel.stringValue.contains("Reachable"), Date() < deadline2 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(sheet.statusLabel.stringValue.contains("Reachable"))
        XCTAssertTrue(sheet.adviceLabel.isHidden)

        var saved: (String, String, Bool, Bool)?
        sheet.onSave = { saved = ($0, $1, $2, $3) }
        sheet.saveClicked()
        XCTAssertEqual(saved?.0, "Dev Box")
        XCTAssertEqual(saved?.1, "devbox")
        XCTAssertEqual(saved?.2, true)
        XCTAssertEqual(saved?.3, false)
    }

    // MARK: 7. Critic Blocker Regression Tests

    func testOverviewQuickLookDoesNotLoopGitChangesAndPreservesGroup() async throws {
        let savedDefaults = ChangesFixture.prepare(features: "git.changes,agent.decide,pane.keys,peek,agent.turns")
        defer { ChangesFixture.restore(savedDefaults) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        let key = PaneKey(machine: AppDelegate.localKey, pane: pane)

        let uncommittedFile = GitChangedFile(path: "src/app.swift", status: .modified, added: 5, removed: 1)
        let branchOnlyFile = GitChangedFile(path: "src/branch_only.swift", status: .added, added: 20, removed: 0)
        let changes = GitChanges(
            root: "/tmp/repo",
            branch: "feature/review",
            uncommitted: GitChanges.Group(files: [uncommittedFile]),
            branchChanges: GitChanges.BranchGroup(base: "main", commits: 1, files: [branchOnlyFile])
        )
        fake.setChanges(pane, .success(changes))
        fake.setGit(pane, PaneGit(repo: "repo", root: "/tmp/repo", branch: "feature/review", changes: changes.summary))
        fake.setAgent(pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Check diff", attention: true, needsUser: true))
        try await ChangesFixture.wait("git populated") { app.store.state.pane(pane)?.git != nil }

        let beforeCalls = fake.gitChangesCalls.count
        app.showOverview()
        app.overview.select(key)
        app.overview.openQuickLook(for: key)
        try await ChangesFixture.wait("quick look files loaded") { (app.overviewQuickLookFiles[key]?.count ?? 0) == 2 }
        // Give any accidental recursive loop a moment to fire; count must stay bounded to 1 fetch.
        try await Task.sleep(nanoseconds: 120_000_000)
        let afterOpenCalls = fake.gitChangesCalls.count - beforeCalls
        XCTAssertEqual(afterOpenCalls, 1, "Quick Look must fetch git.changes once, not loop recursively")

        // Peek updates & regular refreshes without git change must NOT re-fetch git.changes.
        app.overviewPeek(machine: AppDelegate.localKey, pane: pane, lines: ["line 1", "line 2"])
        app.refreshOverviewQuickLook(for: key, fetchFiles: false)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(fake.gitChangesCalls.count - beforeCalls, 1, "Peek/refresh without git change must not re-fetch")

        // Branch-only file must preserve `.branch` group instead of hardcoding `.uncommitted`.
        let entries = try XCTUnwrap(app.overviewQuickLookFiles[key])
        XCTAssertEqual(entries.first(where: { $0.file.path == "src/app.swift" })?.group, .uncommitted)
        XCTAssertEqual(entries.first(where: { $0.file.path == "src/branch_only.swift" })?.group, .branch)

        var opened: (GitChangedFile, GitChangeGroup)?
        app.overview.quickLookDrawer.onOpenChangedFile = { _, f, g in opened = (f, g) }
        let branchBtn = try XCTUnwrap(
            app.overview.quickLookDrawer.filesStack.arrangedSubviews
                .compactMap { $0 as? NSButton }
                .first { $0.title.contains("branch_only.swift") }
        )
        branchBtn.performClick(nil)
        XCTAssertEqual(opened?.0.path, "src/branch_only.swift")
        XCTAssertEqual(opened?.1, .branch)
    }

    func testQuickLookAndTriagePopoverRetryRecoveryAndReopenSettleGuard() async throws {
        let prevQLRetry = OverviewQuickLookDrawer.retryDelay
        let prevPopRetry = TriagePopoverController.retryDelay
        OverviewQuickLookDrawer.retryDelay = 0.08
        TriagePopoverController.retryDelay = 0.08
        defer {
            OverviewQuickLookDrawer.retryDelay = prevQLRetry
            TriagePopoverController.retryDelay = prevPopRetry
        }

        let overview = OverviewView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let req = PermissionRequest(id: "req-retry", tool: "Bash", summary: "rm -rf build/")
        let info = AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Allow Bash", attention: true,
                             requests: [req], needsUser: true)
        let entry = AgentEntry(machine: "local", machineName: "Mac", pane: 1,
                               workspace: Workspace(id: 1, name: "clotho", tabs: [], activeTab: nil),
                               tab: nil, paneTitle: "shell", tabTitle: "shell", info: info, canReply: true, canMute: true)
        overview.update(lanes: OverviewModel.lanes([entry]))
        let card = try XCTUnwrap(overview.shownCards.first)
        let detail = OverviewQuickLookDetail(card: card, agent: info, canDecide: true, canReply: true, peekLines: [], changedFiles: [])

        // 1. Quick Look: decision enters .sending, blocks duplicates, then recovers after retryDelay.
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        overview.select(card.key)
        overview.openQuickLook(for: card.key)
        overview.quickLookDrawer.update(detail, now: t0)
        XCTAssertTrue(overview.quickLookDrawer.submitDecision(.allow, message: nil, now: t0.addingTimeInterval(0.6)))
        XCTAssertFalse(overview.quickLookDrawer.submitDecision(.allow, message: nil, now: t0.addingTimeInterval(0.7)),
                       "duplicate blocked while .sending")
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertTrue(overview.quickLookDrawer.submitDecision(.allow, message: nil, now: Date()),
                      "retryTimer recovers .sending so failed/dropped RPC can be retried")

        // 2. Closing & reopening Quick Look on the same card MUST re-arm the 0.5s settle guard.
        overview.closeQuickLook()
        XCTAssertNil(overview.quickLookDrawer.currentDetail)
        overview.openQuickLook(for: card.key)
        let t1 = Date(timeIntervalSince1970: 1_700_001_000)
        overview.quickLookDrawer.update(detail, now: t1)
        XCTAssertFalse(overview.quickLookDrawer.submitDecision(.allow, message: nil, now: t1.addingTimeInterval(0.1)),
                       "reopen must enforce 0.5s settle guard")
        XCTAssertTrue(overview.quickLookDrawer.submitDecision(.allow, message: nil, now: t1.addingTimeInterval(0.6)))

        // 3. TriagePopover: retryTimer recovers stuck .sending guard after retryDelay while request stays pending.
        let savedDefaults = ChangesFixture.prepare(features: "agent.decide,pane.keys")
        defer { ChangesFixture.restore(savedDefaults) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        fake.setAgent(pane, info)
        try await ChangesFixture.wait("request synced") { app.store.state.pane(pane)?.agent?.pendingRequests.first?.id == req.id }

        let liveEntry = try XCTUnwrap(app.agentEntries(monitoredOnly: false).first { $0.pane == pane })
        let popover = TriagePopoverController(app: app)
        _ = popover.view
        let cardKey = "\(liveEntry.machine)|\(liveEntry.pane)"
        popover.onDecide = { _, _, _, _, _ in } // Simulate dropped/unanswered RPC
        popover.armGuard(cardKey: cardKey, requestID: req.id, now: t0)
        XCTAssertTrue(popover.performDecision(cardKey: cardKey, entry: liveEntry, request: req, decision: .allow, message: nil,
                                              now: t0.addingTimeInterval(0.6)))
        XCTAssertFalse(popover.performDecision(cardKey: cardKey, entry: liveEntry, request: req, decision: .allow, message: nil,
                                               now: t0.addingTimeInterval(0.7)))
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertTrue(popover.performDecision(cardKey: cardKey, entry: liveEntry, request: req, decision: .allow, message: nil,
                                              now: Date()),
                      "TriagePopover retryTimer recovers .sending for retry")
    }

    func testTriagePopoverDefersReloadWhileEditingTextField() async throws {
        let savedDefaults = ChangesFixture.prepare(features: "pane.keys,agent.decide")
        defer { ChangesFixture.restore(savedDefaults) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        fake.setAgent(pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Need input", attention: true, needsUser: true))
        try await ChangesFixture.wait("agent synced") { app.store.state.pane(pane)?.agent?.state == .waiting }

        let popover = TriagePopoverController(app: app)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 372, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.close() }
        win.contentView = popover.view
        popover.reload()

        func findEditableField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, !field.isHidden { return field }
            for sub in view.subviews {
                if let found = findEditableField(in: sub) { return found }
            }
            return nil
        }

        let field = try XCTUnwrap(findEditableField(in: popover.view), "quick reply field rendered")
        XCTAssertTrue(win.makeFirstResponder(field))
        field.stringValue = "in-progress typing"
        XCTAssertTrue(popover.isEditingTextField)

        // Background reload must defer instead of wiping the active text field.
        popover.reload()
        XCTAssertTrue(popover.pendingReload)
        XCTAssertNotNil(field.superview, "field must remain attached during background sync")
        XCTAssertEqual(field.stringValue, "in-progress typing")
    }

    func testTurnReviewDrawerPersistsWhenInspectorClosedAndPreservesPinnedTurn() async throws {
        let savedDefaults = ChangesFixture.prepare(features: "agent.turns,pane.keys")
        defer { ChangesFixture.restore(savedDefaults) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)

        let turn1 = AgentTurn(turnId: 1, prompt: "First prompt", startedAt: 1000, endedAt: 1005, state: "done",
                              summary: "First summary", fullReply: "Full first reply")
        let turn2 = AgentTurn(turnId: 2, prompt: "Second prompt", startedAt: 2000, endedAt: 2008, state: "done",
                              summary: "Second summary", fullReply: "Full second reply")
        fake.setAgentTurns(pane, turns: [turn1, turn2], active: nil)
        XCTAssertFalse(app.isFileSidebarShown, "right inspector starts closed")

        app.openTurnReviewDrawer(turn: nil)
        try await ChangesFixture.wait("latest turn loaded") { app.turnReviewDrawer?.currentCard?.turn.turnId == 2 }
        XCTAssertEqual(app.turnReviewDrawer?.currentCard?.turn.fullReply, "Full second reply")

        // A subsequent sync() with the right inspector closed must NOT wipe the drawer blank.
        app.refreshTurnReviewDrawerIfShown()
        XCTAssertEqual(app.turnReviewDrawer?.currentCard?.turn.turnId, 2, "must not wipe loaded turn when inspector is closed")

        // Opening a historical turn pins it so refreshTurnReviewDrawerIfShown() never overwrites it with latestTurn.
        app.openTurnReviewDrawer(turn: turn1)
        try await ChangesFixture.wait("historical turn loaded") { app.turnReviewDrawer?.currentCard?.turn.turnId == 1 }
        app.refreshTurnReviewDrawerIfShown()
        XCTAssertEqual(app.turnReviewDrawer?.currentCard?.turn.turnId, 1, "pinned historical turn must not be overwritten")
        app.closeTurnReviewDrawer()
    }

    func testAskBarAndTriagePopoverSanitizeUntrustedPermissionText() async throws {
        let prevSettle = AskBar.settleDelay
        defer { AskBar.settleDelay = prevSettle }

        let maliciousTool = "Bash\u{202E}evil"
        let maliciousSummary = "echo \u{1B}[31mhello\u{202E}world"
        let maliciousChoice = "Option\u{202E}A\u{1B}[0m"
        let req = PermissionRequest(id: "req-bidi", tool: maliciousTool, summary: maliciousSummary, choices: [maliciousChoice])

        func collectStrings(in v: NSView) -> [String] {
            var out: [String] = []
            if let tf = v as? NSTextField { out.append(tf.stringValue) }
            if let tv = v as? NSTextView { out.append(tv.string) }
            if let btn = v as? NSButton { out.append(btn.title) }
            for sub in v.subviews { out.append(contentsOf: collectStrings(in: sub)) }
            return out
        }

        // 1. AskBar label, choice title, and inspect popover body must neutralize bidi/ANSI controls.
        let bar = AskBar(req)
        bar.show(req, more: 0, choices: [maliciousChoice])
        XCTAssertFalse(bar.label.stringValue.contains("\u{202E}"), "AskBar label must neutralize bidi override")
        XCTAssertFalse(bar.label.stringValue.contains("\u{1B}"), "AskBar label must neutralize ESC")
        let choiceBtn = try XCTUnwrap(bar.choiceButtons.first)
        XCTAssertFalse(choiceBtn.title.contains("\u{202E}"))
        XCTAssertFalse(choiceBtn.title.contains("\u{1B}"))

        var sentChoice: String?
        bar.onChoose = { sentChoice = $0 }
        AskBar.settleDelay = 0
        bar.show(PermissionRequest(id: "req-bidi-2", tool: maliciousTool, summary: maliciousSummary, choices: [maliciousChoice]),
                 more: 0, choices: [maliciousChoice])
        bar.choiceButtons.first?.performClick(nil)
        XCTAssertEqual(sentChoice, maliciousChoice, "choice tap still delivers raw choice text to agent")

        bar.toggleInspectPopover()
        let popContent = try XCTUnwrap(bar.detailPopover?.contentViewController?.view)
        let rendered = collectStrings(in: popContent).joined(separator: "\n")
        XCTAssertTrue(rendered.contains("evil"))
        XCTAssertFalse(rendered.contains("\u{202E}"), "Inspect popover must neutralize bidi override")
        XCTAssertFalse(rendered.contains("\u{1B}"), "Inspect popover must neutralize ESC")
        bar.detailPopover?.performClose(nil)

        // 2. QuickReplyBar sanitizes displayed choice titles while delivering raw text.
        var quickSent: String?
        let quick = QuickReplyBar(placeholder: "Reply to Claude…", choices: [maliciousChoice])
        quick.onSend = { quickSent = $0 }
        XCTAssertFalse(quick.choiceButtons.first?.title.contains("\u{202E}") == true)
        quick.choiceButtons.first?.performClick(nil)
        XCTAssertEqual(quickSent, maliciousChoice)

        // 3. TriagePopover sanitizes permission questions, headlines, and choice titles.
        let savedDefaults = ChangesFixture.prepare(features: "pane.keys,agent.decide")
        defer { ChangesFixture.restore(savedDefaults) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        fake.setAgent(pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", message: maliciousSummary,
                                      attention: true, requests: [req], needsUser: true, choices: [maliciousChoice]))
        try await ChangesFixture.wait("malicious agent synced") { app.store.state.pane(pane)?.agent?.pendingRequests.first?.id == req.id }

        let popover = TriagePopoverController(app: app)
        _ = popover.view
        popover.reload(force: true)
        let popoverText = collectStrings(in: popover.view).joined(separator: "\n")
        XCTAssertTrue(popoverText.contains("evil"))
        XCTAssertFalse(popoverText.contains("\u{202E}"), "TriagePopover must neutralize bidi override")
        XCTAssertFalse(popoverText.contains("\u{1B}"), "TriagePopover must neutralize ESC")
    }
}
