import AppKit
import ClothoKit

// Keeps the window in step with the daemons' models: the sidebar (every machine), the tab bar, pane views
// and keyboard focus (the focused machine) all redraw on every change. User actions go to the focused
// machine's backend, and their effects come back as model events.
extension AppDelegate {
    var backend: SessionBackend { store.backend }

    /// Runs a backend command, logging failures (the effect of a command arrives as a model change).
    func run(_ name: String = #function, _ command: @escaping (SessionBackend) async throws -> Void) {
        let backend = backend
        Task { @MainActor in
            do {
                try await command(backend)
            } catch {
                log("\(name) failed: \(error)")
            }
        }
    }

    /// Focuses a workspace, tab or pane on a machine: shown at once, from the local model, then sent to
    /// the daemon (ModelStore.showFocus / sendFocus). The machine switches after the local focus is in
    /// place, so switching shows the clicked workspace rather than the machine's previous one first.
    /// FocusWaitsForDaemon=YES restores the old way (nothing changes until the daemon's state arrives),
    /// to compare timings with TraceClicks.
    func focusNow(_ target: FocusTarget, on key: MachineKey, trace: String) {
        guard let store = connections[key]?.store else { return }
        ClickTrace.begin("\(trace) @\(key == Self.localKey ? "local" : "remote")", machine: key, tab: store.state.focusing(target)?.focus.tab)
        if UserDefaults.standard.bool(forKey: "FocusWaitsForDaemon") {
            focus(machine: key)
            let backend = store.backend
            Task { @MainActor in try? await backend.focus(target) }
            return
        }
        let switching = connections[key] != nil && focusedMachine != key
        if switching { focusedMachine = key }
        let before = store.state
        store.showFocus(target)
        if switching && store.state == before { sync() }
        Task { @MainActor in
            do {
                try await store.sendFocus(target)
            } catch {
                log("focus \(target) on \(key) failed: \(error)")
            }
        }
    }

    var activeTerminal: PaneTerminalView? {
        store.focusedPane.flatMap { paneHosts[PaneKey(machine: focusedMachine, pane: $0.id)]?.terminal }
    }

    // MARK: Model → views

