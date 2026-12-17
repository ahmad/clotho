import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

@MainActor
final class UnifiedViewsIntegrationTests: XCTestCase {
    override func setUp() {
        _ = NSApplication.shared
    }

    func testViewCanvasRendersTerminalAndFilePreviewSideBySideWithMaximize() {
        let store = ViewStore(storageURL: nil)
        let created = store.createRootView(with: .terminal(machine: AppDelegate.localKey, pane: 1), title: "Work")
        let opened = store.openBeside(
            .filePreview(machine: AppDelegate.localKey, path: "/tmp/index.html", line: nil),
            from: created.group,
            direction: .right
        )
        XCTAssertNotNil(opened)
        guard let opened, let root = store.roots[created.root] else { return XCTFail("missing split") }

        let canvas = ViewCanvasView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        let leftGroup = ViewGroupView(groupID: created.group)
        let rightGroup = ViewGroupView(groupID: opened.group)
        let leftContent = NSView()
        let rightContent = FilePreviewView()

        leftGroup.configure(
            tabs: [ViewTabDescriptor(id: created.view, title: "zsh", iconSymbol: "terminal", machineBadge: nil, agentMark: nil, isActive: true)],
            content: leftContent,
            focused: false
        )
        rightGroup.configure(
            tabs: [ViewTabDescriptor(id: opened.view, title: "index.html", iconSymbol: "globe", machineBadge: nil, agentMark: nil, isActive: true)],
            content: rightContent,
            focused: true
        )

        canvas.show(layout: root.layout, groups: [created.group: leftGroup, opened.group: rightGroup], maximized: nil)
        canvas.layoutSubtreeIfNeeded()

        XCTAssertFalse(leftGroup.isHidden)
        XCTAssertFalse(rightGroup.isHidden)
        XCTAssertEqual(leftGroup.frame.width, 500, accuracy: 2)
        XCTAssertEqual(rightGroup.frame.width, 500, accuracy: 2)
        XCTAssertGreaterThanOrEqual(rightGroup.frame.minX, leftGroup.frame.maxX)

        // Maximizing the preview group hides the terminal group and expands preview to full width.
        canvas.show(layout: root.layout, groups: [created.group: leftGroup, opened.group: rightGroup], maximized: opened.group)
        canvas.layoutSubtreeIfNeeded()
        XCTAssertTrue(leftGroup.isHidden)
        XCTAssertFalse(rightGroup.isHidden)
        XCTAssertEqual(rightGroup.frame.width, 1000, accuracy: 1)
    }

