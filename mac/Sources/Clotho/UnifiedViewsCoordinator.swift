import AppKit
import ClothoKit

// Coordinates the unified View system (`ViewStore`, `ViewCanvasView`, `UnifiedSidebarViews`,
// drag-anywhere, desktop pop-out, and peer `ClothoWindowController` windows) across `AppDelegate`.
extension AppDelegate {
    static func makeViewStore() -> ViewStore {
        if NSClassFromString("XCTestCase") != nil {
            return ViewStore(storageURL: nil)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let folder = isDevBuild ? "Clotho Dev" : "Clotho"
        let url = appSupport.appendingPathComponent(folder).appendingPathComponent("views-layout.json")
        return ViewStore(storageURL: url)
    }

    /// The `ClothoWindowID` for whichever Clotho window is currently key (falling back to the primary window).
    var activeClothoWindowID: ClothoWindowID {
        if let keyWin = NSApp?.keyWindow,
           let peer = peerWindows.values.first(where: { $0.window === keyWin }) {
            return peer.windowID
        }
        return primaryWindowID
    }

    var activePeerController: ClothoWindowController? {
        guard let keyWin = NSApp?.keyWindow else { return nil }
        return peerWindows.values.first { $0.window === keyWin }
    }

    /// Initializes `ViewWindowBar`, `ViewCanvasView`, `ViewDrag.onPopOutAtPoint`, and unified sidebar wiring
    /// inside the primary window.
    func setupUnifiedViewsInPrimaryWindow() {
        viewStore.onChange = { [weak self] in
            self?.syncUnifiedViewsOnly()
        }

        if let existingMain = viewStore.windows.values.first(where: { $0.sidebarVisible }) ?? viewStore.windows.values.first {
            primaryWindowID = existingMain.id
        } else if let firstRoot = viewStore.sidebarOrder.first {
            primaryWindowID = viewStore.registerWindow(
                id: primaryWindowID,
                activeRoot: firstRoot,
                sidebarVisible: !isSidebarHidden,
                frame: window?.frame
            )
        }

        ViewDrag.onPopOutAtPoint = { [weak self] payload, screenPoint in
            self?.handlePopOutDrag(payload, at: screenPoint)
        }

        viewWindowBar = ViewWindowBar()
        viewWindowBar.translatesAutoresizingMaskIntoConstraints = false
        viewWindowBar.onNewWindow = { [weak self] in self?.openNewPeerWindow() }
        viewWindowBar.isHidden = !useUnifiedViews
        container.addSubview(viewWindowBar, positioned: .above, relativeTo: tabBar)

        viewCanvas = ViewCanvasView()
        viewCanvas.translatesAutoresizingMaskIntoConstraints = false
        viewCanvas.isHidden = !useUnifiedViews
        viewCanvas.onRatioChange = { [weak self] splitID, ratio in
            guard let self, let rootID = self.viewStore.windows[self.primaryWindowID]?.activeRoot else { return }
            self.viewStore.setSplitRatio(splitID, ratio: ratio, in: rootID)
        }
        container.addSubview(viewCanvas, positioned: .above, relativeTo: splitView)

        var barConstraints: [NSLayoutConstraint] = [
            viewWindowBar.topAnchor.constraint(equalTo: tabBar.topAnchor),
            viewWindowBar.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor),
            viewWindowBar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            viewWindowBar.trailingAnchor.constraint(equalTo: fileSidebar.leadingAnchor),

            viewCanvas.topAnchor.constraint(equalTo: splitView.topAnchor),
            viewCanvas.bottomAnchor.constraint(equalTo: splitView.bottomAnchor),
            viewCanvas.leadingAnchor.constraint(equalTo: splitView.leadingAnchor),
            viewCanvas.trailingAnchor.constraint(equalTo: splitView.trailingAnchor),
        ]
        // Keep the top-bar title & action buttons mathematically clear of the window traffic lights,
        // sidebar toggle, and right inspector toggle at all times (including mid-animation!).
        if let sidebarToggle {
            barConstraints.append(viewWindowBar.titleStack.leadingAnchor.constraint(greaterThanOrEqualTo: sidebarToggle.trailingAnchor, constant: s(10)))
        }
        if let fileSidebarToggle {
            barConstraints.append(viewWindowBar.trailingStack.trailingAnchor.constraint(lessThanOrEqualTo: fileSidebarToggle.leadingAnchor, constant: -s(8)))
        }
        NSLayoutConstraint.activate(barConstraints)

        wireUnifiedSidebar(sidebar, forWindow: primaryWindowID)
        updatePrimaryViewWindowBarInsets()
    }

    func updatePrimaryViewWindowBarInsets(sidebarHidden: Bool? = nil, fileSidebarShown: Bool? = nil) {
        guard let viewWindowBar else { return }
        let isHidden = sidebarHidden ?? isSidebarHidden
        let rightShown = fileSidebarShown ?? isFileSidebarShown
        let leading = isHidden ? Self.hiddenTabBarInset : s(12)
        let trailing = rightShown ? s(10) : (Self.sidebarToggleSize + s(16))
        viewWindowBar.setInsets(leading: leading, trailing: trailing)
    }