    func sync() {
        guard sidebar != nil else {
            syncUnifiedViews(agents: agentEntries())
            return
        }
        let state = store.state
        if UserDefaults.standard.bool(forKey: "LogModel") {
            log("\(focusedMachine) state rev \(state.rev) focus \(state.focus) layouts \(state.workspaces.flatMap(\.tabs).map(\.layout))")
        }
        let workspace = store.focusedWorkspace
        let tab = store.focusedTab

        settingsWindow?.refreshIfNeeded()
        followFocusedPaneInFileSidebar()
        closeChangesDiffIfMoved()
        closeFilePreviewIfMoved()
        pruneWorkspaceHighlights()
        // An open command bar picks up the change once, after this pass.
        quickOpen?.setNeedsReload()
        let agents = agentEntries()
        if !useUnifiedViews || viewCanvas == nil {
            ClickTrace.measure("sidebar update") {
                sidebar.update(agents: agents, groups: sidebarGroups())
            }
        }
        updateDockBadge(agents)
        menuBarController?.update(entries: agents)
        if isOverviewShown { updateOverview(agents: agents) }
        syncSecondaryWindows()
        let tabs = (workspace?.tabs ?? []).map {
            (id: $0.id, title: store.displayTitle(of: $0), custom: $0.title, maximized: maximized[tabKey($0.id)] != nil,
             mark: agentMark(machine: focusedMachine, panes: $0.layout.panes)?.mark,
             agent: mostUrgentAgent(machine: focusedMachine, panes: $0.layout.panes)?.kindName)
        }
        tabBar.machine = focusedMachine
        tabBar.workspace = workspace?.id
        tabBar.breadcrumb = workspace.flatMap { workspace in
            tab.map { (machine: focusedConnection.title, workspace: workspace.name, tab: store.displayTitle(of: $0)) }
        }
        tabBar.update(tabs: tabs, selected: tab?.id)
        // Progress goes beside the rebuild paths, never through them: it moves up to once a second.
        tabBar.setProgress(tabProgress(workspace?.tabs ?? [], in: store))
        sidebar.setProgress(agentProgress(agents))

        // One view per pane on every connected machine, kept while the pane exists so its screen survives
        // tab and machine switches.
        var live = Set<PaneKey>()
        for (key, session) in connections {
            for pane in session.store.state.panes where pane.exited == nil { live.insert(PaneKey(machine: key, pane: pane.id)) }
        }
        for (key, host) in paneHosts where !live.contains(key) {
            host.detach()
            paneHosts[key] = nil
        }

        if useUnifiedViews, viewCanvas != nil {
            syncUnifiedViews(agents: agents)
            if !viewStore.roots.isEmpty {
                // Keep automatic keyboard focus behavior identical to legacy mode: give the active terminal
                // the keyboard unless an overlay/sheet/sidebar/inspector/cover holds it, honoring quiet focus.
                let listKeepsKeyboard = inspectorKeepsKeyboard()
                if let primaryRootID = viewStore.windows[primaryWindowID]?.activeRoot,
                   let activeView = viewStore.activeView(in: primaryRootID),
                   case .terminal(let m, let paneID) = activeView.content,
                   let host = paneHosts[PaneKey(machine: m, pane: paneID)],
                   shortcutsOverlay == nil, fileBrowser == nil, quickOpen == nil,
                   window.attachedSheet == nil, window.firstResponder !== host.terminal,
                   !sidebar.hasKeyboard, !sidebar.isEditing, !tabBar.isEditing,
                   !Self.isTypingInAField(window), !listKeepsKeyboard, !isPaneAreaCovered {
                    if UserAction.isRecentOrCameForward(within: Self.userFocusWindow) {
                        window.makeFirstResponder(host.terminal)
                    } else {
                        let terminal = host.terminal
                        let take = { terminal.takeKeyboardQuietly(in: self.window) }
                        if let reporter = paneFocusReporter {
                            reporter.quietly(take) { [weak terminal] in terminal?.payFocusIn() }
                        } else {
                            take()
                        }
                    }
                }
                syncUserPresenceIfNeeded()
                return
            }
            // No roots yet (e.g. still connecting to daemon): render standard empty/connecting state.
            sidebar.updateUnifiedViews(
                agents: agents,
                items: [],
                machineGroups: unifiedSidebarMachineGroups(items: []),
                machineChoices: machinePickerChoices(),
                grouping: SidebarViewsGrouping.current
            )
            sidebar.setProgress(agentProgress(agents))
        }
        maximized = maximized.filter { key, pane in connections[key.machine]?.store.state.tab(key.tab)?.layout.contains(pane) == true }

        var shown: [PaneID: PaneHostView] = [:]
        for id in tab?.layout.panes ?? [] {
            let key = PaneKey(machine: focusedMachine, pane: id)
            guard let pane = state.pane(id), live.contains(key) else { continue }
            shown[id] = paneHosts[key] ?? makeHost(for: pane, on: focusedConnection)
        }
        let maximizedPane = tab.flatMap { maximized[tabKey($0.id)] }
        splitView.show(tab?.layout, hosts: shown, maximized: maximizedPane)
        if let target = ClickTrace.target, target.machine == focusedMachine, let id = target.tab, tab?.id == id {
            ClickTrace.mark("selected")
            if tab?.layout.panes.allSatisfy({ shown[$0] != nil }) == true { ClickTrace.mark("shown") }
            DispatchQueue.main.async { ClickTrace.mark("painted") }
        }

        let focusedPane = store.focusedPane?.id
        for (id, host) in shown {
            host.isFocusedPane = id == focusedPane
            host.showsFocusRing = shown.count > 1 && maximizedPane == nil
            host.restored = state.pane(id)?.restored
            let paneGit = git(id, in: store)
            host.git = paneGit
            // The header, the outline and the ask bar. An agent on a machine whose agents aren't watched
            // shows nowhere, so not here either.
            let pane = state.pane(id)
            let chrome = PaneChrome(agent: monitorsAgents(focusedMachine) ? pane?.agent : nil, command: pane?.command, cwd: pane?.cwd,
                                    home: store.hello?.machine?.home, canDecide: store.features.contains(.agentDecide),
                                    progress: showsProgress(store) ? pane?.progress : nil,
                                    git: paneGit)
            host.chrome = withAnswer(chrome, machine: focusedMachine, pane: id)
            // The 30 s clock (`agentClock`) lands here, so the header's time moves on.
            host.refreshElapsed()
        }

        let machineName = focusedConnection.title
        emptyLabel.stringValue = ""
        if !store.isConnected && store.state.workspaces.isEmpty {
            emptyState.isHidden = true
            emptyLabel.stringValue = "Connecting to \(machineName)…"
        } else if workspace == nil {
            emptyState.show(symbol: "square.stack.3d.up", title: machineName, line: "No workspaces on this machine yet.",
                            action: "New Workspace", shortcut: "⌘N") { [weak self] in self?.newWorkspace(nil) }
        } else if let workspace, tab == nil {
            emptyState.show(symbol: "terminal", title: workspace.name, line: "This workspace has no tabs open.",
                            action: "New Tab", shortcut: "⌘T") { [weak self] in self?.newTab(nil) }
        } else {
            emptyState.isHidden = true
        }
        let place = focusedMachine == Self.localKey ? workspace?.name : workspace.map { "\($0.name) on \(machineName)" }
        window.title = tab.map { "\(store.displayTitle(of: $0)) — \(place ?? "")" } ?? "Clotho"

        // Keyboard focus follows the daemon's focus, unless an overlay (the command bar previews tabs while
        // keeping the keyboard), a sheet, the sidebar, the inspector's Changes or Activity list, the Overview
        // or the centre diff (every reply to `git.changes` comes with a `pane` event, so without this the arrow keys in
        // the list lost the keyboard mid-use; the list keeps it only while the focus stays where it was, so
        // a new or another Tab still gets the keyboard), or a name being edited has it: in the sidebar (the
        // rename that follows New Workspace starts before the workspace's focus lands), in the tab bar, or
        // any other field being typed in. A sync runs on every retitle and output, so without this a busy
        // pane took the cursor out of a tab's name mid-rename.
        let listKeepsKeyboard = inspectorKeepsKeyboard()
        if let focusedPane, let host = shown[focusedPane], shortcutsOverlay == nil, fileBrowser == nil, quickOpen == nil,
           window.attachedSheet == nil, window.firstResponder !== host.terminal, !sidebar.hasKeyboard, !sidebar.isEditing,
           !tabBar.isEditing, !Self.isTypingInAField(window), !listKeepsKeyboard, !isPaneAreaCovered {
            if UserAction.isRecentOrCameForward(within: Self.userFocusWindow) {
                window.makeFirstResponder(host.terminal)
            } else {
                // Nothing the user did moved the focus here (another device focused the pane, a pane exited):
                // the pane takes the keyboard, but the daemon must not hear the user is at it. So no
                // `pane.focus` (PaneFocus.swift), and the terminal's focus-in report (ESC [ I, when the
                // pane's app has mode 1004 on) is held back rather than sent as input. Both are owed until the
                // user next does something in the window, and paid together then.
                if UserDefaults.standard.bool(forKey: "LogModel") || UserDefaults.standard.bool(forKey: "TraceFocus") {
                    log("pane \(focusedPane) on \(focusedMachine) takes the keyboard with no user action behind it: no pane.focus, no focus report")
                }
                let terminal = host.terminal
                let take = { terminal.takeKeyboardQuietly(in: self.window) }
                if let reporter = paneFocusReporter {
                    reporter.quietly(take) { [weak terminal] in terminal?.payFocusIn() }
                } else {
                    take()
                }
            }
        }
        syncUserPresenceIfNeeded()
    }