    func testUnifiedSidebarRendersRowsAndDropZonesForMergeAndPromote() throws {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 640),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 240, height: 640))
        win.contentView = sidebar

        let rootA = RootViewID()
        let rootB = RootViewID()
        let items = [
            UnifiedSidebarViewItem(id: rootA, title: "Clotho", machineSymbol: "laptopcomputer",
                                   machineTooltip: "MacBook", viewCount: 2,
                                   mark: AgentMarkCount(mark: .working, count: 1), highlight: .blue,
                                   isSelected: true, isPoppedOutElsewhere: false),
            UnifiedSidebarViewItem(id: rootB, title: "Server", machineSymbol: "server.rack",
                                   machineTooltip: "Linux", viewCount: 1,
                                   mark: nil, highlight: nil,
                                   isSelected: false, isPoppedOutElsewhere: true),
        ]
        sidebar.updateUnifiedViews(
            agents: [],
            items: items,
            machineChoices: [
                MachinePickerChoice(key: AppDelegate.localKey, title: "MacBook", isLocal: true, isConnected: true),
                MachinePickerChoice(key: "linux-1", title: "Linux", isLocal: false, isConnected: true),
            ]
        )
        sidebar.layoutSubtreeIfNeeded()

        XCTAssertEqual(sidebar.unifiedViewRows.count, 2)
        let rowB = try XCTUnwrap(sidebar.unifiedViewRows.last?.row)
        let draggedView = ViewDragPayload.view(ViewID())

        // Dropping in the middle of row B merges into root B.
        let rowBMidInWindow = rowB.convert(NSPoint(x: rowB.bounds.midX, y: rowB.bounds.midY), to: nil)
        let mergeDrop = sidebar.unifiedViewDrop(draggedView, at: rowBMidInWindow)
        guard case .mergeInto(let targetRoot, _) = mergeDrop else {
            return XCTFail("Expected .mergeInto for center of row B, got \(String(describing: mergeDrop))")
        }
        XCTAssertEqual(targetRoot, rootB)

        // Dropping near the bottom edge of row B inserts a promoted top-level Sidebar View after row B.
        let edgeY = rowB.isFlipped ? rowB.bounds.maxY - 1 : rowB.bounds.minY + 1
        let rowBEdgeInWindow = rowB.convert(NSPoint(x: rowB.bounds.midX, y: edgeY), to: nil)
        let insertDrop = sidebar.unifiedViewDrop(draggedView, at: rowBEdgeInWindow)
        guard case .insertAt(let idx, _, _, _) = insertDrop else {
            return XCTFail("Expected .insertAt near bottom edge of row B, got \(String(describing: insertDrop))")
        }
        XCTAssertEqual(idx, 2)
    }

    func testPopOutPeerWindowSidebarToggleAndDockBackToSidebar() async throws {
        UserDefaults.standard.set(true, forKey: "LaunchInBackground")
        defer { UserDefaults.standard.removeObject(forKey: "LaunchInBackground") }

        let app = AppDelegate()
        let localBackend = FakeBackend()
        let linuxBackend = FakeBackend()
        let localSession = MachineConnection(machine: .local, backend: localBackend)
        let linuxMachine = Machine(id: "linux-test", label: "Linux", target: "user@linux", isEnabled: true)
        let linuxSession = MachineConnection(machine: linuxMachine, backend: linuxBackend)
        app.connections[AppDelegate.localKey] = localSession
        app.connections[linuxMachine.key] = linuxSession
        try await localSession.store.start()
        try await linuxSession.store.start()

        let c1 = try await localBackend.createWorkspace(name: "Local", spawn: SpawnOptions())
        let c2 = try await linuxBackend.createWorkspace(name: "Remote", spawn: SpawnOptions())
        // Let ModelStore receive state updates.
        for _ in 0..<20 where localSession.store.state.panes.isEmpty || linuxSession.store.state.panes.isEmpty {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        app.viewStore.reconcile(machine: AppDelegate.localKey, state: localSession.store.state)
        app.viewStore.reconcile(machine: linuxMachine.key, state: linuxSession.store.state)
        XCTAssertEqual(app.viewStore.sidebarOrder.count, 2)

        // Open a file preview beside the local terminal -> splits right; second file joins preview group as tab!
        app.openFileAsUnifiedView(machineKey: AppDelegate.localKey, path: "/tmp/doc1.md", line: nil,
                                  besidePane: PaneKey(machine: AppDelegate.localKey, pane: c1.pane))
        let localLoc = try XCTUnwrap(app.viewStore.view(forTerminal: PaneKey(machine: AppDelegate.localKey, pane: c1.pane)))
        XCTAssertEqual(app.viewStore.roots[localLoc.root]?.layout.groups.count, 2, "file preview should split right beside terminal")

        app.openFileAsUnifiedView(machineKey: AppDelegate.localKey, path: "/tmp/doc2.html", line: 12,
                                  besidePane: PaneKey(machine: AppDelegate.localKey, pane: c1.pane))
        XCTAssertEqual(app.viewStore.roots[localLoc.root]?.layout.groups.count, 2, "second file reuses companion preview group as tab")
        XCTAssertEqual(app.viewStore.viewCount(in: localLoc.root), 3)

        // Drag Linux terminal into the local RootView -> cross-machine split!
        let linuxLoc = try XCTUnwrap(app.viewStore.view(forTerminal: PaneKey(machine: linuxMachine.key, pane: c2.pane)))
        app.handleCanvasDrop(.view(linuxLoc.view), onto: localLoc.group, zone: .bottom, tabIndex: nil, windowID: app.primaryWindowID)
        XCTAssertEqual(app.viewStore.machines(in: localLoc.root), [AppDelegate.localKey, linuxMachine.key])

        // Pop out the Linux terminal into its own peer ClothoWindowController!
        let peer = try XCTUnwrap(app.popOutViewIntoPeerWindow(linuxLoc.view, at: NSRect(x: 100, y: 100, width: 800, height: 500)))
        XCTAssertTrue(peer.isSidebarHidden, "popped-out View starts clean with sidebar hidden")
        peer.toggleSidebar(animated: false)
        XCTAssertFalse(peer.isSidebarHidden, "peer window can independently show its sidebar")
        XCTAssertEqual(app.viewStore.windows[peer.windowID]?.sidebarVisible, true)

        // Dock it cleanly back into the sidebar!
        let detachedRoot = try XCTUnwrap(app.viewStore.windows[peer.windowID]?.activeRoot)
        XCTAssertFalse(app.viewStore.sidebarOrder.contains(detachedRoot))
        app.dockPeerWindowToSidebar(peer.windowID)
        XCTAssertTrue(app.viewStore.sidebarOrder.contains(detachedRoot), "docked View returns to the unified sidebar")
        XCTAssertNil(app.peerWindows[peer.windowID])

        localSession.store.stop()
        linuxSession.store.stop()
    }

    func testWindowBarTitleNeverOverlapsTrafficLightsOrSidebarToggle() throws {
        UserDefaults.standard.set(true, forKey: "LaunchInBackground")
        defer { UserDefaults.standard.removeObject(forKey: "LaunchInBackground") }

        let app = AppDelegate()
        app.connections[AppDelegate.localKey] = MachineConnection(machine: .local, backend: FakeBackend())
        let created = app.viewStore.createRootView(with: .terminal(machine: AppDelegate.localKey, pane: 1), title: "External data enrichment tools")
        let peer = try XCTUnwrap(app.popOutRootIntoPeerWindow(created.root, at: NSRect(x: 100, y: 100, width: 900, height: 600)))
        defer { peer.closeThisWindow() }

        func assertNoOverlap(_ context: String) throws {
            peer.container.layoutSubtreeIfNeeded()
            let corner = try XCTUnwrap(peer.container.subviews.first { $0 is WindowButtons })
            let toggle = try XCTUnwrap(peer.container.subviews.first { ($0 as? QuietButton)?.accessibilityLabel() == "Show/Hide Sidebar" })
            let cornerRect = peer.container.convert(corner.bounds, from: corner)
            let toggleRect = peer.container.convert(toggle.bounds, from: toggle)
            let titleRect = peer.container.convert(peer.windowBar.titleStack.bounds, from: peer.windowBar.titleStack)
            XCTAssertGreaterThanOrEqual(titleRect.minX, cornerRect.maxX, "\(context): title must clear traffic lights")
            XCTAssertGreaterThanOrEqual(titleRect.minX, toggleRect.maxX + 6, "\(context): title must clear sidebar toggle")
        }

        try assertNoOverlap("initial popped-out (sidebar hidden)")
        peer.toggleSidebar(animated: false)
        try assertNoOverlap("after showing sidebar")
        peer.toggleSidebar(animated: false)
        try assertNoOverlap("after hiding sidebar again")
    }

    func testSidebarGroupingByMachineMultiMachineAndFlatToggle() throws {
        let savedGrouping = UserDefaults.standard.string(forKey: SidebarViewsGrouping.defaultsKey)
        defer {
            if let savedGrouping {
                UserDefaults.standard.set(savedGrouping, forKey: SidebarViewsGrouping.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SidebarViewsGrouping.defaultsKey)
            }
        }
        UserDefaults.standard.removeObject(forKey: SidebarViewsGrouping.defaultsKey)
        XCTAssertEqual(SidebarViewsGrouping.current, .byMachine, "grouping by machine is the default")

        let app = AppDelegate()
        let localSession = MachineConnection(machine: .local, backend: FakeBackend())
        let linuxMachine = Machine(id: "linux-grp", label: "Personal Linux", target: "user@linux", isEnabled: true)
        let linuxSession = MachineConnection(machine: linuxMachine, backend: FakeBackend())
        app.connections[AppDelegate.localKey] = localSession
        app.connections[linuxMachine.key] = linuxSession

        let localRoot = app.viewStore.createRootView(with: .terminal(machine: AppDelegate.localKey, pane: 1), title: "Local Shell")
        let linuxRoot = app.viewStore.createRootView(with: .terminal(machine: linuxMachine.key, pane: 2), title: "Clotho")
        let mixedRoot = app.viewStore.createRootView(with: .terminal(machine: AppDelegate.localKey, pane: 3), title: "Hybrid")
        _ = app.viewStore.addView(.terminal(machine: linuxMachine.key, pane: 4), into: mixedRoot.group)

        let flatItems = app.unifiedSidebarItems(selectedRootID: localRoot.root)
        let groups = app.unifiedSidebarMachineGroups(items: flatItems)
        XCTAssertEqual(groups.first?.title, "Multi-Machine")
        XCTAssertEqual(groups.first?.items.map(\.id), [mixedRoot.root])
        XCTAssertEqual(groups.first(where: { $0.key == AppDelegate.localKey })?.items.map(\.id), [localRoot.root])
        XCTAssertEqual(groups.first(where: { $0.key == linuxMachine.key })?.items.map(\.id), [linuxRoot.root])

        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 240, height: 640))
        func machineHeaderCount(in view: NSView) -> Int {
            view.subviews.reduce(0) { $0 + ($1 is MachineHeader ? 1 : 0) + machineHeaderCount(in: $1) }
        }

        sidebar.updateUnifiedViews(agents: [], items: flatItems, machineGroups: groups,
                                   machineChoices: app.machinePickerChoices(), grouping: .byMachine)
        XCTAssertGreaterThanOrEqual(machineHeaderCount(in: sidebar), 3, "renders Multi-Machine + local + linux headers")
        XCTAssertEqual(sidebar.unifiedViewRows.count, 3)

        sidebar.updateUnifiedViews(agents: [], items: flatItems, machineGroups: groups,
                                   machineChoices: app.machinePickerChoices(), grouping: .flat)
        XCTAssertEqual(machineHeaderCount(in: sidebar), 0, "flat mode hides machine headers")
        XCTAssertEqual(sidebar.unifiedViewRows.count, 3)
    }
}