    /// Wires unified Views sidebar actions (select, rename, `+` tab, `+` new View, drag-promote/merge) for any window's sidebar.
    func wireUnifiedSidebar(_ targetSidebar: SidebarView, forWindow windowID: ClothoWindowID) {
        targetSidebar.onSelectRootView = { [weak self] rootID in
            self?.selectRootView(rootID, in: windowID)
        }
        targetSidebar.onRenameRootView = { [weak self] rootID, title in
            self?.renameUnifiedRoot(rootID, to: title)
        }
        targetSidebar.onNewViewInRoot = { [weak self] rootID in
            self?.selectRootView(rootID, in: windowID)
            if let groupID = self?.viewStore.roots[rootID]?.focusedGroup {
                self?.createTerminalView(inGroup: groupID, splitDirection: nil, machine: nil)
            }
        }
        targetSidebar.onCreateRootView = { [weak self] machine in
            self?.createUnifiedRootView(on: machine, inWindow: windowID)
        }
        targetSidebar.onRootViewMenu = { [weak self] rootID in
            self?.rootViewContextMenu(rootID, windowID: windowID) ?? NSMenu()
        }
        targetSidebar.onToggleViewsGrouping = { [weak self] in
            self?.toggleSidebarViewsGrouping()
        }
        targetSidebar.onViewDropPromoteOrReorder = { [weak self] payload, index in
            self?.handleSidebarPromoteOrReorder(payload, index: index, windowID: windowID)
        }
        targetSidebar.onViewDropMergeIntoRoot = { [weak self] payload, targetRootID in
            self?.handleSidebarMerge(payload, into: targetRootID, windowID: windowID)
        }
        if targetSidebar !== sidebar {
            targetSidebar.onOpenAgent = { [weak self] machine, pane in self?.openAgent(machine: machine, pane: pane) }
            targetSidebar.onReplyAgent = { [weak self] machine, pane in self?.promptReply(machine: machine, pane: pane) }
            targetSidebar.onResolveAgent = { [weak self] machine, pane in self?.resolveAgent(machine: machine, pane: pane) }
            targetSidebar.onMuteAgent = { [weak self] machine, pane in self?.muteAgent(machine: machine, pane: pane, muted: true) }
            targetSidebar.agentRowMenu = { [weak self] machine, pane, canReply in
                self?.agentMenu(machine: machine, pane: pane, canReply: canReply) ?? NSMenu()
            }
            targetSidebar.agentsMenu = { [weak self] in self?.agentsNotificationMenu() ?? NSMenu() }
            targetSidebar.machineMenu = { [weak self] key in self?.menu(forMachine: key) ?? NSMenu() }
            targetSidebar.onReconnect = { [weak self] in self?.reconnect($0) }
            targetSidebar.onConnect = { [weak self] key in
                guard let self, let machine = self.remoteMachines.first(where: { $0.key == key }) else { return }
                self.connect(machine, show: true)
            }
            targetSidebar.footer.onSetAppearance = { [weak self] in self?.setAppearance($0) }
            targetSidebar.footer.onOverview = { [weak self] in self?.toggleOverview(nil) }
            wireSettingsButtons(targetSidebar)
        }
    }

    // MARK: Reconcile & Render

    /// Reconciles every connected machine's `ModelStore` into `viewStore` and updates the primary
    /// window + all open peer `ClothoWindowController`s.
    func syncUnifiedViews(agents: [AgentEntry]) {
        guard useUnifiedViews else { return }

        // 1. Reconcile every connected machine in deterministic order (local first, then saved machines).
        let orderedKeys: [MachineKey] = [Self.localKey] + remoteMachines.map(\.key)
        for key in orderedKeys {
            guard let session = connections[key] else { continue }
            viewStore.reconcile(machine: key, state: session.store.state)
        }

        // Ensure primary window follows the focused machine's active pane when the daemon focus moves
        // (e.g. Overview, Quick Open, cross-device focus), and otherwise points at a live root.
        let daemonFocusedRoot: RootViewID? = store.focusedPane.flatMap { pane in
            viewStore.view(forTerminal: PaneKey(machine: focusedMachine, pane: pane.id))?.root
        }
        if let targetRoot = daemonFocusedRoot ?? viewStore.sidebarOrder.first ?? viewStore.roots.keys.first {
            if let existing = viewStore.windows[primaryWindowID] {
                let currentRoot = existing.activeRoot
                let activeIsNonTerminal = viewStore.activeView(in: currentRoot)?.content.terminalKey == nil
                let shouldFollowDaemon: Bool = {
                    guard let daemonFocusedRoot, daemonFocusedRoot != currentRoot else { return false }
                    // Don't rip focus away if the user is currently looking at a non-terminal preview/diff
                    // or a cross-machine split that already contains this pane.
                    if activeIsNonTerminal { return false }
                    if let currentActive = viewStore.activeView(in: currentRoot)?.content.terminalKey,
                       currentActive.machine == focusedMachine, currentActive.pane == store.focusedPane?.id {
                        return false
                    }
                    return true
                }()
                if viewStore.roots[currentRoot] == nil || shouldFollowDaemon {
                    viewStore.updateWindow(primaryWindowID, activeRoot: targetRoot)
                }
            } else {
                viewStore.registerWindow(
                    id: primaryWindowID,
                    activeRoot: targetRoot,
                    sidebarVisible: !isSidebarHidden,
                    frame: window?.frame
                )
            }
        }

        // 2. Sync primary window chrome & canvas when initialized.
        if viewCanvas != nil, tabBar != nil, splitView != nil, viewWindowBar != nil, sidebar != nil {
            let hasRoots = !viewStore.roots.isEmpty
            tabBar.isHidden = hasRoots
            splitView.isHidden = hasRoots
            viewWindowBar.isHidden = !hasRoots
            viewCanvas.isHidden = !hasRoots

            if hasRoots {
                let primaryRootID = viewStore.windows[primaryWindowID]?.activeRoot
                let flatItems = unifiedSidebarItems(selectedRootID: primaryRootID)
                sidebar.updateUnifiedViews(
                    agents: agents,
                    items: flatItems,
                    machineGroups: unifiedSidebarMachineGroups(items: flatItems),
                    machineChoices: machinePickerChoices(),
                    grouping: SidebarViewsGrouping.current
                )
                sidebar.setProgress(agentProgress(agents))

                if let primaryRootID, viewStore.roots[primaryRootID] != nil {
                    let title = displayTitle(forRoot: primaryRootID)
                    let machines = machineNamesSummary(for: primaryRootID)
                    viewWindowBar.configure(title: title, subtitle: machines, showsDockButton: false)
                    updatePrimaryViewWindowBarInsets()
                    renderRoot(primaryRootID, into: viewCanvas, groupViews: &primaryGroupViews, windowID: primaryWindowID)
                    emptyState.isHidden = true
                    emptyLabel.stringValue = ""
                    window.title = "\(title) — Clotho"
                }
            }
        }

        // 3. Sync every open peer window.
        for peer in peerWindows.values {
            peer.sync(agents: agents)
        }

        // 4. Prune orphaned per-View FilePreviewView / ChangesDiffView instances.
        let liveViewIDs = Set(viewStore.views.keys)
        for id in viewFilePreviews.keys where !liveViewIDs.contains(id) {
            viewFilePreviews[id]?.stop()
            viewFilePreviews[id]?.removeFromSuperview()
            viewFilePreviews.removeValue(forKey: id)
        }
        for id in viewDiffViews.keys where !liveViewIDs.contains(id) {
            viewDiffViews[id]?.removeFromSuperview()
            viewDiffViews.removeValue(forKey: id)
        }
    }

    /// Lightweight re-sync triggered when `viewStore` mutates directly (drag, tab switch, rename, split).
    func syncUnifiedViewsOnly() {
        syncUnifiedViews(agents: agentEntries())
    }