    /// A focus change this long after a key or mouse event (or after the app came forward) is the user's:
    /// long enough for the round trip to a remote daemon after a tab click.
    static let userFocusWindow: TimeInterval = 2

    private func makeHost(for pane: Pane, on session: MachineConnection) -> PaneHostView {
        let key = PaneKey(machine: session.key, pane: pane.id)
        let host = PaneHostView(pane: pane, store: session.store, font: Self.terminalFont(size: terminalFontSize))
        host.warmRetention = warmPaneRetention
        host.terminal.machine = session.key
        host.terminal.onDropFiles = { [weak self] urls in self?.dropFiles(urls, on: key) }
        host.terminal.onPaste = { [weak self] terminal in self?.handleTerminalPaste(into: terminal, key: .command) ?? false }
        host.terminal.onOpenLink = { [weak self] target in self?.openSemanticTerminalLink(target, machine: key.machine, pane: key.pane) }
        host.terminal.contextMenu = { [weak self] in self?.paneMenu(for: key) }
        host.terminal.isCovered = { [weak self] in self?.isPaneAreaCovered == true }
        host.onReturnKeyboard = { [weak self, weak host] in self?.returnKeyboard(to: host?.terminal) }
        host.onDecide = { [weak self] request, decision, message in
            self?.decide(machine: key.machine, pane: key.pane, request: request, decision, message: message)
        }
        host.onAnswer = { [weak self] request, answers in
            self?.decide(machine: key.machine, pane: key.pane, request: request, .allow, answers: answers)
        }
        host.onChoose = { [weak self] choice in
            self?.reply(machine: key.machine, pane: key.pane, text: choice, keys: ["enter"])
        }
        host.onAnswerQuestion = { [weak self] target, answer in
            self?.answerQuestion(machine: key.machine, pane: key.pane, target: target, answer)
        }
        if let cachedScreen = launchCache.screenSnapshot(machine: session.key, pane: pane.id) {
            host.seedCachedScreen(cachedScreen)
        }
        host.agentMenu = { [weak self, weak session] in
            guard let self else { return nil }
            // The quick replies only when the agent itself says it waits for the user, as in the inbox.
            let agent = session?.store.state.pane(key.pane)?.agent
            let canReply = session?.store.hello?.features.contains(.paneKeys) == true && agent?.state == .waiting
                && agent?.needsAttention == true && agent?.acceptsReplies == true
            return agentMenu(machine: key.machine, pane: key.pane, canReply: canReply)
        }
        host.onClose = { [weak self] in
            guard let self, focusedMachine == key.machine else { return }
            close(pane: key.pane)
        }
        host.onShowChanges = { [weak self] in self?.showInspector(.changes, takeKeyboard: true) }
        host.header.onSplitRight = { [weak self] in
            guard let self, focusedMachine == key.machine, let pane = store.state.pane(key.pane) else { return }
            self.split(pane, .right)
        }
        host.header.onToggleMaximize = { [weak self] in
            guard let self, focusedMachine == key.machine else { return }
            self.toggleMaximize(key.pane)
        }
        host.header.onResolve = { [weak self] in
            self?.resolveAgent(machine: key.machine, pane: key.pane)
        }
        paneHosts[key] = host
        return host
    }

