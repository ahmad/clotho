import ClothoKit
import CoreGraphics
import Foundation

/// Single source of truth for Clotho's unified View system across all machines and peer windows.
///
/// Invariants maintained after every mutation:
/// - Every `ViewGroup` in `groups` has at least 1 valid `ViewID` in `views`, and `activeView` is in `views`.
/// - Every `RootView` in `roots` references only existing `ViewGroupID`s, and `focusedGroup` is in `layout.groups`.
/// - `sidebarOrder` contains each `pinnedToSidebar` `RootViewID` at most once (and no non-existent IDs).
/// - Every `ClothoWindowState` points to a live `RootViewID` (or is removed when its detached root closes).
@MainActor
final class ViewStore {
    private(set) var views: [ViewID: ViewItem] = [:]
    private(set) var groups: [ViewGroupID: ViewGroup] = [:]
    private(set) var roots: [RootViewID: RootView] = [:]
    private(set) var sidebarOrder: [RootViewID] = []
    private(set) var windows: [ClothoWindowID: ClothoWindowState] = [:]

    /// Called whenever the View tree changes so windows and sidebars re-render.
    var onChange: (() -> Void)?

    /// Optional persistence file path (`nil` in tests unless explicitly provided).
    let storageURL: URL?
    private var saveWorkItem: DispatchWorkItem?
    private var suppressNotifications = false
    /// Tracks each machine's last reconciled daemon-focused pane so daemon-side focus changes
    /// stay reflected in `ViewStore` without overriding user-selected non-terminal Views.
    private var lastDaemonFocus: [MachineKey: PaneID] = [:]

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        if let storageURL {
            load(from: storageURL)
        }
    }

    // MARK: Persistence

    func snapshot() -> ViewStoreSnapshot {
        ViewStoreSnapshot(
            views: views.values.sorted { $0.id.uuidString < $1.id.uuidString },
            groups: groups.values.sorted { $0.id.uuidString < $1.id.uuidString },
            roots: roots.values.sorted { $0.id.uuidString < $1.id.uuidString },
            sidebarOrder: sidebarOrder,
            windows: windows.values.sorted { $0.id.uuidString < $1.id.uuidString }
        )
    }

    func restore(_ snap: ViewStoreSnapshot) {
        views = Dictionary(uniqueKeysWithValues: snap.views.map { ($0.id, $0) })
        groups = Dictionary(uniqueKeysWithValues: snap.groups.map { ($0.id, $0) })
        roots = Dictionary(uniqueKeysWithValues: snap.roots.map { ($0.id, $0) })
        sidebarOrder = snap.sidebarOrder
        windows = Dictionary(uniqueKeysWithValues: snap.windows.map { ($0.id, $0) })
        pruneInvalidState()
    }

    func saveNow() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard let url = storageURL else { return }
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot())
            try data.write(to: url, options: [.atomic])
        } catch {
            // Persistence errors are non-fatal; live daemon panes always re-hydrate cleanly.
        }
    }

    private func load(from url: URL) {
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(ViewStoreSnapshot.self, from: data),
              snap.version == ViewStoreSnapshot.currentVersion else { return }
        restore(snap)
    }

    private func scheduleSave() {
        guard storageURL != nil else { return }
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in self?.saveNow() }
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    private func notify() {
        pruneInvalidState()
        scheduleSave()
        if !suppressNotifications {
            onChange?()
        }
    }

    // MARK: Daemon Reconciliation (zero breaking changes to clothod / iOS)

    /// Reconciles live `clothod` state for `machine` into the View tree:
    /// - Existing terminal Views keep their exact user-chosen group, split, cross-machine neighbors, and window.
    /// - Panes that disappeared from a connected machine's state are removed cleanly (pruning empty groups/roots).
    /// - Newly discovered daemon workspaces/tabs/panes are hydrated faithfully into Views.
    func reconcile(machine: MachineKey, state: ModelState) {
        let livePanes = Set(state.panes.map(\.id))
        var changed = false

        // 1. Remove terminal Views whose daemon pane is gone.
        let departed = views.values.compactMap { item -> ViewID? in
            guard case let .terminal(m, pane) = item.content, m == machine, !livePanes.contains(pane) else { return nil }
            return item.id
        }
        if !departed.isEmpty {
            suppressNotifications = true
            for vid in departed {
                _ = removeViewInternal(vid)
            }
            suppressNotifications = false
            changed = true
        }

        // 2. Index already-tracked terminal panes for this machine.
        var trackedPanes = Set<PaneID>()
        for item in views.values {
            if case let .terminal(m, pane) = item.content, m == machine {
                trackedPanes.insert(pane)
            }
        }

        // 3. Hydrate any untracked daemon workspaces / tabs / panes.
        for ws in state.workspaces {
            let origin = DaemonWorkspaceOrigin(machine: machine, workspace: ws.id)
            let existingRootID = roots.values.first { $0.sourceWorkspace == origin }?.id

            var untrackedTabs: [Tab] = []
            for tab in ws.tabs {
                let panes = tab.layout.panes.filter { livePanes.contains($0) && !trackedPanes.contains($0) }
                if !panes.isEmpty {
                    untrackedTabs.append(tab)
                }
            }
            guard !untrackedTabs.isEmpty else { continue }
            changed = true

            if let rootID = existingRootID, var root = roots[rootID] {
                // Append newly arrived tabs/panes into the workspace's existing RootView:
                // - If an untracked pane belongs to a daemon tab that ALREADY has a tracked pane (a daemon
                //   split, e.g. from CLI, another device, or split RPC), split right beside that sibling group!
                // - Otherwise it's a brand-new tab: append into `root.focusedGroup`.
                for tab in untrackedTabs {
                    let allTabPanes = tab.layout.panes
                    let siblingGroupID = allTabPanes
                        .filter { trackedPanes.contains($0) }
                        .compactMap { view(forTerminal: PaneKey(machine: machine, pane: $0))?.group }
                        .first
                    let panes = allTabPanes.filter { livePanes.contains($0) && !trackedPanes.contains($0) }
                    for pane in panes {
                        let vid = ViewID()
                        views[vid] = ViewItem(id: vid, customTitle: tab.title, content: .terminal(machine: machine, pane: pane))
                        trackedPanes.insert(pane)
                        if let siblingGroupID, root.layout.contains(siblingGroupID) {
                            let newGID = ViewGroupID()
                            groups[newGID] = ViewGroup(id: newGID, views: [vid], activeView: vid)
                            let dir: Direction = tab.layout.nearestSplit(of: pane, axis: .vertical) != nil ? .down : .right
                            root.layout = root.layout.splitting(siblingGroupID, with: newGID, direction: dir)
                            root.focusedGroup = newGID
                            roots[rootID] = root
                        } else if var grp = groups[root.focusedGroup] {
                            grp.views.append(vid)
                            grp.activeView = vid
                            groups[root.focusedGroup] = grp
                        }
                    }
                }
                continue
            }

            // Build a fresh RootView mirroring the daemon workspace:
            // - If a single tab has splits, mirror its exact split layout tree!
            // - If multiple tabs exist, put each tab's primary pane into one tabbed ViewGroup (and any extra
            //   split panes into adjacent splits on the active tab).
            if untrackedTabs.count == 1, let onlyTab = untrackedTabs.first {
                let (layout, firstGroup) = hydrateSplitLayout(onlyTab.layout, machine: machine, tabTitle: onlyTab.title,
                                                              livePanes: livePanes, tracked: &trackedPanes)
                if let layout, let firstGroup {
                    let rootID = RootViewID()
                    roots[rootID] = RootView(
                        id: rootID, customTitle: ws.name, layout: layout,
                        focusedGroup: firstGroup, pinnedToSidebar: true, sourceWorkspace: origin
                    )
                    sidebarOrder.append(rootID)
                }
            } else {
                var groupViews: [ViewID] = []
                var activeViewID: ViewID?
                for tab in untrackedTabs {
                    let tabPanes = tab.layout.panes.filter { livePanes.contains($0) && !trackedPanes.contains($0) }
                    for pane in tabPanes {
                        let vid = ViewID()
                        views[vid] = ViewItem(id: vid, customTitle: tab.title, content: .terminal(machine: machine, pane: pane))
                        trackedPanes.insert(pane)
                        groupViews.append(vid)
                        if tab.id == state.focus.tab && pane == state.focus.pane {
                            activeViewID = vid
                        }
                    }
                }
                if !groupViews.isEmpty {
                    let gid = ViewGroupID()
                    groups[gid] = ViewGroup(id: gid, views: groupViews, activeView: activeViewID ?? groupViews[0])
                    let rootID = RootViewID()
                    roots[rootID] = RootView(
                        id: rootID, customTitle: ws.name, layout: .group(gid),
                        focusedGroup: gid, pinnedToSidebar: true, sourceWorkspace: origin
                    )
                    sidebarOrder.append(rootID)
                }
            }
        }

        // 4. Mirror daemon-side focus changes (only when `state.focus.pane` actually changed on this machine).
        if let daemonPane = state.focus.pane, livePanes.contains(daemonPane), lastDaemonFocus[machine] != daemonPane {
            lastDaemonFocus[machine] = daemonPane
            if let loc = view(forTerminal: PaneKey(machine: machine, pane: daemonPane)),
               var grp = groups[loc.group],
               var root = roots[loc.root] {
                if grp.activeView != loc.view || root.focusedGroup != loc.group {
                    grp.activeView = loc.view
                    groups[loc.group] = grp
                    root.focusedGroup = loc.group
                    roots[loc.root] = root
                    changed = true
                }
            }
        }

        if changed {
            notify()
        }
    }

    private func hydrateSplitLayout(_ layout: Layout, machine: MachineKey, tabTitle: String?,
                                    livePanes: Set<PaneID>, tracked: inout Set<PaneID>) -> (ViewLayout?, ViewGroupID?) {
        switch layout {
        case .pane(let pane):
            guard livePanes.contains(pane), !tracked.contains(pane) else { return (nil, nil) }
            let vid = ViewID()
            views[vid] = ViewItem(id: vid, customTitle: tabTitle, content: .terminal(machine: machine, pane: pane))
            tracked.insert(pane)
            let gid = ViewGroupID()
            groups[gid] = ViewGroup(id: gid, views: [vid], activeView: vid)
            return (.group(gid), gid)
        case .split(_, let axis, let ratio, let a, let b):
            let (la, ga) = hydrateSplitLayout(a, machine: machine, tabTitle: tabTitle, livePanes: livePanes, tracked: &tracked)
            let (lb, gb) = hydrateSplitLayout(b, machine: machine, tabTitle: tabTitle, livePanes: livePanes, tracked: &tracked)
            switch (la, lb) {
            case (nil, nil): return (nil, nil)
            case (let only?, nil): return (only, ga)
            case (nil, let only?): return (only, gb)
            case (let sa?, let sb?):
                return (.split(id: ViewSplitID(), axis: axis, ratio: ratio, a: sa, b: sb), ga ?? gb)
            }
        }
    }

    // MARK: Queries

    func groupContaining(_ viewID: ViewID) -> ViewGroupID? {
        groups.values.first { $0.views.contains(viewID) }?.id
    }

    func rootContaining(group groupID: ViewGroupID) -> RootViewID? {
        roots.values.first { $0.layout.contains(groupID) }?.id
    }

    func rootContaining(view viewID: ViewID) -> RootViewID? {
        groupContaining(viewID).flatMap { rootContaining(group: $0) }
    }

    func view(forTerminal key: PaneKey) -> (view: ViewID, group: ViewGroupID, root: RootViewID)? {
        for item in views.values where item.content.terminalKey == key {
            if let gid = groupContaining(item.id), let rid = rootContaining(group: gid) {
                return (item.id, gid, rid)
            }
        }
        return nil
    }

    func views(in rootID: RootViewID) -> [ViewItem] {
        guard let root = roots[rootID] else { return [] }
        return root.layout.groups.flatMap { gid in
            (groups[gid]?.views ?? []).compactMap { views[$0] }
        }
    }

    func viewCount(in rootID: RootViewID) -> Int {
        guard let root = roots[rootID] else { return 0 }
        return root.layout.groups.reduce(0) { $0 + (groups[$1]?.views.count ?? 0) }
    }

    /// Distinct machines represented across all Views inside `rootID`, in reading order.
    func machines(in rootID: RootViewID) -> [MachineKey] {
        var seen = Set<MachineKey>()
        var out: [MachineKey] = []
        for item in views(in: rootID) {
            let m = item.content.machine
            if seen.insert(m).inserted { out.append(m) }
        }
        return out
    }

    func terminalPanes(in rootID: RootViewID) -> [PaneKey] {
        views(in: rootID).compactMap(\.content.terminalKey)
    }

    func activeView(in rootID: RootViewID) -> ViewItem? {
        guard let root = roots[rootID], let grp = groups[root.focusedGroup] else { return nil }
        return views[grp.activeView]
    }

    // MARK: Creation & Opening

    @discardableResult
    func createRootView(with content: ViewContent, title: String? = nil, pinToSidebar: Bool = true,
                        at index: Int? = nil, sourceWorkspace: DaemonWorkspaceOrigin? = nil) -> (root: RootViewID, group: ViewGroupID, view: ViewID) {
        let vid = ViewID()
        let gid = ViewGroupID()
        let rid = RootViewID()
        views[vid] = ViewItem(id: vid, customTitle: title, content: content)
        groups[gid] = ViewGroup(id: gid, views: [vid], activeView: vid)
        roots[rid] = RootView(id: rid, customTitle: title, layout: .group(gid), focusedGroup: gid,
                              pinnedToSidebar: pinToSidebar, sourceWorkspace: sourceWorkspace)
        if pinToSidebar {
            let clamped = index.map { min(max(0, $0), sidebarOrder.count) } ?? sidebarOrder.count
            sidebarOrder.insert(rid, at: clamped)
        }
        notify()
        return (rid, gid, vid)
    }

    @discardableResult
    func addView(_ content: ViewContent, title: String? = nil, into groupID: ViewGroupID,
                 at index: Int? = nil, activate: Bool = true) -> ViewID? {
        guard var grp = groups[groupID] else { return nil }
        let vid = ViewID()
        views[vid] = ViewItem(id: vid, customTitle: title, content: content)
        let idx = index.map { min(max(0, $0), grp.views.count) } ?? grp.views.count
        grp.views.insert(vid, at: idx)
        if activate { grp.activeView = vid }
        groups[groupID] = grp
        if activate, let rid = rootContaining(group: groupID), var root = roots[rid] {
            root.focusedGroup = groupID
            roots[rid] = root
        }
        notify()
        return vid
    }

    /// Opens a View (typically a `.filePreview` or `.diff` clicked from a terminal) right beside
    /// `sourceGroupID` by default.
    /// - If the exact same file/diff is already open in the same `RootView`, activates and updates it (e.g. `:line`).
    /// - If another non-terminal preview/diff `ViewGroup` already sits beside `sourceGroupID` in the same
    ///   `RootView`, opens as a new tab in that companion group (avoiding endless slivers of narrow splits!).
    /// - Otherwise splits `sourceGroupID` along `direction` (`.right` by default).
    @discardableResult
    func openBeside(_ content: ViewContent, title: String? = nil, from sourceGroupID: ViewGroupID,
                    direction: Direction = .right) -> (view: ViewID, group: ViewGroupID)? {
        guard let rootID = rootContaining(group: sourceGroupID), var root = roots[rootID] else { return nil }

        // 1. Reuse existing identical file preview / diff View in this RootView (updating `:line`).
        for gid in root.layout.groups {
            guard var grp = groups[gid] else { continue }
            for vid in grp.views {
                guard var item = views[vid] else { continue }
                if sameDocument(item.content, content) {
                    item.content = content
                    views[vid] = item
                    grp.activeView = vid
                    groups[gid] = grp
                    root.focusedGroup = gid
                    root.maximizedGroup = nil
                    roots[rootID] = root
                    notify()
                    return (vid, gid)
                }
            }
        }

        // 2. Reuse an existing companion preview/diff group in this RootView if one exists.
        if content.terminalKey == nil {
            for gid in root.layout.groups where gid != sourceGroupID {
                guard let grp = groups[gid],
                      grp.views.allSatisfy({ views[$0]?.content.terminalKey == nil }) else { continue }
                if let vid = addView(content, title: title, into: gid, activate: true) {
                    if var updated = roots[rootID] {
                        updated.maximizedGroup = nil
                        roots[rootID] = updated
                    }
                    notify()
                    return (vid, gid)
                }
            }
        }

        // 3. Otherwise split `sourceGroupID` right beside it!
        let vid = ViewID()
        let newGID = ViewGroupID()
        views[vid] = ViewItem(id: vid, customTitle: title, content: content)
        groups[newGID] = ViewGroup(id: newGID, views: [vid], activeView: vid)
        root.layout = root.layout.splitting(sourceGroupID, with: newGID, direction: direction)
        root.focusedGroup = newGID
        root.maximizedGroup = nil
        roots[rootID] = root
        notify()
        return (vid, newGID)
    }

    private func sameDocument(_ a: ViewContent, _ b: ViewContent) -> Bool {
        switch (a, b) {
        case let (.filePreview(m1, p1, _), .filePreview(m2, p2, _)):
            return m1 == m2 && p1 == p2
        case let (.diff(m1, r1, p1), .diff(m2, r2, p2)):
            return m1 == m2 && r1 == r2 && p1 == p2
        default:
            return false
        }
    }

    // MARK: Drag-Anywhere Mutations

    /// Moves a single View into `targetGroupID` (reordering if same group; detaching & collapsing empty
    /// source group/root if different group, even across different Sidebar Views or Windows!).
    func moveView(_ viewID: ViewID, toGroup targetGroupID: ViewGroupID, at index: Int? = nil) {
        guard views[viewID] != nil, var target = groups[targetGroupID],
              let sourceGID = groupContaining(viewID) else { return }

        if sourceGID == targetGroupID {
            guard let oldIdx = target.views.firstIndex(of: viewID) else { return }
            target.views.remove(at: oldIdx)
            let rawIdx = index ?? target.views.count
            let adjusted = min(max(0, rawIdx > oldIdx ? rawIdx - 1 : rawIdx), target.views.count)
            target.views.insert(viewID, at: adjusted)
            target.activeView = viewID
            groups[targetGroupID] = target
            notify()
            return
        }

        detachViewFromGroup(viewID, groupID: sourceGID)
        // Re-fetch target in case detach updated store structures.
        guard var refreshedTarget = groups[targetGroupID] else { return }
        let idx = index.map { min(max(0, $0), refreshedTarget.views.count) } ?? refreshedTarget.views.count
        refreshedTarget.views.insert(viewID, at: idx)
        refreshedTarget.activeView = viewID
        groups[targetGroupID] = refreshedTarget
        if let rid = rootContaining(group: targetGroupID), var root = roots[rid] {
            root.focusedGroup = targetGroupID
            roots[rid] = root
        }
        notify()
    }

    /// Splits `targetGroupID` along `direction` with a new `ViewGroup` holding `viewID`.
    func splitWithView(_ viewID: ViewID, targetGroup targetGroupID: ViewGroupID, direction: Direction) {
        guard views[viewID] != nil, let sourceGID = groupContaining(viewID),
              let targetRootID = rootContaining(group: targetGroupID) else { return }

        // Dropping the only view of a group onto one of its own edges is a no-op.
        if sourceGID == targetGroupID, groups[sourceGID]?.views.count == 1 { return }

        detachViewFromGroup(viewID, groupID: sourceGID)
        guard var targetRoot = roots[targetRootID], targetRoot.layout.contains(targetGroupID) else { return }

        let newGID = ViewGroupID()
        groups[newGID] = ViewGroup(id: newGID, views: [viewID], activeView: viewID)
        targetRoot.layout = targetRoot.layout.splitting(targetGroupID, with: newGID, direction: direction)
        targetRoot.focusedGroup = newGID
        targetRoot.maximizedGroup = nil
        roots[targetRootID] = targetRoot
        notify()
    }

    /// Merges all tabs of `sourceGroupID` into `targetGroupID` (works across roots and windows).
    func moveGroup(_ sourceGroupID: ViewGroupID, intoGroup targetGroupID: ViewGroupID) {
        guard sourceGroupID != targetGroupID,
              let source = groups[sourceGroupID],
              groups[targetGroupID] != nil else { return }
        let movedViews = source.views
        let active = source.activeView
        removeGroupFromLayout(sourceGroupID)
        guard var target = groups[targetGroupID] else { return }
        target.views.append(contentsOf: movedViews)
        target.activeView = active
        groups[targetGroupID] = target
        if let rid = rootContaining(group: targetGroupID), var root = roots[rid] {
            root.focusedGroup = targetGroupID
            roots[rid] = root
        }
        notify()
    }

    /// Moves an entire `ViewGroup` (all its tabs) into a split beside `targetGroupID`.
    func splitWithGroup(_ sourceGroupID: ViewGroupID, targetGroup targetGroupID: ViewGroupID, direction: Direction) {
        guard sourceGroupID != targetGroupID,
              groups[sourceGroupID] != nil,
              let targetRootID = rootContaining(group: targetGroupID) else { return }

        removeGroupFromLayout(sourceGroupID, keepGroupData: true)
        guard var targetRoot = roots[targetRootID], targetRoot.layout.contains(targetGroupID) else { return }
        targetRoot.layout = targetRoot.layout.splitting(targetGroupID, with: sourceGroupID, direction: direction)
        targetRoot.focusedGroup = sourceGroupID
        targetRoot.maximizedGroup = nil
        roots[targetRootID] = targetRoot
        notify()
    }

    /// Promotes any single View into its own top-level Sidebar View.
    @discardableResult
    func promoteViewToSidebar(_ viewID: ViewID, at index: Int? = nil) -> RootViewID? {
        guard let item = views[viewID], let sourceGID = groupContaining(viewID) else { return nil }
        // If it's already the sole view in a pinned sidebar root, just reorder it in the sidebar!
        if let sourceRootID = rootContaining(group: sourceGID),
           let sourceRoot = roots[sourceRootID],
           sourceRoot.pinnedToSidebar,
           sourceRoot.layout.groups.count == 1,
           groups[sourceGID]?.views.count == 1 {
            if let index { moveSidebarRoot(sourceRootID, to: index) }
            return sourceRootID
        }

        detachViewFromGroup(viewID, groupID: sourceGID)
        let newGID = ViewGroupID()
        let newRID = RootViewID()
        groups[newGID] = ViewGroup(id: newGID, views: [viewID], activeView: viewID)
        roots[newRID] = RootView(id: newRID, customTitle: item.customTitle, layout: .group(newGID), focusedGroup: newGID, pinnedToSidebar: true)
        let clamped = index.map { min(max(0, $0), sidebarOrder.count) } ?? sidebarOrder.count
        sidebarOrder.insert(newRID, at: clamped)
        notify()
        return newRID
    }

    /// Promotes an entire `ViewGroup` into its own top-level Sidebar View.
    @discardableResult
    func promoteGroupToSidebar(_ groupID: ViewGroupID, at index: Int? = nil) -> RootViewID? {
        guard groups[groupID] != nil else { return nil }
        if let sourceRootID = rootContaining(group: groupID),
           let sourceRoot = roots[sourceRootID],
           sourceRoot.layout.groups.count == 1 {
            var updated = sourceRoot
            updated.pinnedToSidebar = true
            roots[sourceRootID] = updated
            if !sidebarOrder.contains(sourceRootID) {
                let clamped = index.map { min(max(0, $0), sidebarOrder.count) } ?? sidebarOrder.count
                sidebarOrder.insert(sourceRootID, at: clamped)
            } else if let index {
                moveSidebarRoot(sourceRootID, to: index)
            }
            notify()
            return sourceRootID
        }

        removeGroupFromLayout(groupID, keepGroupData: true)
        let newRID = RootViewID()
        roots[newRID] = RootView(id: newRID, layout: .group(groupID), focusedGroup: groupID, pinnedToSidebar: true)
        let clamped = index.map { min(max(0, $0), sidebarOrder.count) } ?? sidebarOrder.count
        sidebarOrder.insert(newRID, at: clamped)
        notify()
        return newRID
    }

    /// Reorders a top-level Sidebar View.
    func moveSidebarRoot(_ rootID: RootViewID, to index: Int) {
        guard let oldIdx = sidebarOrder.firstIndex(of: rootID) else { return }
        sidebarOrder.remove(at: oldIdx)
        let adjusted = min(max(0, index > oldIdx ? index - 1 : index), sidebarOrder.count)
        sidebarOrder.insert(rootID, at: adjusted)
        notify()
    }

    /// Merges all Views from `sourceRootID` into `targetRootID`'s focused group as tabs.
    func mergeRoot(_ sourceRootID: RootViewID, into targetRootID: RootViewID) {
        guard sourceRootID != targetRootID,
              let sourceRoot = roots[sourceRootID],
              let targetRoot = roots[targetRootID] else { return }
        let targetGID = targetRoot.focusedGroup
        for gid in sourceRoot.layout.groups {
            moveGroup(gid, intoGroup: targetGID)
        }
    }

    // MARK: Pop-Out & Multi-Window

    @discardableResult
    func registerWindow(id: ClothoWindowID = ClothoWindowID(), activeRoot: RootViewID,
                        sidebarVisible: Bool = true, frame: CGRect? = nil) -> ClothoWindowID {
        windows[id] = ClothoWindowState(id: id, activeRoot: activeRoot, sidebarVisible: sidebarVisible, frame: frame)
        notify()
        return id
    }

    func updateWindow(_ id: ClothoWindowID, activeRoot: RootViewID? = nil, sidebarVisible: Bool? = nil, frame: CGRect? = nil) {
        guard var state = windows[id] else { return }
        if let activeRoot, roots[activeRoot] != nil { state.activeRoot = activeRoot }
        if let sidebarVisible { state.sidebarVisible = sidebarVisible }
        if let frame { state.frame = frame }
        windows[id] = state
        notify()
    }

    func removeWindow(_ id: ClothoWindowID) {
        guard let state = windows.removeValue(forKey: id) else { return }
        // If this window held a non-sidebar popped-out root and no other window shows it, pin it to the
        // sidebar so live terminal shells are never orphaned!
        if var root = roots[state.activeRoot], !root.pinnedToSidebar,
           !windows.values.contains(where: { $0.activeRoot == state.activeRoot }) {
            root.pinnedToSidebar = true
            roots[state.activeRoot] = root
            if !sidebarOrder.contains(state.activeRoot) {
                sidebarOrder.append(state.activeRoot)
            }
        }
        notify()
    }

    /// Pops a single View out into its own new peer Clotho window (sidebar hidden by default, toggleable anytime).
    @discardableResult
    func popOutView(_ viewID: ViewID, frame: CGRect? = nil) -> (window: ClothoWindowID, root: RootViewID)? {
        guard let item = views[viewID], let sourceGID = groupContaining(viewID) else { return nil }
        detachViewFromGroup(viewID, groupID: sourceGID)
        let newGID = ViewGroupID()
        let newRID = RootViewID()
        let newWID = ClothoWindowID()
        groups[newGID] = ViewGroup(id: newGID, views: [viewID], activeView: viewID)
        roots[newRID] = RootView(id: newRID, customTitle: item.customTitle, layout: .group(newGID), focusedGroup: newGID, pinnedToSidebar: false)
        windows[newWID] = ClothoWindowState(id: newWID, activeRoot: newRID, sidebarVisible: false, frame: frame)
        notify()
        return (newWID, newRID)
    }

    /// Pops an entire `ViewGroup` (all its tabs) out into its own new peer Clotho window.
    @discardableResult
    func popOutGroup(_ groupID: ViewGroupID, frame: CGRect? = nil) -> (window: ClothoWindowID, root: RootViewID)? {
        guard groups[groupID] != nil else { return nil }
        removeGroupFromLayout(groupID, keepGroupData: true)
        let newRID = RootViewID()
        let newWID = ClothoWindowID()
        roots[newRID] = RootView(id: newRID, layout: .group(groupID), focusedGroup: groupID, pinnedToSidebar: false)
        windows[newWID] = ClothoWindowState(id: newWID, activeRoot: newRID, sidebarVisible: false, frame: frame)
        notify()
        return (newWID, newRID)
    }

    /// Opens an existing `RootView` in a new peer window.
    @discardableResult
    func popOutRoot(_ rootID: RootViewID, sidebarVisible: Bool = false, frame: CGRect? = nil) -> ClothoWindowID? {
        guard roots[rootID] != nil else { return nil }
        let wid = ClothoWindowID()
        windows[wid] = ClothoWindowState(id: wid, activeRoot: rootID, sidebarVisible: sidebarVisible, frame: frame)
        notify()
        return wid
    }

    /// Pins a popped-out window's root View into the sidebar so it stays accessible from every window.
    func dockWindowToSidebar(_ windowID: ClothoWindowID) {
        guard let state = windows[windowID], var root = roots[state.activeRoot] else { return }
        root.pinnedToSidebar = true
        roots[state.activeRoot] = root
        if !sidebarOrder.contains(state.activeRoot) {
            sidebarOrder.append(state.activeRoot)
        }
        notify()
    }

    // MARK: Focus, Split Ratio, Maximize, Rename, Close

    @discardableResult
    func selectView(_ viewID: ViewID) -> RootViewID? {
        guard let gid = groupContaining(viewID), var grp = groups[gid],
              let rid = rootContaining(group: gid), var root = roots[rid] else { return nil }
        grp.activeView = viewID
        groups[gid] = grp
        root.focusedGroup = gid
        if let maxG = root.maximizedGroup, maxG != gid {
            root.maximizedGroup = nil
        }
        roots[rid] = root
        notify()
        return rid
    }

    func focusGroup(_ groupID: ViewGroupID) {
        guard let rid = rootContaining(group: groupID), var root = roots[rid] else { return }
        root.focusedGroup = groupID
        roots[rid] = root
        notify()
    }

    func setSplitRatio(_ splitID: ViewSplitID, ratio: Double, in rootID: RootViewID) {
        guard var root = roots[rootID] else { return }
        root.layout = root.layout.settingRatio(ratio, for: splitID)
        roots[rootID] = root
        notify()
    }

    func toggleMaximize(group groupID: ViewGroupID, in rootID: RootViewID) {
        guard var root = roots[rootID], root.layout.contains(groupID) else { return }
        root.maximizedGroup = (root.maximizedGroup == groupID) ? nil : groupID
        root.focusedGroup = groupID
        roots[rootID] = root
        notify()
    }

    func renameRoot(_ rootID: RootViewID, title: String?) {
        guard var root = roots[rootID] else { return }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        root.customTitle = (trimmed?.isEmpty == false) ? trimmed : nil
        roots[rootID] = root
        notify()
    }

    func renameView(_ viewID: ViewID, title: String?) {
        guard var item = views[viewID] else { return }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        item.customTitle = (trimmed?.isEmpty == false) ? trimmed : nil
        views[viewID] = item
        notify()
    }

    func setRootColor(_ rootID: RootViewID, color: WorkspaceHighlight?) {
        guard var root = roots[rootID] else { return }
        root.color = color
        roots[rootID] = root
        notify()
    }

    /// Closes a single View and returns its content (so callers can close the daemon PTY if `.terminal`).
    @discardableResult
    func closeView(_ viewID: ViewID) -> ViewContent? {
        guard let content = removeViewInternal(viewID) else { return nil }
        notify()
        return content
    }

    /// Closes every View in `groupID` and returns their contents.
    @discardableResult
    func closeGroup(_ groupID: ViewGroupID) -> [ViewContent] {
        guard let grp = groups[groupID] else { return [] }
        let ids = grp.views
        suppressNotifications = true
        let closed = ids.compactMap { removeViewInternal($0) }
        suppressNotifications = false
        if !closed.isEmpty { notify() }
        return closed
    }

    /// Closes every View in `rootID` and returns their contents.
    @discardableResult
    func closeRoot(_ rootID: RootViewID) -> [ViewContent] {
        guard let root = roots[rootID] else { return [] }
        let ids = root.layout.groups.flatMap { groups[$0]?.views ?? [] }
        suppressNotifications = true
        let closed = ids.compactMap { removeViewInternal($0) }
        suppressNotifications = false
        if !closed.isEmpty { notify() }
        return closed
    }

    // MARK: Internal Helpers

    private func removeViewInternal(_ viewID: ViewID) -> ViewContent? {
        guard let item = views.removeValue(forKey: viewID) else { return nil }
        if let gid = groupContaining(viewID) {
            detachViewFromGroup(viewID, groupID: gid)
        }
        return item.content
    }

    private func detachViewFromGroup(_ viewID: ViewID, groupID: ViewGroupID) {
        guard var grp = groups[groupID], let idx = grp.views.firstIndex(of: viewID) else { return }
        grp.views.remove(at: idx)
        if grp.views.isEmpty {
            removeGroupFromLayout(groupID)
        } else {
            if grp.activeView == viewID {
                grp.activeView = grp.views[min(idx, grp.views.count - 1)]
            }
            groups[groupID] = grp
        }
    }

    private func removeGroupFromLayout(_ groupID: ViewGroupID, keepGroupData: Bool = false) {
        if !keepGroupData {
            groups.removeValue(forKey: groupID)
        }
        guard let rootID = rootContaining(group: groupID), var root = roots[rootID] else { return }
        if let newLayout = root.layout.removing(groupID) {
            root.layout = newLayout
            if !newLayout.contains(root.focusedGroup), let first = newLayout.groups.first {
                root.focusedGroup = first
            }
            if let maxG = root.maximizedGroup, !newLayout.contains(maxG) {
                root.maximizedGroup = nil
            }
            roots[rootID] = root
        } else {
            roots.removeValue(forKey: rootID)
            sidebarOrder.removeAll { $0 == rootID }
            // Reassign any window pointing at the closed root (or remove detached windows).
            let fallback = sidebarOrder.first
            for (wid, var wstate) in windows where wstate.activeRoot == rootID {
                if wstate.sidebarVisible, let fallback {
                    wstate.activeRoot = fallback
                    windows[wid] = wstate
                } else {
                    windows.removeValue(forKey: wid)
                }
            }
        }
    }

    private func pruneInvalidState() {
        // Ensure every group only references existing views and has a valid activeView.
        for (gid, var grp) in groups {
            grp.views.removeAll { views[$0] == nil }
            if grp.views.isEmpty {
                groups.removeValue(forKey: gid)
            } else {
                if !grp.views.contains(grp.activeView) {
                    grp.activeView = grp.views[0]
                }
                groups[gid] = grp
            }
        }
        // Ensure every root only references live groups.
        for (rid, var root) in roots {
            var layout: ViewLayout? = root.layout
            for gid in root.layout.groups where groups[gid] == nil {
                layout = layout?.removing(gid)
            }
            if let validLayout = layout, let first = validLayout.groups.first {
                root.layout = validLayout
                if !validLayout.contains(root.focusedGroup) { root.focusedGroup = first }
                if let maxG = root.maximizedGroup, !validLayout.contains(maxG) { root.maximizedGroup = nil }
                roots[rid] = root
            } else {
                roots.removeValue(forKey: rid)
            }
        }
        // Deduplicate & validate sidebarOrder.
        var seen = Set<RootViewID>()
        sidebarOrder = sidebarOrder.filter { rid in
            guard let r = roots[rid], r.pinnedToSidebar else { return false }
            return seen.insert(rid).inserted
        }
        for (rid, root) in roots where root.pinnedToSidebar && !seen.contains(rid) {
            sidebarOrder.append(rid)
        }
        // Validate windows.
        for (wid, var wstate) in windows where roots[wstate.activeRoot] == nil {
            if wstate.sidebarVisible, let fallback = sidebarOrder.first {
                wstate.activeRoot = fallback
                windows[wid] = wstate
            } else {
                windows.removeValue(forKey: wid)
            }
        }
    }
}