    func toggleSidebarViewsGrouping() {
        SidebarViewsGrouping.current = (SidebarViewsGrouping.current == .byMachine) ? .flat : .byMachine
        syncUnifiedViewsOnly()
    }

    /// Groups unified Sidebar Views by machine (plus a `Multi-Machine` group whenever a View combines
    /// multiple machines), preserving each machine's live connection dot and offline `Connect` action.
    func unifiedSidebarMachineGroups(items: [UnifiedSidebarViewItem]) -> [UnifiedSidebarMachineGroup] {
        var multiMachineItems: [UnifiedSidebarViewItem] = []
        var itemsByMachine: [MachineKey: [UnifiedSidebarViewItem]] = [:]

        for item in items {
            let machines = viewStore.machines(in: item.id)
            if machines.count > 1 {
                multiMachineItems.append(item)
            } else {
                let key = machines.first ?? viewStore.roots[item.id]?.sourceWorkspace?.machine ?? Self.localKey
                itemsByMachine[key, default: []].append(item)
            }
        }

        var groups: [UnifiedSidebarMachineGroup] = []
        if !multiMachineItems.isEmpty {
            groups.append(UnifiedSidebarMachineGroup(
                key: "__multi_machine__",
                title: "Multi-Machine",
                status: (Theme.accent, "Views spanning multiple machines"),
                isLocal: false,
                isConnected: true,
                retryPaused: nil,
                isMultiMachineSection: true,
                items: multiMachineItems
            ))
        }

        var includedKeys = Set<MachineKey>()
        if let local = connections[Self.localKey] {
            includedKeys.insert(Self.localKey)
            groups.append(UnifiedSidebarMachineGroup(
                key: Self.localKey,
                title: local.title,
                status: connectionStatus(local.store.connection, isLocal: true),
                isLocal: true,
                isConnected: true,
                retryPaused: nil,
                isMultiMachineSection: false,
                items: itemsByMachine[Self.localKey] ?? []
            ))
        }

        for machine in remoteMachines {
            includedKeys.insert(machine.key)
            if let session = connections[machine.key] {
                let paused = session.store.retryPaused
                let status = paused ? Self.pausedStatus(machine.label) : connectionStatus(session.store.connection, isLocal: false)
                groups.append(UnifiedSidebarMachineGroup(
                    key: machine.key,
                    title: machine.label,
                    status: status,
                    isLocal: false,
                    isConnected: true,
                    retryPaused: paused ? Self.pausedReason(session.store.connection) : nil,
                    isMultiMachineSection: false,
                    items: itemsByMachine[machine.key] ?? []
                ))
            } else {
                let check = machine.id.flatMap { machineStatus[$0] } ?? .unknown
                let status: (NSColor?, String?)
                switch check {
                case .unreachable: status = (check.color, check.summary)
                case .reachable: status = (Theme.dimText, nil)
                case .unknown, .checking: status = (nil, nil)
                }
                groups.append(UnifiedSidebarMachineGroup(
                    key: machine.key,
                    title: machine.label,
                    status: status,
                    isLocal: false,
                    isConnected: false,
                    retryPaused: nil,
                    isMultiMachineSection: false,
                    items: itemsByMachine[machine.key] ?? []
                ))
            }
        }

        // Include any extra connected machine not in saved `remoteMachines` (e.g. test/ephemeral sessions).
        for (key, session) in connections where !includedKeys.contains(key) {
            groups.append(UnifiedSidebarMachineGroup(
                key: key,
                title: session.title,
                status: connectionStatus(session.store.connection, isLocal: false),
                isLocal: false,
                isConnected: true,
                retryPaused: nil,
                isMultiMachineSection: false,
                items: itemsByMachine[key] ?? []
            ))
        }

        return groups
    }

    func displayTitle(forRoot rootID: RootViewID) -> String {
        guard let root = viewStore.roots[rootID] else { return "View" }
        if let custom = root.customTitle, !custom.isEmpty { return custom }
        if let origin = root.sourceWorkspace,
           let wsName = connections[origin.machine]?.store.state.workspace(origin.workspace)?.name,
           !wsName.isEmpty {
            return wsName
        }
        if let active = viewStore.activeView(in: rootID) {
            return displayTitle(forView: active)
        }
        return "View"
    }

    private func displayTitle(forView view: ViewItem) -> String {
        if let custom = view.customTitle, !custom.isEmpty { return custom }
        switch view.content {
        case .terminal(let m, let paneID):
            let pane = connections[m]?.store.state.pane(paneID)
            if let t = pane?.title, !t.isEmpty { return t }
            if let cmd = pane?.command?.first, !cmd.isEmpty { return (cmd as NSString).lastPathComponent }
            if let cwd = pane?.cwd, !cwd.isEmpty { return (cwd as NSString).lastPathComponent }
            return "Terminal"
        case .filePreview(_, let path, _):
            return (path as NSString).lastPathComponent
        case .diff(_, let repoRoot, let path):
            let name = path.map { ($0 as NSString).lastPathComponent } ?? (repoRoot as NSString).lastPathComponent
            return "Diff · \(name)"
        }
    }

    func unifiedSidebarItems(selectedRootID: RootViewID?) -> [UnifiedSidebarViewItem] {
        let otherWindowRoots = Set(peerWindows.values.compactMap { viewStore.windows[$0.windowID]?.activeRoot })
        return viewStore.sidebarOrder.compactMap { rootID -> UnifiedSidebarViewItem? in
            guard let root = viewStore.roots[rootID] else { return nil }
            let machines = viewStore.machines(in: rootID)
            let symbol: String
            if machines.count > 1 {
                symbol = "square.stack.3d.up"
            } else if let only = machines.first, only != Self.localKey {
                symbol = "server.rack"
            } else {
                symbol = "laptopcomputer"
            }
            let machineTooltip = machineNamesSummary(for: rootID) ?? ComputerName.current
            let panes = viewStore.terminalPanes(in: rootID)
            let mark = aggregatedAgentMark(for: panes)
            let color = root.color ?? root.sourceWorkspace.flatMap { WorkspaceHighlights.get($0.machine, $0.workspace) }
            return UnifiedSidebarViewItem(
                id: rootID,
                title: displayTitle(forRoot: rootID),
                machineSymbol: symbol,
                machineTooltip: machineTooltip,
                viewCount: viewStore.viewCount(in: rootID),
                mark: mark,
                highlight: color,
                isSelected: rootID == selectedRootID,
                isPoppedOutElsewhere: otherWindowRoots.contains(rootID) && rootID != selectedRootID
            )
        }
    }