    // Clicking into a pane focuses it in its daemon, which every client shares.
    func firstResponderChanged() {
        // TraceFocus=YES logs who gave a terminal the keyboard (KVO runs inside makeFirstResponder), for
        // chasing focus taken from a field.
        if UserDefaults.standard.bool(forKey: "TraceFocus"), let terminal = window.firstResponder as? PaneTerminalView {
            let frames = Thread.callStackSymbols.dropFirst(2).prefix(14).compactMap { line -> String? in
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                return parts.count > 3 ? String(parts[3]) : nil
            }
            log("focus: pane \(terminal.paneID) took the keyboard: \(frames.joined(separator: " < "))")
        }
        if window.firstResponder is PaneTerminalView { paneFocusReporter?.note("pane took the keyboard") }
        guard let terminal = window.firstResponder as? PaneTerminalView, let session = connections[terminal.machine] else { return }
        if useUnifiedViews, let loc = viewStore.view(forTerminal: PaneKey(machine: terminal.machine, pane: terminal.paneID)) {
            if viewStore.roots[loc.root]?.focusedGroup != loc.group {
                viewStore.focusGroup(loc.group)
            }
        }
        guard session.store.state.focus.pane != terminal.paneID, session.store.state.pane(terminal.paneID) != nil else { return }
        focusNow(.pane(terminal.paneID), on: terminal.machine, trace: "pane \(terminal.paneID)")
    }