    func machinePickerChoices() -> [MachinePickerChoice] {
        var result: [MachinePickerChoice] = [
            MachinePickerChoice(key: Self.localKey, title: ComputerName.current, isLocal: true, isConnected: true)
        ]
        for machine in remoteMachines {
            result.append(MachinePickerChoice(
                key: machine.key,
                title: machine.label,
                isLocal: false,
                isConnected: connections[machine.key] != nil
            ))
        }
        return result
    }

    func machineNamesSummary(for rootID: RootViewID) -> String? {
        let machines = viewStore.machines(in: rootID)
        guard !machines.isEmpty else { return nil }
        let names = machines.map { key -> String in
            if key == Self.localKey { return ComputerName.current }
            return connections[key]?.title ?? remoteMachines.first(where: { $0.key == key })?.label ?? key
        }
        return names.joined(separator: " + ")
    }

    private func aggregatedAgentMark(for panes: [PaneKey]) -> AgentMarkCount? {
        var byMachine: [MachineKey: [PaneID]] = [:]
        for p in panes { byMachine[p.machine, default: []].append(p.pane) }
        func rank(_ mark: AgentMark) -> Int {
            AgentMark.allCases.firstIndex(of: mark) ?? 99
        }
        var best: AgentMarkCount?
        for (machine, ids) in byMachine {
            guard let m = agentMark(machine: machine, panes: ids) else { continue }
            if let cur = best {
                if rank(m.mark) < rank(cur.mark) {
                    best = m
                } else if m.mark == cur.mark {
                    best = AgentMarkCount(mark: cur.mark, count: cur.count + m.count)
                }
            } else {
                best = m
            }
        }
        return best
    }

    /// Renders a `RootView` into a `ViewCanvasView` (used identically by primary & peer windows).
    func renderRoot(_ rootID: RootViewID,
                    into canvas: ViewCanvasView,
                    groupViews: inout [ViewGroupID: ViewGroupView],
                    windowID: ClothoWindowID) {
        guard let root = viewStore.roots[rootID] else {
            canvas.show(layout: nil, groups: [:], maximized: nil)
            return
        }

        let groupIDs = root.layout.groups
        let isMultiMachineRoot = viewStore.machines(in: rootID).count > 1
        var activeMap: [ViewGroupID: ViewGroupView] = [:]

        for groupID in groupIDs {
            guard let group = viewStore.groups[groupID] else { continue }
            let gv = groupViews[groupID] ?? ViewGroupView(groupID: groupID)
            groupViews[groupID] = gv
            activeMap[groupID] = gv

            let descriptors: [ViewTabDescriptor] = group.views.compactMap { vid in
                guard let view = viewStore.views[vid] else { return nil }
                return makeTabDescriptor(for: view, isActive: vid == group.activeView, showLocalBadge: isMultiMachineRoot)
            }

            let isFocusedGroup = groupID == root.focusedGroup
            gv.onFocusGroup = { [weak self] in
                self?.viewStore.focusGroup(groupID)
            }
            gv.onSelectView = { [weak self] vid in
                self?.selectUnifiedView(vid, in: groupID, rootID: rootID, windowID: windowID)
            }
            gv.onCloseView = { [weak self] vid in
                self?.closeUnifiedView(vid, in: windowID)
            }
            gv.onAddView = { [weak self] in
                self?.createTerminalView(inGroup: groupID, splitDirection: nil, machine: nil)
            }
            gv.onSplitRight = { [weak self] in
                self?.createTerminalView(inGroup: groupID, splitDirection: .right, machine: nil)
            }
            gv.onPopOut = { [weak self] wholeGroup in
                guard let self else { return }
                if wholeGroup {
                    self.popOutGroupIntoPeerWindow(groupID, at: nil)
                } else if let activeVID = self.viewStore.groups[groupID]?.activeView {
                    self.popOutViewIntoPeerWindow(activeVID, at: nil)
                }
            }
            gv.onDropOnTabBar = { [weak self] payload, tabIndex in
                self?.handleCanvasDrop(payload, onto: groupID, zone: .center, tabIndex: tabIndex, windowID: windowID)
            }
            gv.onDropInZone = { [weak self] payload, zone in
                self?.handleCanvasDrop(payload, onto: groupID, zone: zone, tabIndex: nil, windowID: windowID)
            }
            gv.onViewMenu = { [weak self] vid in
                self?.viewTabContextMenu(vid, groupID: groupID, rootID: rootID, windowID: windowID)
            }

            let contentView: NSView?
            if let activeView = viewStore.views[group.activeView] {
                contentView = resolveContentView(for: activeView, isFocusedGroup: isFocusedGroup, showFocusRing: groupIDs.count > 1 && root.maximizedGroup == nil)
            } else {
                contentView = nil
            }
            gv.configure(tabs: descriptors, content: contentView, focused: isFocusedGroup)
        }

        // Remove stale group views no longer in this root.
        let activeSet = Set(groupIDs)
        for staleID in groupViews.keys where !activeSet.contains(staleID) {
            groupViews[staleID]?.configure(tabs: [], content: nil, focused: false)
            groupViews.removeValue(forKey: staleID)
        }

        canvas.show(layout: root.layout, groups: activeMap, maximized: root.maximizedGroup)
    }

    private func makeTabDescriptor(for view: ViewItem, isActive: Bool, showLocalBadge: Bool) -> ViewTabDescriptor {
        let machine = view.content.machine
        let badge: String?
        if machine == Self.localKey {
            badge = showLocalBadge ? ComputerName.current : nil
        } else {
            badge = connections[machine]?.title ?? remoteMachines.first(where: { $0.key == machine })?.label ?? machine
        }

        let title = displayTitle(forView: view)
        switch view.content {
        case .terminal(let m, let paneID):
            let pane = connections[m]?.store.state.pane(paneID)
            let mark = monitorsAgents(m) ? pane?.agent?.mark : nil
            return ViewTabDescriptor(id: view.id, title: title, iconSymbol: "terminal", machineBadge: badge, agentMark: mark, isActive: isActive)

        case .filePreview(_, let path, _):
            let ext = (path as NSString).pathExtension.lowercased()
            let symbol: String
            switch ext {
            case "html", "htm": symbol = "globe"
            case "md", "markdown": symbol = "doc.richtext"
            case "png", "jpg", "jpeg", "gif", "webp", "svg": symbol = "photo"
            case "pdf": symbol = "doc.viewfinder"
            default: symbol = "doc.text"
            }
            return ViewTabDescriptor(id: view.id, title: title, iconSymbol: symbol, machineBadge: badge, agentMark: nil, isActive: isActive)

        case .diff:
            return ViewTabDescriptor(id: view.id, title: title, iconSymbol: "arrow.left.arrow.right.square", machineBadge: badge, agentMark: nil, isActive: isActive)
        }
    }

    private func resolveContentView(for view: ViewItem, isFocusedGroup: Bool, showFocusRing: Bool) -> NSView? {
        switch view.content {
        case .terminal(let machine, let paneID):
            guard let session = connections[machine],
                  let pane = session.store.state.pane(paneID),
                  pane.exited == nil else {
                return placeholderView("Connecting…")
            }
            let key = PaneKey(machine: machine, pane: paneID)
            let host = paneHosts[key] ?? makeHostForUnifiedView(pane: pane, session: session)
            host.isFocusedPane = isFocusedGroup
            host.showsFocusRing = showFocusRing
            host.restored = pane.restored
            let paneGit = git(paneID, in: session.store)
            host.git = paneGit
            let chrome = PaneChrome(
                agent: monitorsAgents(machine) ? pane.agent : nil,
                command: pane.command,
                cwd: pane.cwd,
                home: session.store.hello?.machine?.home,
                canDecide: session.store.features.contains(.agentDecide),
                progress: showsProgress(session.store) ? pane.progress : nil,
                git: paneGit
            )
            host.chrome = withAnswer(chrome, machine: machine, pane: paneID)
            host.refreshElapsed()
            return host

        case .filePreview(let machine, let path, let line):
            if let existing = viewFilePreviews[view.id] {
                return existing
            }
            let preview = FilePreviewView()
            preview.onClose = { [weak self] in
                guard let self else { return }
                self.closeUnifiedView(view.id, in: self.activeClothoWindowID)
            }
            preview.onOpenWebURL = { url in
                guard let scheme = url.scheme?.lowercased(),
                      TerminalLinkDetector.allowedWebSchemes.contains(scheme) else { return }
                NSWorkspace.shared.open(url)
            }
            preview.onOpenExternal = { [weak self] key, filePath in
                guard let self, let m = self.connections[key]?.machine else { return NSSound.beep() }
                self.openFile(Location(machine: m, path: filePath), size: nil, revealIfItRuns: true)
            }
            preview.onNavigateRelativeFile = { [weak self, weak preview] key, relPath, targetLine in
                guard let self, let preview, let conn = self.connections[key],
                      let backend = try? self.fileBackend(for: conn.machine) else { return }
                let home = conn.store.hello?.machine?.home ?? (conn.machine.isLocal ? NSHomeDirectory() : nil)
                preview.load(machineKey: key, machineLabel: conn.machine.label, isLocal: conn.machine.isLocal,
                             path: relPath, line: targetLine, repoRoot: nil, backend: backend,
                             machineHome: home, recordHistory: true)
            }
            if let conn = connections[machine], let backend = try? fileBackend(for: conn.machine) {
                let home = conn.store.hello?.machine?.home ?? (conn.machine.isLocal ? NSHomeDirectory() : nil)
                preview.load(machineKey: machine, machineLabel: conn.machine.label, isLocal: conn.machine.isLocal,
                             path: path, line: line, repoRoot: nil, backend: backend,
                             machineHome: home, recordHistory: true)
            }
            viewFilePreviews[view.id] = preview
            return preview

        case .diff:
            if let existing = viewDiffViews[view.id] {
                return existing
            }
            let diff = ChangesDiffView(model: changesModel)
            diff.onClose = { [weak self] in
                guard let self else { return }
                self.closeUnifiedView(view.id, in: self.activeClothoWindowID)
            }
            diff.update()
            viewDiffViews[view.id] = diff
            return diff
        }
    }