    /// Whether a terminal bell in `(machine, pane)` should bounce the Dock icon: never for muted,
    /// `action_only`, snoozed, or unmonitored panes/workspaces/machines.
    func shouldBounceForBell(machine: MachineKey, pane: PaneID, now: Date = Date()) -> Bool {
        guard monitorsAgents(machine), let store = connections[machine]?.store else { return false }
        let paneModel = store.state.pane(pane)
        if paneModel?.agent?.isMuted == true { return false }
        let workspace = store.state.location(of: pane)?.workspace
        let settings = store.settings
        if AlertCoordinator.isSnoozed(pane: paneModel, workspace: workspace, machine: settings, now: now) { return false }
        let mode = AlertCoordinator.effectiveMode(pane: paneModel, workspace: workspace, machine: settings)
        if mode == .muted || mode == .actionOnly { return false }
        return true
    }

    func bell(_ pane: PaneID, on machine: MachineKey? = nil) {
        let key = machine ?? focusedMachine
        guard !NSApp.isActive, shouldBounceForBell(machine: key, pane: pane) else { return }
        NSApp.requestUserAttention(.informationalRequest)
    }

    // MARK: Spawning

    /// New panes start at the size they'll be shown at, so the shell doesn't draw its first prompt at 80×24.
    func spawnOptions(cwd: String? = nil, size: CGSize? = nil) -> SpawnOptions {
        var options = SpawnOptions(cwd: cwd)
        if let host = paneHosts.values.first(where: { $0.window != nil }) ?? paneHosts.values.first {
            let fitted = host.fittedSize(in: size ?? splitView.bounds.size)
            options.cols = fitted.cols
            options.rows = fitted.rows
        }
        return options
    }

    // MARK: Renaming (in place, in the sidebar and the tab bar)

    /// A dropped workspace or tab: shown at once, then made on the daemon; a refused move goes back.
    func move(_ request: MoveRequest, on key: MachineKey) {
        guard let store = connections[key]?.store, let id = store.showMove(request) else { return }
        log("move \(request) on \(key)")
        Task { @MainActor in
            do { try await store.sendMove(request, id: id) } catch { log("move \(request) on \(key) failed: \(error)") }
        }
    }

    func renameWorkspace(_ id: WorkspaceID) {
        sidebar.beginRename(focusedMachine, id)
    }

    /// Whether the window's keyboard is in a text field being edited (its field editor has it).
    static func isTypingInAField(_ window: NSWindow) -> Bool {
        (window.firstResponder as? NSTextView)?.isFieldEditor == true
    }

    func renameTab(withID id: TabID) {
        tabBar.beginRename(id)
    }

    /// The terminal takes the keyboard back after an inline rename, unless the click that ended it
    /// went to something else that takes typing.
    func focusTerminalAfterEdit() {
        guard window.firstResponder == nil || window.firstResponder === window else { return }
        returnKeyboardToPanes()
    }

    /// Keys the window handles before the terminal sees them. ⌘↩ and ⌘. answer a pane's permission
    /// request while its ask bar shows. Mac editing keys in a pane (Shift-Return,
    /// ⌘←, ⌘→, ⌘⌫) go out the way other Mac terminals send them; see `sendEditingKey`. Ctrl-Return
    /// renames the current workspace in place (Finder's rename is Return on a selected item; the
    /// terminal needs plain Return, so the sidebar takes it with Control).
    func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === window else { return event }
            // Typing in a pane that took the keyboard without the user (see `sync`) is the user at it.
            paneFocusReporter?.userActed()
            if let terminal = window.firstResponder as? PaneTerminalView {
                // Vim Keyboard Copy Mode (`⇧⌘X`): consumes navigation, search, selection & yank keys while active.
                if let host = terminal.superview as? PaneHostView, let copyMode = host.copyMode,
                   copyMode.handleKeyEvent(event) { return nil }
                // ⌘↩ allows and ⌘. denies the permission request shown in this pane (AskBar.swift). Only
                // then: with no request showing, ⌘. reaches the terminal as before.
                if PaneHostView.handleAskKey(event, firstResponder: terminal) { return nil }
                if terminal.sendEditingKey(event) { return nil }
                // ⌃V with an image, for an agent on another machine (see ImagePaste).
                if event.charactersIgnoringModifiers?.lowercased() == "v", event.modifierFlags.intersection([.shift, .control, .option, .command]) == .control,
                   pasteImage(into: terminal, key: .control) { return nil }
            }
            guard [36, 76].contains(event.keyCode), event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control,
                  !(window.firstResponder is NSText) else { return event }
            renameActiveWorkspace(nil)
            return nil
        }
    }

    // MARK: Closing (each asks first; see confirmClose)

    func closeWorkspace(_ id: WorkspaceID) {
        confirmClose("Workspace", info: "This closes all of its tabs and panes, and stops anything running in them.",
                     allowSkipping: false) { [weak self] in self?.run { try await $0.closeWorkspace(id) } }
    }

    func closeTab(_ id: TabID) {
        confirmClose("Tab", info: "This closes all of its panes and stops anything running in them.") { [weak self] in
            self?.run { try await $0.closeTab(id) }
        }
    }

    /// Rich right-click context menu for a tab in `TabBarView`: Rename (inline), New Worktree Tab,
    /// Duplicate in Folder, Open Beside, Move to Workspace, Close Others, Close.
    func tabMenu(for tabID: TabID) -> NSMenu {
        let menu = NSMenu()
        let key = focusedMachine
        let currentStore = store
        let workspace = currentStore.state.workspace(containing: tabID)
        let tab = workspace?.tabs.first { $0.id == tabID }
        let activePane = tab.flatMap { currentStore.state.pane($0.activePane) }

        menu.addItem(ClosureMenuItem(title: "Rename Tab") { [weak self] in
            self?.tabBar.beginRename(tabID)
        })
        if currentStore.features.contains(.worktree), let cwd = activePane?.cwd, activePane?.git != nil {
            menu.addItem(ClosureMenuItem(title: "New Worktree Tab…") { [weak self] in
                guard let self, let wsID = workspace?.id else { return }
                self.focusNow(.tab(tabID), on: key, trace: "tab menu worktree")
                let _ = cwd
                let _ = wsID
                self.newWorktreeTab(nil)
            })
        }
        if let wsID = workspace?.id {
            menu.addItem(ClosureMenuItem(title: "Duplicate in Folder") { [weak self] in
                guard let self else { return }
                let cwd = activePane?.cwd
                Task { @MainActor in
                    _ = try? await currentStore.backend.createTab(in: wsID, spawn: self.spawnOptions(cwd: cwd))
                }
            })
        }
        if let focusedPane = currentStore.focusedPane?.id, tabID != currentStore.focusedTab?.id,
           currentStore.features.contains(.paneMove) {
            menu.addItem(ClosureMenuItem(title: "Open Beside This Pane") { [weak self] in
                self?.openBeside(tab: tabID, beside: focusedPane, in: currentStore)
            })
        }
        if let ws = workspace, currentStore.features.contains(.move) {
            let otherWorkspaces = currentStore.state.workspaces.filter { $0.id != ws.id }
            if !otherWorkspaces.isEmpty {
                let moveSub = NSMenu(title: "Move to Workspace")
                for dest in otherWorkspaces {
                    moveSub.addItem(ClosureMenuItem(title: dest.name) { [weak self] in
                        self?.move(.tab(tabID, workspace: dest.id, index: dest.tabs.count, focus: false), on: key)
                    })
                }
                let moveItem = NSMenuItem(title: "Move to Workspace", action: nil, keyEquivalent: "")
                moveItem.submenu = moveSub
                menu.addItem(moveItem)
            }
        }
        menu.addItem(.separator())
        if let ws = workspace, ws.tabs.count > 1 {
            let others = ws.tabs.filter { $0.id != tabID }.map(\.id)
            menu.addItem(ClosureMenuItem(title: "Close Other Tabs") { [weak self] in
                self?.confirmClose("Other Tabs", info: "This closes \(others.count) other tab\(others.count == 1 ? "" : "s") in \(ws.name).") {
                    Task { @MainActor in
                        for other in others { try? await currentStore.backend.closeTab(other) }
                    }
                }
            })
        }
        menu.addItem(ClosureMenuItem(title: "Close Tab") { [weak self] in
            self?.closeTab(tabID)
        })
        return menu
    }
}