    private func makeHostForUnifiedView(pane: Pane, session: MachineConnection) -> PaneHostView {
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
            let agent = session?.store.state.pane(key.pane)?.agent
            let canReply = session?.store.hello?.features.contains(.paneKeys) == true && agent?.state == .waiting
                && agent?.needsAttention == true && agent?.acceptsReplies == true
            return agentMenu(machine: key.machine, pane: key.pane, canReply: canReply)
        }
        host.onClose = { [weak self] in
            guard let self, let loc = self.viewStore.view(forTerminal: key) else { return }
            self.closeUnifiedView(loc.view, in: self.activeClothoWindowID)
        }
        host.onShowChanges = { [weak self] in self?.showInspector(.changes, takeKeyboard: true) }
        host.header.onSplitRight = { [weak self] in
            guard let self, let loc = self.viewStore.view(forTerminal: key) else { return }
            self.createTerminalView(inGroup: loc.group, splitDirection: .right, machine: key.machine)
        }
        host.header.onToggleMaximize = { [weak self] in
            guard let self, let loc = self.viewStore.view(forTerminal: key) else { return }
            self.viewStore.toggleMaximize(group: loc.group, in: loc.root)
            self.syncUnifiedViewsOnly()
        }
        host.header.onResolve = { [weak self] in
            self?.resolveAgent(machine: key.machine, pane: key.pane)
        }
        paneHosts[key] = host
        return host
    }

    private func placeholderView(_ message: String) -> NSView {
        let v = NSView()
        let label = NSTextField(labelWithString: message)
        label.textColor = Theme.dimText
        label.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    // MARK: Actions (Select, Create, Split, File Preview Beside, Close, Drag, Pop Out)

    func selectRootView(_ rootID: RootViewID, in windowID: ClothoWindowID) {
        guard viewStore.roots[rootID] != nil else { return }
        if viewStore.windows[windowID] != nil {
            viewStore.updateWindow(windowID, activeRoot: rootID)
        } else {
            viewStore.registerWindow(id: windowID, activeRoot: rootID, sidebarVisible: windowID == primaryWindowID ? !isSidebarHidden : false)
        }
        syncDaemonFocusForRoot(rootID)
        syncUnifiedViewsOnly()
        focusActiveView(in: windowID)
    }

    func selectUnifiedView(_ viewID: ViewID, in groupID: ViewGroupID, rootID: RootViewID, windowID: ClothoWindowID) {
        viewStore.selectView(viewID)
        viewStore.updateWindow(windowID, activeRoot: rootID)
        if let view = viewStore.views[viewID], case .terminal(let m, let paneID) = view.content {
            focusNow(.pane(paneID), on: m, trace: "view tab \(paneID)")
        }
        syncUnifiedViewsOnly()
        focusActiveView(in: windowID)
    }

    private func syncDaemonFocusForRoot(_ rootID: RootViewID) {
        guard let active = viewStore.activeView(in: rootID),
              case .terminal(let m, let paneID) = active.content else { return }
        focusNow(.pane(paneID), on: m, trace: "root view \(displayTitle(forRoot: rootID))")
    }

    func focusActiveView(in windowID: ClothoWindowID) {
        let targetNSWindow: NSWindow? = (windowID == primaryWindowID) ? window : peerWindows[windowID]?.window
        guard let targetNSWindow,
              let rootID = viewStore.windows[windowID]?.activeRoot,
              let view = viewStore.activeView(in: rootID) else { return }
        switch view.content {
        case .terminal(let m, let paneID):
            if let host = paneHosts[PaneKey(machine: m, pane: paneID)] {
                targetNSWindow.makeFirstResponder(host.terminal)
            }
        case .filePreview:
            if let preview = viewFilePreviews[view.id] {
                targetNSWindow.makeFirstResponder(preview)
            }
        case .diff:
            if let diff = viewDiffViews[view.id] {
                targetNSWindow.makeFirstResponder(diff)
            }
        }
    }

    /// Creates a brand-new top-level Sidebar View backed by a fresh terminal on `machine` (default: focused machine).
    func createUnifiedRootView(on machine: MachineKey?, inWindow windowID: ClothoWindowID) {
        let targetMachine = machine ?? focusedMachine
        guard let session = connections[targetMachine] else { return }
        let name = "View \(viewStore.sidebarOrder.count + 1)"
        let options = spawnOptions()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let created = try await session.store.backend.createWorkspace(name: name, spawn: options)
                let rootID: RootViewID
                if let existing = self.viewStore.view(forTerminal: PaneKey(machine: targetMachine, pane: created.pane))?.root {
                    rootID = existing
                } else {
                    let res = self.viewStore.createRootView(
                        with: .terminal(machine: targetMachine, pane: created.pane),
                        title: name,
                        pinToSidebar: true,
                        sourceWorkspace: DaemonWorkspaceOrigin(machine: targetMachine, workspace: created.workspace)
                    )
                    rootID = res.root
                }
                self.selectRootView(rootID, in: windowID)
                let targetSidebar = (windowID == self.primaryWindowID) ? self.sidebar : self.peerWindows[windowID]?.sidebar
                DispatchQueue.main.async {
                    targetSidebar?.beginRenameRootView(rootID)
                }
            } catch {
                log("createUnifiedRootView failed: \(error)")
            }
        }
    }

    /// Creates a new terminal View either as a tab in `groupID` or split beside `groupID`.
    func createTerminalView(inGroup groupID: ViewGroupID, splitDirection: Direction?, machine explicitMachine: MachineKey?) {
        guard let group = viewStore.groups[groupID],
              let rootID = viewStore.rootContaining(group: groupID),
              let root = viewStore.roots[rootID] else { return }

        let activeView = viewStore.views[group.activeView]
        let targetMachine = explicitMachine ?? activeView?.content.machine ?? focusedMachine
        guard let session = connections[targetMachine] else { return }

        let activePaneCwd: String?
        if case .terminal(let m, let p) = activeView?.content, m == targetMachine {
            activePaneCwd = session.store.state.pane(p)?.cwd
        } else {
            activePaneCwd = session.store.focusedPane?.cwd
        }

        let targetWorkspaceID: WorkspaceID?
        if let origin = root.sourceWorkspace, origin.machine == targetMachine,
           session.store.state.workspace(origin.workspace) != nil {
            targetWorkspaceID = origin.workspace
        } else {
            targetWorkspaceID = session.store.focusedWorkspace?.id ?? session.store.state.workspaces.first?.id
        }

        let options = spawnOptions(cwd: activePaneCwd)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let paneID: PaneID
                if let wsID = targetWorkspaceID {
                    let created = try await session.store.backend.createTab(in: wsID, spawn: options)
                    paneID = created.pane
                } else {
                    let created = try await session.store.backend.createWorkspace(name: self.displayTitle(forRoot: rootID), spawn: options)
                    paneID = created.pane
                }
                let content = ViewContent.terminal(machine: targetMachine, pane: paneID)
                if let dir = splitDirection {
                    if let newViewID = self.viewStore.addView(content, into: groupID, activate: true) {
                        self.viewStore.splitWithView(newViewID, targetGroup: groupID, direction: dir)
                    }
                } else {
                    _ = self.viewStore.addView(content, into: groupID, activate: true)
                }
                self.syncUnifiedViewsOnly()
                self.focusActiveView(in: self.activeClothoWindowID)
            } catch {
                log("createTerminalView failed: \(error)")
            }
        }
    }

    /// Opens a file preview as a first-class View split right beside the clicked terminal pane
    /// (reusing an existing companion preview group as a tab if one is already open).
    func openFileAsUnifiedView(machineKey: MachineKey, path: String, line: Int?, besidePane key: PaneKey) {
        let content = ViewContent.filePreview(machine: machineKey, path: path, line: line)
        let sourceGroup: ViewGroupID? = viewStore.view(forTerminal: key)?.group
            ?? viewStore.windows[activeClothoWindowID].flatMap { viewStore.roots[$0.activeRoot]?.focusedGroup }
        guard let sourceGroup else { return }

        if let opened = viewStore.openBeside(content, from: sourceGroup, direction: .right) {
            // If an existing preview View was reused, update its line if requested.
            if let existingPreview = viewFilePreviews[opened.view], let line,
               let conn = connections[machineKey], let backend = try? fileBackend(for: conn.machine) {
                let home = conn.store.hello?.machine?.home ?? (conn.machine.isLocal ? NSHomeDirectory() : nil)
                existingPreview.load(machineKey: machineKey, machineLabel: conn.machine.label,
                                     isLocal: conn.machine.isLocal, path: path, line: line,
                                     repoRoot: nil, backend: backend, machineHome: home, recordHistory: false)
            }
            syncUnifiedViewsOnly()
            focusActiveView(in: activeClothoWindowID)
        }
    }

    func renameUnifiedRoot(_ rootID: RootViewID, to title: String) {
        viewStore.renameRoot(rootID, title: title)
        if let origin = viewStore.roots[rootID]?.sourceWorkspace, let store = connections[origin.machine]?.store {
            Task { try? await store.backend.renameWorkspace(origin.workspace, name: title) }
        }
        syncUnifiedViewsOnly()
    }

    func closeUnifiedView(_ viewID: ViewID, in windowID: ClothoWindowID) {
        guard let content = viewStore.closeView(viewID) else { return }
        if case .terminal(let machine, let paneID) = content, let store = connections[machine]?.store {
            Task { try? await store.backend.closePane(paneID) }
        }
        closeEmptyPeerWindowIfNeeded(windowID)
        syncUnifiedViewsOnly()
    }

    func closeUnifiedRoot(_ rootID: RootViewID) {
        let panes = viewStore.terminalPanes(in: rootID)
        let action = { [weak self] in
            guard let self else { return }
            let closed = self.viewStore.closeRoot(rootID)
            for content in closed {
                if case .terminal(let machine, let paneID) = content,
                   let store = self.connections[machine]?.store {
                    Task { try? await store.backend.closePane(paneID) }
                }
            }
            self.pruneEmptyPeerWindows()
            self.syncUnifiedViewsOnly()
        }
        if panes.isEmpty {
            action()
        } else {
            confirmClose("View", info: "This closes all \(panes.count) terminal\(panes.count == 1 ? "" : "s") inside this View.", allowSkipping: false, then: action)
        }
    }

    // MARK: Drag & Drop + Desktop Pop-Out

    func handleCanvasDrop(_ payload: ViewDragPayload, onto targetGroupID: ViewGroupID, zone: ViewDropZone, tabIndex: Int?, windowID: ClothoWindowID) {
        switch payload {
        case .view(let viewID):
            if zone == .center {
                viewStore.moveView(viewID, toGroup: targetGroupID, at: tabIndex)
            } else if let dir = zone.splitDirection {
                viewStore.splitWithView(viewID, targetGroup: targetGroupID, direction: dir)
            }
        case .group(let sourceGroupID):
            guard sourceGroupID != targetGroupID else { return }
            if zone == .center {
                viewStore.moveGroup(sourceGroupID, intoGroup: targetGroupID)
            } else if let dir = zone.splitDirection {
                viewStore.splitWithGroup(sourceGroupID, targetGroup: targetGroupID, direction: dir)
            }
        case .root(let sourceRootID):
            guard let targetRootID = viewStore.rootContaining(group: targetGroupID),
                  targetRootID != sourceRootID else { return }
            if zone == .center {
                viewStore.mergeRoot(sourceRootID, into: targetRootID)
            } else if let dir = zone.splitDirection,
                      let firstGroup = viewStore.roots[sourceRootID]?.layout.groups.first {
                viewStore.splitWithGroup(firstGroup, targetGroup: targetGroupID, direction: dir)
            }
        }
        pruneEmptyPeerWindows()
        syncUnifiedViewsOnly()
        focusActiveView(in: windowID)
    }

    func handleSidebarPromoteOrReorder(_ payload: ViewDragPayload, index: Int, windowID: ClothoWindowID) {
        switch payload {
        case .view(let viewID):
            if let rootID = viewStore.promoteViewToSidebar(viewID, at: index) {
                selectRootView(rootID, in: windowID)
            }
        case .group(let groupID):
            if let rootID = viewStore.promoteGroupToSidebar(groupID, at: index) {
                selectRootView(rootID, in: windowID)
            }
        case .root(let rootID):
            viewStore.moveSidebarRoot(rootID, to: index)
        }
        pruneEmptyPeerWindows()
        syncUnifiedViewsOnly()
    }

    func handleSidebarMerge(_ payload: ViewDragPayload, into targetRootID: RootViewID, windowID: ClothoWindowID) {
        guard let targetGroupID = viewStore.roots[targetRootID]?.focusedGroup else { return }
        switch payload {
        case .view(let viewID):
            viewStore.moveView(viewID, toGroup: targetGroupID)
        case .group(let groupID):
            viewStore.moveGroup(groupID, intoGroup: targetGroupID)
        case .root(let sourceRootID):
            viewStore.mergeRoot(sourceRootID, into: targetRootID)
        }
        pruneEmptyPeerWindows()
        syncUnifiedViewsOnly()
    }

    func handlePopOutDrag(_ payload: ViewDragPayload, at screenPoint: NSPoint) {
        let size = NSSize(width: 960, height: 660)
        let origin = NSPoint(x: screenPoint.x - size.width / 2, y: screenPoint.y - size.height + 40)
        let frame = NSRect(origin: origin, size: size)
        switch payload {
        case .view(let viewID):
            popOutViewIntoPeerWindow(viewID, at: frame)
        case .group(let groupID):
            popOutGroupIntoPeerWindow(groupID, at: frame)
        case .root(let rootID):
            popOutRootIntoPeerWindow(rootID, at: frame)
        }
    }

    @discardableResult
    func popOutViewIntoPeerWindow(_ viewID: ViewID, at frame: NSRect?) -> ClothoWindowController? {
        let rect = frame ?? NSRect(x: 180, y: 140, width: 960, height: 660)
        guard let popped = viewStore.popOutView(viewID, frame: rect) else { return nil }
        return presentPeerWindow(windowID: popped.window, initialFrame: rect, showSidebar: false)
    }

    @discardableResult
    func popOutGroupIntoPeerWindow(_ groupID: ViewGroupID, at frame: NSRect?) -> ClothoWindowController? {
        let rect = frame ?? NSRect(x: 180, y: 140, width: 980, height: 680)
        guard let popped = viewStore.popOutGroup(groupID, frame: rect) else { return nil }
        return presentPeerWindow(windowID: popped.window, initialFrame: rect, showSidebar: false)
    }

    @discardableResult
    func popOutRootIntoPeerWindow(_ rootID: RootViewID, at frame: NSRect?) -> ClothoWindowController? {
        let rect = frame ?? NSRect(x: 180, y: 140, width: 1020, height: 700)
        guard let winID = viewStore.popOutRoot(rootID, sidebarVisible: false, frame: rect) else { return nil }
        return presentPeerWindow(windowID: winID, initialFrame: rect, showSidebar: false)
    }

    /// Opens a full peer Clotho window (with sidebar visible) showing the active or first RootView.
    @discardableResult
    func openNewPeerWindow() -> ClothoWindowController? {
        guard let rootID = viewStore.windows[activeClothoWindowID]?.activeRoot ?? viewStore.sidebarOrder.first else {
            return nil
        }
        let frame = (window?.frame ?? NSRect(x: 120, y: 120, width: 1120, height: 740)).offsetBy(dx: 40, dy: -30)
        let winID = viewStore.registerWindow(activeRoot: rootID, sidebarVisible: true, frame: frame)
        return presentPeerWindow(windowID: winID, initialFrame: frame, showSidebar: true)
    }

    private func presentPeerWindow(windowID: ClothoWindowID, initialFrame: NSRect, showSidebar: Bool) -> ClothoWindowController {
        let controller = ClothoWindowController(app: self, windowID: windowID, initialFrame: initialFrame, showSidebar: showSidebar)
        peerWindows[windowID] = controller
        pruneEmptyPeerWindows()
        syncUnifiedViewsOnly()
        if !UserDefaults.standard.bool(forKey: "LaunchInBackground") {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        } else {
            controller.window?.orderBack(nil)
        }
        focusActiveView(in: windowID)
        return controller
    }

    func dockPeerWindowToSidebar(_ windowID: ClothoWindowID) {
        guard let dockedRootID = viewStore.windows[windowID]?.activeRoot else { return }
        viewStore.dockWindowToSidebar(windowID)
        if let peer = peerWindows[windowID] {
            peer.closeThisWindow()
        }
        selectRootView(dockedRootID, in: primaryWindowID)
        window?.makeKeyAndOrderFront(nil)
        syncUnifiedViewsOnly()
    }

    func peerWindowDidClose(_ windowID: ClothoWindowID) {
        peerWindows.removeValue(forKey: windowID)
        viewStore.removeWindow(windowID)
        syncUnifiedViewsOnly()
    }

    private func closeEmptyPeerWindowIfNeeded(_ windowID: ClothoWindowID) {
        guard windowID != primaryWindowID, let peer = peerWindows[windowID] else { return }
        if viewStore.windows[windowID] == nil {
            peer.closeThisWindow()
        }
    }

    private func pruneEmptyPeerWindows() {
        for (winID, peer) in Array(peerWindows) where viewStore.windows[winID] == nil {
            peer.closeThisWindow()
        }
    }

    // MARK: Context Menus & Shortcuts

    func viewTabContextMenu(_ viewID: ViewID, groupID: ViewGroupID, rootID: RootViewID, windowID: ClothoWindowID) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "Split Right") { [weak self] in
            self?.createTerminalView(inGroup: groupID, splitDirection: .right, machine: nil)
        })
        menu.addItem(ClosureMenuItem(title: "Split Down") { [weak self] in
            self?.createTerminalView(inGroup: groupID, splitDirection: .down, machine: nil)
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Move to Sidebar as New View") { [weak self] in
            if let newRootID = self?.viewStore.promoteViewToSidebar(viewID) {
                self?.selectRootView(newRootID, in: windowID)
            }
        })
        menu.addItem(ClosureMenuItem(title: "Pop Out View into New Window") { [weak self] in
            self?.popOutViewIntoPeerWindow(viewID, at: nil)
        })
        if (viewStore.groups[groupID]?.views.count ?? 0) > 1 {
            menu.addItem(ClosureMenuItem(title: "Pop Out Group into New Window") { [weak self] in
                self?.popOutGroupIntoPeerWindow(groupID, at: nil)
            })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Close View") { [weak self] in
            self?.closeUnifiedView(viewID, in: windowID)
        })
        return menu
    }

    func rootViewContextMenu(_ rootID: RootViewID, windowID: ClothoWindowID) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "New View Tab") { [weak self] in
            if let gid = self?.viewStore.roots[rootID]?.focusedGroup {
                self?.createTerminalView(inGroup: gid, splitDirection: nil, machine: nil)
            }
        })
        menu.addItem(ClosureMenuItem(title: "Rename View") { [weak self] in
            let targetSidebar = (windowID == self?.primaryWindowID) ? self?.sidebar : self?.peerWindows[windowID]?.sidebar
            targetSidebar?.beginRenameRootView(rootID)
        })
        menu.addItem(ClosureMenuItem(title: "Open in New Window") { [weak self] in
            self?.popOutRootIntoPeerWindow(rootID, at: nil)
        })

        let colorMenu = NSMenu(title: "Highlight")
        let currentColor = viewStore.roots[rootID]?.color
        let noneItem = ClosureMenuItem(title: "None") { [weak self] in
            self?.viewStore.setRootColor(rootID, color: nil)
            self?.syncUnifiedViewsOnly()
        }
        noneItem.state = currentColor == nil ? .on : .off
        colorMenu.addItem(noneItem)
        for color in WorkspaceHighlight.allCases {
            let item = ClosureMenuItem(title: color.title) { [weak self] in
                self?.viewStore.setRootColor(rootID, color: color)
                self?.syncUnifiedViewsOnly()
            }
            item.state = currentColor == color ? .on : .off
            colorMenu.addItem(item)
        }
        let colorParent = NSMenuItem(title: "Highlight", action: nil, keyEquivalent: "")
        colorParent.submenu = colorMenu
        menu.addItem(colorParent)

        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Close View") { [weak self] in
            self?.closeUnifiedRoot(rootID)
        })
        return menu
    }

    /// `⌥⇧⌘P`: Pops out the active View in whichever Clotho window is currently key.
    @objc func popOutActiveView(_ sender: Any?) {
        uncoverWindow()
        let winID = activeClothoWindowID
        guard let rootID = viewStore.windows[winID]?.activeRoot,
              let groupID = viewStore.roots[rootID]?.focusedGroup,
              let viewID = viewStore.groups[groupID]?.activeView else { return }
        popOutViewIntoPeerWindow(viewID, at: nil)
    }

    /// `⌃⇧⌘P`: Pops out the entire focused ViewGroup (all its tabs) into a new peer window.
    @objc func popOutActiveGroup(_ sender: Any?) {
        uncoverWindow()
        let winID = activeClothoWindowID
        guard let rootID = viewStore.windows[winID]?.activeRoot,
              let groupID = viewStore.roots[rootID]?.focusedGroup else { return }
        popOutGroupIntoPeerWindow(groupID, at: nil)
    }

    /// Focuses `(machine, pane)` inside whichever Clotho window (primary or peer) currently owns it.
    func focusUnifiedPane(machine: MachineKey, pane: PaneID) -> Bool {
        guard useUnifiedViews, let loc = viewStore.view(forTerminal: PaneKey(machine: machine, pane: pane)) else { return false }
        viewStore.selectView(loc.view)
        if let peer = peerWindows.values.first(where: { viewStore.windows[$0.windowID]?.activeRoot == loc.root }) {
            peer.window?.makeKeyAndOrderFront(nil)
            syncUnifiedViewsOnly()
            focusActiveView(in: peer.windowID)
            return true
        }
        selectRootView(loc.root, in: primaryWindowID)
        window?.makeKeyAndOrderFront(nil)
        return true
    }
}