extension AppDelegate {
    /// Shows a notice under the tab bar, replacing any earlier one. It never blocks the window.
    func showNotice(_ message: String, detail: String?, action: String?, then onAction: (() -> Void)?) {
        hideNotice()
        let bar = NoticeBar(message: message, detail: detail, action: action, onAction: onAction) { [weak self] in self?.hideNotice() }
        bar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(bar, positioned: .above, relativeTo: splitView)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: splitView.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: splitView.trailingAnchor),
        ])
        noticeBar = bar
        // One shown while the Overview is up is under it.
        updateCoveredAccessibility()
        container.layoutSubtreeIfNeeded()
        splitTop.constant = bar.fittingSize.height
    }

    func hideNotice() {
        noticeBar?.removeFromSuperview()
        noticeBar = nil
        splitTop?.constant = 0
    }

    // MARK: Phase 4 Terminal Copy, Semantic Copy, Copy Mode & OSC 133 Command Jump

    /// `⌥⇧⌘C`: Clean Copy — strips TUI box gutters (`│`, `┃`, `║`, box borders) via `TerminalCopy.smartClean`.
    @objc func cleanCopyActivePane(_ sender: Any?) {
        focusedPaneHostForAction()?.terminal.cleanCopy()
    }

    /// `⇧⌘X`: Toggles Vim Keyboard Copy Mode on the focused pane.
    @objc func toggleCopyMode(_ sender: Any?) {
        focusedPaneHostForAction()?.toggleCopyMode()
    }

    /// `⌥⌘C`: 1-key Semantic Copy — copies the agent's last reply (`agent.turns`) if present,
    /// otherwise the last OSC 133 shell command output (`pane.command_output`).
    @objc func semanticCopyActivePane(_ sender: Any?) {
        guard let host = focusedPaneHostForAction() else { return }
        let key = PaneKey(machine: host.terminal.machine, pane: host.paneID)
        guard let session = connections[key.machine] else { return }
        let paneModel = session.store.state.pane(key.pane)
        if paneModel?.agent != nil {
            copyLastAgentReply(sender)
        } else {
            copyLastCommandOutput(sender)
        }
    }

    /// Copies the active pane agent's last reply (`agent.turns`, falling back to `agent.plainMessage`).
    @objc func copyLastAgentReply(_ sender: Any?) {
        guard let host = focusedPaneHostForAction() else { return }
        copyLastAgentReply(on: host)
    }

    func copyLastAgentReply(on host: PaneHostView) {
        let key = PaneKey(machine: host.terminal.machine, pane: host.paneID)
        guard let session = connections[key.machine] else { return }
        let fallback = session.store.state.pane(key.pane)?.agent?.plainMessage

        Task { @MainActor [weak self, weak host] in
            var text: String?
            if session.store.features.contains(.agentTurns),
               let result = try? await session.store.backend.agentTurns(key.pane, limit: 10, sinceTurn: nil) {
                let candidate = result.turns.reversed().first { ($0.fullReply?.isEmpty == false) || ($0.summary?.isEmpty == false) }
                    ?? result.active
                text = candidate?.fullReply ?? candidate?.summary
            }
            text = text ?? fallback
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                host?.showToast("No agent reply to copy")
                return
            }
            self?.writeToClipboard(TerminalCopy.smartClean(text), on: host, toast: "Copied last reply")
        }
    }

    /// Copies the last OSC 133 command output (`pane.command_output`) from the active pane.
    @objc func copyLastCommandOutput(_ sender: Any?) {
        guard let host = focusedPaneHostForAction() else { return }
        copyLastCommandOutput(on: host)
    }

    func copyLastCommandOutput(on host: PaneHostView) {
        let key = PaneKey(machine: host.terminal.machine, pane: host.paneID)
        guard let session = connections[key.machine] else { return }

        guard session.store.features.contains(.paneCommands) else {
            host.showToast("Command output unavailable")
            return
        }
        Task { @MainActor [weak self, weak host] in
            do {
                let out = try await session.store.backend.paneCommandOutput(key.pane, index: nil)
                let cleaned = TerminalCopy.smartClean(out.output)
                guard !cleaned.isEmpty else {
                    host?.showToast("Last command had no output")
                    return
                }
                self?.writeToClipboard(cleaned, on: host, toast: "Copied last output")
            } catch {
                host?.showToast("No command output to copy")
            }
        }
    }

    /// Extracts fenced code blocks (`TerminalCopy.extractCodeBlocks`) from the agent's last reply or
    /// last command output and copies the most recent code block cleanly.
    @objc func copyLastCodeBlock(_ sender: Any?) {
        guard let host = focusedPaneHostForAction() else { return }
        copyLastCodeBlock(on: host)
    }

    func copyLastCodeBlock(on host: PaneHostView) {
        let key = PaneKey(machine: host.terminal.machine, pane: host.paneID)
        guard let session = connections[key.machine] else { return }
        let fallbackMessage = session.store.state.pane(key.pane)?.agent?.message

        Task { @MainActor [weak self, weak host] in
            var sources: [String] = []
            if session.store.features.contains(.agentTurns),
               let turns = try? await session.store.backend.agentTurns(key.pane, limit: 10, sinceTurn: nil) {
                for turn in turns.turns.reversed() {
                    if let full = turn.fullReply, !full.isEmpty { sources.append(full) }
                }
            }
            if let fallbackMessage, !fallbackMessage.isEmpty { sources.append(fallbackMessage) }
            if session.store.features.contains(.paneCommands),
               let out = try? await session.store.backend.paneCommandOutput(key.pane, index: nil),
               !out.output.isEmpty {
                sources.append(out.output)
            }
            for src in sources {
                if let block = TerminalCopy.extractCodeBlocks(from: src).last, !block.code.isEmpty {
                    let langSuffix = block.language.map { " (\($0))" } ?? ""
                    self?.writeToClipboard(block.code, on: host, toast: "Copied code block\(langSuffix)")
                    return
                }
            }
            host?.showToast("No code block found")
        }
    }

    private func writeToClipboard(_ text: String, on host: PaneHostView?, toast: String) {
        if let writer = host?.terminal.writeClipboard {
            writer(text)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        host?.showToast(toast)
    }

    /// `⌘↑`: Jump scrollback up to the previous OSC 133 shell command prompt.
    @objc func jumpToPreviousCommand(_ sender: Any?) {
        jumpCommandPrompt(direction: .previous)
    }

    /// `⌘↓`: Jump scrollback down to the next OSC 133 shell command prompt.
    @objc func jumpToNextCommand(_ sender: Any?) {
        jumpCommandPrompt(direction: .next)
    }

    private func jumpCommandPrompt(direction: CommandJump.Direction) {
        guard let host = focusedPaneHostForAction() else { return }
        let key = PaneKey(machine: host.terminal.machine, pane: host.paneID)
        guard let session = connections[key.machine], session.store.features.contains(.paneCommands) else {
            host.showToast("Command prompts unavailable")
            return
        }
        Task { @MainActor [weak host] in
            guard let host, let geom = host.terminal.bufferGeometry else { return }
            guard let result = try? await session.store.backend.paneCommands(key.pane, limit: 200),
                  !result.commands.isEmpty else {
                host.showToast("No command marks recorded")
                return
            }
            if let row = CommandJump.targetRow(commands: result.commands, currentTop: geom.top,
                                               totalLines: geom.lineCount, direction: direction) {
                host.terminal.scrollTo(row: row)
            } else {
                host.showToast(direction == .previous ? "At oldest command" : "At newest command")
            }
        }
    }
}

/// Pure, testable OSC 133 command prompt scroll target calculator.
enum CommandJump {
    enum Direction {
        case previous
        case next
    }

    static func targetRow(commands: [CommandMark], currentTop: Int, totalLines: Int, direction: Direction) -> Int? {
        guard !commands.isEmpty, totalLines > 0 else { return nil }
        let maxReported = commands.map { max($0.rowStart, $0.rowEnd) }.max() ?? 0
        let offset = Int(maxReported) >= totalLines ? (Int(maxReported) - (totalLines - 1)) : 0
        let rows = Array(Set(commands.map { min(max(0, Int($0.rowStart) - offset), totalLines - 1) })).sorted()
        switch direction {
        case .previous:
            return rows.last { $0 < currentTop }
        case .next:
            return rows.first { $0 > currentTop }
        }
    }
}
