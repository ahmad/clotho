import AppKit
import ClothoKit
import XCTest
@testable import Clotho

/// The sidebar in two parts: the machines and their Workspaces on top, scrolling on their own, then a divider
/// that drags, then the Agents panel (its header over its own scrolling rows) on the footer. The panel's height
/// is the user's (a third until dragged) and it collapses to its header; both are remembered.
@MainActor
final class SidebarAgentsPanelTests: XCTestCase {
    private var window: NSWindow!
    private var sidebar: SidebarView!
    /// The user's own: put back after each test.
    private static let keys = [SidebarView.agentsHeightKey, SidebarView.agentsCollapsedKey, SidebarView.agentsFilterKey, SidebarView.workingExpandedKey, "CollapsedMachines"]
    private var saved: [String: Any] = [:]

    override func setUp() {
        _ = NSApplication.shared
        saved = [:]
        for key in Self.keys {
            saved[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        make()
    }

    override func tearDown() {
        window.close()
        for key in Self.keys {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    // MARK: Fixtures

    private func make(height: CGFloat = 700, appearance: NSAppearance? = nil) {
        window?.close()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 236, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let appearance { window.appearance = appearance }
        sidebar = SidebarView(frame: window.contentView!.bounds)
        window.contentView = sidebar
    }

    /// `since` counts from here, so the review images show ages of minutes (the order only needs the gaps).
    private static let base = Date().timeIntervalSince1970 - 1000

    private func entry(_ pane: PaneID, _ state: AgentInfo.State, needsUser: Bool? = nil, attention: Bool? = true,
                       message: String? = nil, since: Double = 100, workspace: String = "clotho", tab: String = "alerts") -> AgentEntry {
        var entry = AgentEntry(machine: "local", machineName: "devbox", pane: pane,
                               workspace: Workspace(id: 1, name: workspace, tabs: []), tab: nil, paneTitle: nil, tabTitle: tab,
                               info: AgentInfo(kind: "claude", state: state, source: "hook", message: message,
                                               since: Self.base + since,
                                               attention: attention, needsUser: needsUser),
                               canReply: false)
        entry.canMute = true
        return entry
    }

    private func waiting(_ pane: PaneID, since: Double = 100) -> AgentEntry {
        entry(pane, .waiting, needsUser: true, message: "Allow Bash: cargo test", since: since, tab: "tab \(pane)")
    }
    private func done(_ pane: PaneID) -> AgentEntry {
        entry(pane, .done, needsUser: false, message: "All 212 tests pass.", since: 300, workspace: "docs", tab: "tests")
    }
    private func working(_ pane: PaneID) -> AgentEntry {
        entry(pane, .running, attention: nil, message: "Editing Sources/Model.swift", since: 400, workspace: "infra", tab: "deploy")
    }

    /// Two waiting (5 the longer), one finished and two working (closed unless opened).
    private var mixed: [AgentEntry] { [waiting(3, since: 250), waiting(5, since: 100), done(2), working(1), working(6)] }

    /// devbox with Workspaces `ids` ("clotho", "docs", "infra", then "Workspace n"), one tab each.
    private func groups(_ ids: [WorkspaceID] = [1, 2], selected: WorkspaceID? = 1, macbook: Bool = false) -> [SidebarGroup] {
        let names: [WorkspaceID: String] = [1: "clotho", 2: "docs", 3: "infra"]
        let workspaces = ids.map { id in
            Workspace(id: id, name: names[id] ?? "Workspace \(id)", tabs: [Tab(id: TabID(id * 10), activePane: PaneID(id * 100), layout: .pane(PaneID(id * 100)))])
        }
        var groups = [SidebarGroup(key: "local", title: "devbox", status: (nil, nil), workspaces: workspaces, selected: selected,
                                   isConnected: true, isLocal: true)]
        if macbook {
            groups.append(SidebarGroup(key: "macbook", title: "macbook", status: (Theme.success, nil),
                                       workspaces: [Workspace(id: 7, name: "site", tabs: [Tab(id: 70, activePane: 700, layout: .pane(700))])],
                                       selected: nil, isConnected: true, isLocal: false))
        }
        return groups
    }

    private func update(_ agents: [AgentEntry], _ groups: [SidebarGroup]? = nil) {
        sidebar.update(agents: agents, groups: groups ?? self.groups())
        sidebar.layoutSubtreeIfNeeded()
    }

    private func all<T: NSView>(_ type: T.Type) -> [T] {
        func find(_ view: NSView) -> [T] { view.subviews.flatMap { ($0 as? T).map { [$0] } ?? find($0) } }
        return find(sidebar)
    }

    private var panel: NSView { sidebar.agentsPanel }
    private var divider: AgentsDivider { sidebar.agentsDivider }
    private var top: NSScrollView { sidebar.workspacesScroll }
    /// A third of what the two parts share.
    private func third(_ height: CGFloat) -> CGFloat {
        ((height - SidebarView.topInset - SidebarFooter.height - SidebarView.agentsDividerHeight) / 3).rounded()
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat = 100, y: CGFloat = 0, clickCount: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1))
    }

    /// A press and release in the middle of `view` (the `clickCount`th click of a run); `inside` false: the
    /// release is well above it, off the view.
    private func click(_ view: NSView, clickCount: Int = 1, inside: Bool = true) throws {
        let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        view.mouseDown(with: try mouse(.leftMouseDown, x: middle.x, y: middle.y, clickCount: clickCount))
        let up = inside ? middle.y : middle.y + view.bounds.height * 4
        view.mouseUp(with: try mouse(.leftMouseUp, x: middle.x, y: up, clickCount: clickCount))
    }

    private func press(_ code: UInt16) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, characters: "",
                                                   charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        sidebar.keyDown(with: event)
    }

    /// Whether all of `row` shows in the panel's scroll view.
    private func showsInPanel(_ row: NSView) -> Bool {
        let clip = sidebar.agentsScroll.contentView
        return clip.bounds.insetBy(dx: -0.5, dy: -0.5).contains(clip.convert(row.bounds, from: row))
    }

    /// The views reachable through the accessibility tree from the sidebar.
    private func accessibilityViews() -> [NSView] {
        var found: [NSView] = []
        var queue: [Any] = [sidebar!]
        var seen = Set<ObjectIdentifier>()
        while let next = queue.popLast(), seen.count < 20000 {
            let object = next as AnyObject
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if let view = object as? NSView { found.append(view) }
            if let children = (object as? NSAccessibilityProtocol)?.accessibilityChildren() { queue.append(contentsOf: children) }
        }
        return found
    }

    // MARK: Layout

    func testPanelSitsAboveTheFooterBelowTheWorkspaces() {
        update(mixed)
        let footer = sidebar.footer.frame
        XCTAssertEqual(footer.minY, 0)
        XCTAssertEqual(panel.frame.minY, footer.maxY, accuracy: 0.5, "the panel sits on the footer")
        XCTAssertEqual(divider.frame.minY, panel.frame.maxY, accuracy: 0.5, "the divider on the panel")
        XCTAssertEqual(divider.frame.height, SidebarView.agentsDividerHeight, accuracy: 0.5)
        XCTAssertEqual(top.frame.minY, divider.frame.maxY, accuracy: 0.5, "the Workspaces end at the divider")
        XCTAssertEqual(top.frame.maxY, 700 - SidebarView.topInset, accuracy: 0.5)
        XCTAssertEqual(sidebar.agentsHeader.frame.maxY, panel.bounds.maxY, accuracy: 0.5, "the header on top of the panel")
        XCTAssertFalse(sidebar.agentRows.isEmpty)
        XCTAssertTrue(all(AgentRow.self).allSatisfy { $0.isDescendant(of: sidebar.agentsScroll) })
        XCTAssertFalse(all(WorkspaceRow.self).isEmpty)
        XCTAssertTrue(all(WorkspaceRow.self).allSatisfy { $0.isDescendant(of: top) })
        XCTAssertTrue(all(MachineHeader.self).allSatisfy { $0.isDescendant(of: top) })
    }

    func testDefaultIsAThird() {
        update(mixed)
        XCTAssertNil(sidebar.chosenAgentsHeight)
        XCTAssertEqual(panel.frame.height, third(700), accuracy: 0.5)
        XCTAssertEqual(divider.isEnabled, true, "open with rows: it drags")
    }

    func testDividerDragSetsClampsAndSaves() throws {
        update(mixed)
        let footerTop = sidebar.footer.frame.maxY, half = SidebarView.agentsDividerHeight / 2
        sidebar.setAgentsHeight(pointerY: footerTop + 200 + half)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, 200, accuracy: 0.5, "from the footer's top to the divider's middle")
        XCTAssertEqual(divider.frame.midY, footerTop + 200 + half, accuracy: 0.5, "the divider follows the pointer")

        // The real drag: down, dragged, up.
        divider.mouseDown(with: try mouse(.leftMouseDown, y: divider.frame.midY))
        divider.mouseDragged(with: try mouse(.leftMouseDragged, y: footerTop + 250 + half))
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, 250, accuracy: 0.5)
        XCTAssertNil(UserDefaults.standard.object(forKey: SidebarView.agentsHeightKey), "saved when the drag ends")

        // To the top: the Workspaces keep their minimum.
        divider.mouseDragged(with: try mouse(.leftMouseDragged, y: 10_000))
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(top.frame.height, SidebarView.agentsTopMinimum - 0.5)
        XCTAssertEqual(panel.frame.height, 700 - SidebarView.topInset - SidebarView.agentsTopMinimum - SidebarView.agentsDividerHeight
                       - SidebarFooter.height, accuracy: 0.5)

        // To the bottom: the panel keeps a header and one card.
        divider.mouseDragged(with: try mouse(.leftMouseDragged, y: -500))
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, SidebarView.agentsPanelMinimum.rounded(), accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(panel.frame.height, AgentsPanelHeader.height + AgentRow.cardHeight)
        XCTAssertTrue(showsInPanel(sidebar.agentRows[0]), "the first card shows whole under its title")

        divider.mouseUp(with: try mouse(.leftMouseUp, y: 0))
        XCTAssertEqual(UserDefaults.standard.double(forKey: SidebarView.agentsHeightKey), Double(SidebarView.agentsPanelMinimum.rounded()))
        XCTAssertEqual(sidebar.chosenAgentsHeight, SidebarView.agentsPanelMinimum.rounded())
    }

    /// A drag keeps the point it grabbed under the pointer: the divider doesn't jump to put its middle there
    /// first (at 160% the divider is 14.4 pt tall, so a grab near its edge jumped 7.2 pt).
    func testDividerDragKeepsTheGrabPoint() throws {
        let savedScale = UIScale.factor
        defer { UIScale.factor = savedScale }
        for zoom in [1, 1.6] as [CGFloat] {
            UIScale.factor = zoom
            UserDefaults.standard.removeObject(forKey: SidebarView.agentsHeightKey)
            make()
            update(mixed)
            let what = "at \(Int(zoom * 100))%"
            let height = panel.frame.height, middle = divider.frame.midY
            let grab = middle + 3
            divider.mouseDown(with: try mouse(.leftMouseDown, y: grab))
            divider.mouseDragged(with: try mouse(.leftMouseDragged, y: grab))
            sidebar.layoutSubtreeIfNeeded()
            XCTAssertEqual(panel.frame.height, height, accuracy: 0.5, "a drag that hasn't moved changes nothing \(what)")
            XCTAssertEqual(divider.frame.midY, middle, accuracy: 0.5, what)

            divider.mouseDragged(with: try mouse(.leftMouseDragged, y: grab + 60))
            sidebar.layoutSubtreeIfNeeded()
            XCTAssertEqual(divider.frame.midY, grab + 60 - 3, accuracy: 0.5, "the grabbed point stays under the pointer \(what)")
            XCTAssertEqual(panel.frame.height, height + 60, accuracy: 0.5, what)
            divider.mouseUp(with: try mouse(.leftMouseUp, y: grab + 60))
        }
    }

    func testHeightAndCollapsedPersist() throws {
        update(mixed)
        sidebar.setAgentsHeight(pointerY: sidebar.footer.frame.maxY + 300 + SidebarView.agentsDividerHeight / 2)
        divider.mouseUp(with: try mouse(.leftMouseUp))
        sidebar.setAgentsCollapsed(true, animated: false)

        make()
        XCTAssertEqual(sidebar.chosenAgentsHeight, 300, "the height, read back")
        XCTAssertTrue(sidebar.isAgentsCollapsed, "and collapsed")
        update(mixed)
        XCTAssertEqual(panel.frame.height, AgentsPanelHeader.height, accuracy: 0.5)
        XCTAssertFalse(sidebar.agentsHeader.chevron.isExpanded)
        sidebar.setAgentsCollapsed(false, animated: false)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, 300, accuracy: 0.5)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: SidebarView.agentsCollapsedKey))
    }

    func testWindowResizeKeepsTheChoiceAndClamps() {
        update(mixed)
        sidebar.setAgentsHeight(pointerY: sidebar.footer.frame.maxY + 400 + SidebarView.agentsDividerHeight / 2)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, 400, accuracy: 0.5)

        window.setContentSize(NSSize(width: 236, height: 320))
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.frame.height, 320)
        XCTAssertLessThan(panel.frame.height, 400, "the panel gives way first")
        XCTAssertGreaterThanOrEqual(top.frame.height, SidebarView.agentsTopMinimum - 0.5, "the Workspaces keep their minimum")
        XCTAssertGreaterThanOrEqual(panel.frame.height, SidebarView.agentsPanelMinimum - 0.5)
        XCTAssertEqual(top.frame.minY, divider.frame.maxY, accuracy: 0.5)
        XCTAssertEqual(sidebar.chosenAgentsHeight, 400, "the choice is kept")

        window.setContentSize(NSSize(width: 236, height: 900))
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, 400, accuracy: 0.5, "and given back")
        XCTAssertEqual(top.frame.maxY, 900 - SidebarView.topInset, accuracy: 0.5)
    }

    // MARK: Collapse

    func testCollapseAndExpand() throws {
        update(mixed)
        let header = sidebar.agentsHeader!
        try click(header)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        XCTAssertEqual(panel.frame.height, AgentsPanelHeader.height, accuracy: 0.5, "the header alone")
        XCTAssertTrue(sidebar.agentsScroll.isHidden)
        XCTAssertFalse(divider.isEnabled, "nothing to drag")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: SidebarView.agentsCollapsedKey), "remembered")
        XCTAssertEqual(header.accessibilityValue() as? String, "collapsed")
        XCTAssertEqual(top.frame.minY, divider.frame.maxY, accuracy: 0.5, "the Workspaces take the room")
        XCTAssertEqual(sidebar.agentRows.count, 5, "the rows are still built")

        try click(header)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertFalse(sidebar.isAgentsCollapsed)
        XCTAssertEqual(panel.frame.height, third(700), accuracy: 0.5, "back to its height")
        XCTAssertFalse(sidebar.agentsScroll.isHidden)
        XCTAssertTrue(divider.isEnabled)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: SidebarView.agentsCollapsedKey))
        XCTAssertEqual(header.accessibilityValue() as? String, "expanded")
    }

    /// A double-click is one toggle: the second click doesn't flip the panel back. A press that moves off the
    /// header before it lets go does nothing.
    func testDoubleClickTogglesOnce() throws {
        update(mixed)
        let header = sidebar.agentsHeader!
        try click(header, clickCount: 1)
        try click(header, clickCount: 2)
        XCTAssertTrue(sidebar.isAgentsCollapsed, "collapsed once, not back open")
        try click(header, inside: false)
        XCTAssertTrue(sidebar.isAgentsCollapsed, "a release off the header does nothing")
        try click(header)
        XCTAssertFalse(sidebar.isAgentsCollapsed)

        // A machine's header toggles the same way.
        let machine = try XCTUnwrap(all(MachineHeader.self).first)
        var toggles = 0
        machine.onToggle = { toggles += 1 }
        try click(machine, clickCount: 1)
        try click(machine, clickCount: 2)
        XCTAssertEqual(toggles, 1, "a machine's double-click is one toggle")
        try click(machine, inside: false)
        XCTAssertEqual(toggles, 1)
    }

    /// Collapsing the panel never leaves the keyboard's cursor on a row it hid: the cursor goes to the
    /// header, so Return toggles the panel rather than opening an agent the user can't see.
    func testCollapseMovesTheCursorOffAHiddenRow() throws {
        update(mixed)
        var opened: [PaneID] = []
        sidebar.onOpenAgent = { opened.append($1) }
        sidebar.takeKeyboard()
        try press(125)  // ↓ Workspace 2
        try press(125)  // ↓ the header
        try press(125)  // ↓ the first agent
        XCTAssertEqual(sidebar.cursor, .agent("local", 5))
        XCTAssertTrue(sidebar.agentRows[0].showsCursor)

        try click(sidebar.agentsHeader)
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        XCTAssertEqual(sidebar.cursor, .agentsHeader, "the cursor moves up to the header")
        XCTAssertTrue(sidebar.agentsHeader.showsCursor)
        XCTAssertFalse(sidebar.agentRows.contains { $0.showsCursor }, "no hidden row shows the ring")

        try press(36)   // Return
        XCTAssertFalse(sidebar.isAgentsCollapsed, "Return on the header toggles the panel")
        XCTAssertTrue(opened.isEmpty, "and opens no agent")

        // VoiceOver's press moves it too.
        try press(124)  // → onto the first agent
        XCTAssertEqual(sidebar.cursor, .agent("local", 5))
        XCTAssertTrue(sidebar.agentsHeader.accessibilityPerformPress())
        XCTAssertEqual(sidebar.cursor, .agentsHeader)
    }

    func testCollapsedShowsTheNeedsYouCountInAmberAndStaysCollapsed() {
        update(mixed)
        sidebar.setAgentsCollapsed(true, animated: false)
        let header = sidebar.agentsHeader!
        XCTAssertFalse(header.needsYouChip.isHidden)
        XCTAssertEqual(header.needsYouChip.value, AgentMarkCount(mark: .needsYou, count: 2))
        XCTAssertEqual(header.needsYouChip.value.mark.color, Theme.caution, "amber")
        XCTAssertEqual(header.count.stringValue, "5", "every agent the panel lists")
        XCTAssertFalse(header.count.isHidden)

        // Another needs the user: the count follows, and the panel stays collapsed.
        update(mixed + [waiting(9, since: 50)])
        XCTAssertEqual(header.needsYouChip.value.count, 3)
        XCTAssertEqual(header.count.stringValue, "6")
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        XCTAssertEqual(panel.frame.height, AgentsPanelHeader.height, accuracy: 0.5)
        XCTAssertFalse(sidebar.footer.overviewBadge.isHidden, "the Overview button says so too")
        XCTAssertEqual(header.accessibilityLabel(), "Agents, 3 need you, 1 done, 2 working")

        // None need the user: no chip.
        update([done(2)])
        XCTAssertTrue(header.needsYouChip.isHidden)
        XCTAssertEqual(header.count.stringValue, "1")
        XCTAssertEqual(header.accessibilityLabel(), "Agents, 1 done")
    }

    // MARK: Empty state and scrolling

    func testEmptyStateStaysFixedInPlaceWithContextualMascot() {
        update([])
        XCTAssertTrue(all(SectionHeader.self).isEmpty)
        XCTAssertFalse(sidebar.agentsEmptyState.isHidden)
        XCTAssertFalse(sidebar.agentsEmptyLine.isHidden)
        XCTAssertEqual(sidebar.agentsEmptyLine.stringValue, "Nothing needs you")
        XCTAssertEqual(sidebar.agentsEmptyState.mood, .snoozing)
        XCTAssertEqual(sidebar.agentsEmptyState.subtitleLabel.stringValue, "All quiet on the loom · agents are snoozing")
        XCTAssertEqual(panel.frame.height, third(700), accuracy: 0.5, "stays at default height instead of collapsing when empty")
        XCTAssertTrue(divider.isEnabled, "divider stays draggable even when empty")
        XCTAssertTrue(sidebar.agentsHeader.count.isHidden)
        XCTAssertTrue(sidebar.agentsHeader.needsYouChip.isHidden)
        XCTAssertEqual(sidebar.agentsHeader.accessibilityLabel(), "Agents")
        let emptyFrame = sidebar.agentsEmptyState.convert(sidebar.agentsEmptyState.bounds, to: panel)
        XCTAssertTrue(panel.bounds.contains(emptyFrame), "inside the panel")

        // Agents come, with a chosen height; they go, and the panel stays fixed at 300 without jumping.
        update(mixed)
        sidebar.setAgentsHeight(pointerY: sidebar.footer.frame.maxY + 300 + SidebarView.agentsDividerHeight / 2)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, 300, accuracy: 0.5)
        update([])
        XCTAssertEqual(panel.frame.height, 300, accuracy: 0.5, "never collapses down when emptying")
        XCTAssertFalse(sidebar.agentsEmptyState.isHidden)
        XCTAssertTrue(divider.isEnabled)
        update(mixed)
        XCTAssertEqual(panel.frame.height, 300, accuracy: 0.5, "never jumps when rows return")
        XCTAssertTrue(sidebar.agentsEmptyState.isHidden)
        XCTAssertTrue(sidebar.agentsEmptyLine.isHidden)

        // Explicit collapse still collapses to the header alone and hides the empty state.
        sidebar.setAgentsCollapsed(true, animated: false)
        update([])
        XCTAssertEqual(panel.frame.height, AgentsPanelHeader.height, accuracy: 0.5)
        XCTAssertTrue(sidebar.agentsEmptyState.isHidden)
        XCTAssertTrue(sidebar.agentsEmptyLine.isHidden)
        XCTAssertFalse(divider.isEnabled)
    }

    func testManyAgentsScrollInsideThePanel() throws {
        update([waiting(1)])
        let height = panel.frame.height, topFrame = top.frame
        update((1...30).map { waiting(PaneID($0), since: Double($0)) })
        XCTAssertEqual(sidebar.agentRows.count, 30)
        XCTAssertEqual(panel.frame.height, height, accuracy: 0.5, "the panel keeps its height")
        XCTAssertEqual(top.frame, topFrame, "and the Workspaces theirs")
        let document = try XCTUnwrap(sidebar.agentsScroll.documentView)
        XCTAssertGreaterThan(document.frame.height, sidebar.agentsScroll.contentView.bounds.height, "the rows scroll inside it")
    }

    func testManyWorkspacesScrollInsideTheTop() throws {
        update([waiting(1)], groups(Array(1...40)))
        XCTAssertEqual(panel.frame.height, third(700), accuracy: 0.5, "the panel keeps its height")
        let document = try XCTUnwrap(top.documentView)
        XCTAssertGreaterThan(document.frame.height, top.contentView.bounds.height, "the Workspaces scroll in the top part")
    }

    // MARK: Keyboard and VoiceOver

    func testArrowOrderIsWorkspacesThenAgents() {
        update(mixed)
        XCTAssertEqual(sidebar.order, [.workspace("local", 1), .workspace("local", 2), .agentsHeader,
                                       .agent("local", 5), .agent("local", 3), .agent("local", 2),
                                       .agent("local", 1), .agent("local", 6)],
                       "on-screen order: the Workspaces, the panel's header, then Needs you, Done and Working")
        update([])
        XCTAssertEqual(sidebar.order, [.workspace("local", 1), .workspace("local", 2), .agentsHeader], "the header is always there")
        let y = { (view: NSView) in view.convert(NSPoint.zero, to: nil).y }
        let rows = sidebar.agentRows
        XCTAssertTrue(zip(rows, rows.dropFirst()).allSatisfy { y($0) > y($1) }, "top to bottom")
        let lastWorkspace = all(WorkspaceRow.self).map { y($0) }.min()!
        XCTAssertTrue(rows.allSatisfy { y($0) < lastWorkspace })
    }

    func testSegmentedFilterTabsFilterAndAutoReset() {
        update(mixed)
        let header = sidebar.agentsHeader!
        XCTAssertFalse(header.filterTrack.isHidden)
        XCTAssertEqual(sidebar.agentFilter, .all)
        XCTAssertEqual(sidebar.agentRows.count, 5)
        XCTAssertEqual(header.filterSegments[.all]?.label.stringValue, "All 5")
        XCTAssertEqual(header.filterSegments[.needsYou]?.label.stringValue, "2")
        XCTAssertEqual(header.filterSegments[.done]?.label.stringValue, "1")
        XCTAssertEqual(header.filterSegments[.working]?.label.stringValue, "2")

        sidebar.setAgentFilter(.done)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.agentRows.count, 1)
        XCTAssertEqual(sidebar.agentRows[0].mark.mark, .done)
        XCTAssertEqual(header.filterSegments[.done]?.isActive, true)

        sidebar.setAgentFilter(.working)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.agentRows.count, 2)
        XCTAssertTrue(sidebar.agentRows.allSatisfy { $0.mark.mark == .working })

        // When Done/Working empties, the filter resets back to All so the panel never goes blank.
        update([waiting(3), done(2)])
        XCTAssertEqual(sidebar.agentFilter, .all)
        XCTAssertEqual(sidebar.agentRows.count, 2)
        XCTAssertEqual(header.filterSegments[.working]?.isHidden, true)

        // Needs you stays sticky even when nothing needs you, keeping panel height fixed and showing
        // the humming empty state until something needs you.
        let panelHeightBeforeEmpty = panel.frame.height
        sidebar.setAgentFilter(.needsYou)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.agentRows.count, 1)
        update([done(2), working(4)])
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.agentFilter, .needsYou, "Needs you stays selected even at 0")
        XCTAssertEqual(sidebar.agentRows.count, 0)
        XCTAssertEqual(panel.frame.height, panelHeightBeforeEmpty, accuracy: 0.5, "panel height stays fixed on empty Needs you")
        XCTAssertFalse(header.filterTrack.isHidden)
        XCTAssertEqual(header.filterSegments[.needsYou]?.isHidden, false)
        XCTAssertEqual(header.filterSegments[.needsYou]?.label.stringValue, "0")
        XCTAssertFalse(sidebar.agentsEmptyLine.isHidden)
        XCTAssertEqual(sidebar.agentsEmptyState.mood, .humming(working: 1, done: 1))
        XCTAssertEqual(sidebar.agentsEmptyState.subtitleLabel.stringValue, "1 working quietly · 1 done")
        // Once something needs you again, it appears immediately under the pinned Needs you tab.
        update([waiting(7), working(4)])
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.agentFilter, .needsYou)
        XCTAssertEqual(sidebar.agentRows.count, 1)
        XCTAssertEqual(panel.frame.height, panelHeightBeforeEmpty, accuracy: 0.5, "panel height stays fixed when row arrives")
        XCTAssertTrue(sidebar.agentsEmptyLine.isHidden)
    }

    func testArrowIntoACollapsedPanelExpandsIt() throws {
        let agents = (1...30).map { waiting(PaneID($0), since: Double($0)) }
        update(agents)
        sidebar.setAgentsCollapsed(true, animated: false)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.takeKeyboard()
        XCTAssertEqual(sidebar.cursor, .workspace("local", 1))
        XCTAssertTrue(sidebar.isAgentsCollapsed, "a Workspace's cursor leaves it collapsed")
        try press(125)
        XCTAssertEqual(sidebar.cursor, .workspace("local", 2))
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        try press(125)  // ↓ from the last Workspace onto the panel's header
        XCTAssertEqual(sidebar.cursor, .agentsHeader)
        XCTAssertTrue(sidebar.isAgentsCollapsed, "the header's cursor leaves it collapsed")
        XCTAssertTrue(sidebar.agentsHeader.showsCursor)
        try press(125)  // ↓ into the panel
        XCTAssertEqual(sidebar.cursor, .agent("local", 1))
        XCTAssertFalse(sidebar.isAgentsCollapsed, "the panel opens")
        XCTAssertFalse(sidebar.agentsHeader.showsCursor)
        XCTAssertFalse(sidebar.agentsScroll.isHidden)
        let rows = sidebar.agentRows
        XCTAssertTrue(rows[0].showsCursor)
        XCTAssertTrue(showsInPanel(rows[0]), "the row shows")
        for _ in 1..<30 { try press(125) }
        XCTAssertEqual(sidebar.cursor, .agent("local", 30))
        XCTAssertTrue(showsInPanel(rows[29]), "the last row was scrolled into view")
        XCTAssertFalse(showsInPanel(rows[0]), "past the first")
    }

    /// On the header, as in an outline: ← collapses, → opens and then goes to the first row, Return and Space
    /// toggle. ← on an agent's row collapses the panel and leaves the cursor on the header.
    func testLeftRightOnTheHeader() throws {
        update(mixed)
        sidebar.takeKeyboard()
        let header = sidebar.agentsHeader!
        try press(125)  // ↓ Workspace 2
        XCTAssertFalse(header.showsCursor)
        XCTAssertTrue(header.cursorRing.isHidden)
        try press(125)  // ↓ the header
        XCTAssertEqual(sidebar.cursor, .agentsHeader)
        XCTAssertTrue(header.showsCursor, "the header's ring follows the cursor")
        XCTAssertFalse(header.cursorRing.isHidden)
        XCTAssertEqual(header.cursorRing.layer?.borderWidth, 1.5)
        XCTAssertFalse(sidebar.isAgentsCollapsed)

        try press(123)  // ← collapses
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        XCTAssertEqual(sidebar.cursor, .agentsHeader)
        try press(123)  // ← again: still collapsed
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        try press(124)  // → opens
        XCTAssertFalse(sidebar.isAgentsCollapsed)
        XCTAssertEqual(sidebar.cursor, .agentsHeader, "opening leaves the cursor on the header")
        try press(124)  // → again: the first agent's row
        XCTAssertEqual(sidebar.cursor, .agent("local", 5))
        XCTAssertTrue(sidebar.agentRows[0].showsCursor)
        XCTAssertFalse(header.showsCursor)

        try press(123)  // ← on an agent's row
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        XCTAssertEqual(sidebar.cursor, .agentsHeader)
        XCTAssertTrue(header.showsCursor)

        var opened: [PaneID] = []
        sidebar.onOpenAgent = { opened.append($1) }
        try press(36)   // Return toggles
        XCTAssertFalse(sidebar.isAgentsCollapsed)
        try press(76)   // keypad Enter too
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        try press(49)   // Space toggles
        XCTAssertFalse(sidebar.isAgentsCollapsed)
        try press(49)
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        XCTAssertTrue(opened.isEmpty)

        try press(126)  // ↑ back to Workspace 2: the ring leaves the header
        XCTAssertEqual(sidebar.cursor, .workspace("local", 2))
        XCTAssertFalse(header.showsCursor)
        XCTAssertTrue(sidebar.isAgentsCollapsed)
    }

    func testTakeKeyboardStartsOnTheSelectedWorkspace() {
        update(mixed, groups([1, 2, 3], selected: 2))
        sidebar.setAgentsCollapsed(true, animated: false)
        sidebar.takeKeyboard()
        XCTAssertEqual(sidebar.cursor, .workspace("local", 2), "the selected Workspace, not the panel")
        XCTAssertTrue(sidebar.isAgentsCollapsed)
    }

    func testVoiceOverOrderAndLabels() throws {
        update(mixed)
        // The sidebar's elements, top to bottom: the Workspaces list, the divider, the panel, the footer.
        let parts: [(String, NSView)] = [("top", top), ("divider", divider), ("panel", panel), ("footer", sidebar.footer!)]
        var owners: [String] = []
        for child in sidebar.accessibilityChildren() ?? [] {
            // A button's element is its cell.
            guard let view = (child as? NSView) ?? (child as? NSCell)?.controlView, let part = parts.first(where: { view === $0.1 || view.isDescendant(of: $0.1) }) else { continue }
            if owners.last != part.0 { owners.append(part.0) }
        }
        XCTAssertEqual(owners, ["top", "divider", "panel", "footer"])

        let header = sidebar.agentsHeader!
        XCTAssertEqual(header.accessibilityRole(), .disclosureTriangle)
        XCTAssertEqual(header.accessibilityLabel(), "Agents, 2 need you, 1 done, 2 working")
        XCTAssertEqual(header.accessibilityValue() as? String, "expanded")
        XCTAssertEqual(divider.accessibilityRole(), .splitter)
        XCTAssertEqual(divider.accessibilityLabel(), "Agents panel height")
        XCTAssertTrue(divider.isAccessibilityEnabled())
        XCTAssertTrue(accessibilityViews().contains { $0 is AgentRow }, "open: the rows are in the tree")

        // VoiceOver's increment makes the panel a row taller, and saves it.
        let before = panel.frame.height
        XCTAssertTrue(divider.accessibilityPerformIncrement())
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, (before + AgentRow.height).rounded(), accuracy: 0.5)
        XCTAssertEqual(UserDefaults.standard.double(forKey: SidebarView.agentsHeightKey), Double(panel.frame.height), accuracy: 0.5)

        // Collapsed: its rows leave the tree; its header says so, and a press opens it.
        XCTAssertTrue(header.accessibilityPerformPress())
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertTrue(sidebar.isAgentsCollapsed)
        XCTAssertEqual(header.accessibilityValue() as? String, "collapsed")
        XCTAssertFalse(accessibilityViews().contains { $0 is AgentRow }, "collapsed rows aren't in the tree")
        XCTAssertFalse(divider.isAccessibilityEnabled())
        XCTAssertTrue(header.accessibilityPerformPress())
        XCTAssertFalse(sidebar.isAgentsCollapsed)

        // The Overview over the window still hides all of it.
        sidebar.isCoveredForAccessibility = true
        XCTAssertEqual(sidebar.accessibilityChildren()?.count, 0)
        XCTAssertFalse(accessibilityViews().contains { $0 === header || $0 is AgentRow })
        sidebar.isCoveredForAccessibility = false
    }

    func testScaleAndAppearance() {
        let savedScale = UIScale.factor
        defer { UIScale.factor = savedScale }
        make(appearance: NSAppearance(named: .darkAqua))
        update(mixed)
        UIScale.factor = 1.25
        sidebar.applyScale()
        update(mixed)
        XCTAssertTrue(sidebar.agentsHeader.effectiveAppearance.isDark)
        XCTAssertEqual(SidebarView.agentsTopMinimum, 150)
        XCTAssertEqual(SidebarView.agentsPanelMinimum, (28 + 4 + 42 + 6) * 1.25)
        XCTAssertEqual(AgentsPanelHeader.height, 28 * 1.25)
        XCTAssertEqual(sidebar.agentsHeader.frame.height, 28 * 1.25, accuracy: 0.5)
        XCTAssertEqual(divider.frame.height, 9 * 1.25, accuracy: 0.5)
        XCTAssertEqual(sidebar.agentsHeader.title.font?.pointSize ?? 0, 10.5 * 1.25, accuracy: 0.01)
        XCTAssertEqual(panel.frame.height, third(700), accuracy: 0.5, "the default third at this zoom")
        sidebar.setAgentsHeight(pointerY: -500)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, SidebarView.agentsPanelMinimum.rounded(), accuracy: 0.5)
        sidebar.setAgentsHeight(pointerY: 10_000)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(top.frame.height, SidebarView.agentsTopMinimum, accuracy: 1)
        sidebar.setAgentsCollapsed(true, animated: false)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.height, 28 * 1.25, accuracy: 0.5)
    }

    // MARK: Auto Layout and review images

    /// Every required constraint holds in a short window, in each state: with a conflict AppKit would break
    /// one, and a frame here would show it. (The log itself: run this filtered with `OS_ACTIVITY_DT_MODE=YES`
    /// and count "Conflicting constraints detected", which must be 0.)
    func testNoConstraintConflictsAtSmallHeights() {
        for height in [120, 200, 320] as [CGFloat] {
            for state in ["open", "collapsed", "empty"] {
                UserDefaults.standard.removeObject(forKey: SidebarView.agentsCollapsedKey)
                make(height: height)
                update(state == "empty" ? [] : mixed)
                if state == "collapsed" { sidebar.setAgentsCollapsed(true, animated: false) }
                sidebar.layoutSubtreeIfNeeded()
                let what = "\(state) at \(Int(height)) pt"
                let footer = sidebar.footer.frame
                XCTAssertEqual(footer.minY, 0, what)
                XCTAssertEqual(footer.height, SidebarFooter.height, accuracy: 0.5, what)
                XCTAssertEqual(panel.frame.minY, footer.maxY, accuracy: 0.5, what)
                XCTAssertEqual(divider.frame.minY, panel.frame.maxY, accuracy: 0.5, what)
                XCTAssertEqual(top.frame.minY, divider.frame.maxY, accuracy: 0.5, what)
                XCTAssertEqual(top.frame.maxY, height - SidebarView.topInset, accuracy: 0.5, what)
                XCTAssertEqual(divider.frame.height, SidebarView.agentsDividerHeight, accuracy: 0.5, what)
                XCTAssertEqual(sidebar.agentsHeader.frame.height, AgentsPanelHeader.height, accuracy: 0.5, what)
                XCTAssertGreaterThanOrEqual(sidebar.agentsScroll.frame.height, -0.5, what)
                XCTAssertGreaterThanOrEqual(top.frame.height, -0.5, what)
            }
        }
    }

    /// The sidebar with its Agents panel, light and dark: by default, collapsed with agents that need the user,
    /// dragged tall and short, empty, in a small window, and with the keyboard's cursor on the panel's header.
    /// Runs only with CLOTHO_SNAPSHOT_DIR set.
    func testSnapshotsForReview() throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        let savedAppearance = NSApp.appearance
        defer {
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
        }
        let states = ["default", "collapsed-needsyou", "tall", "short", "empty", "small-window", "header-cursor"]
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            Theme.followAppAppearance()
            for state in states {
                for key in [SidebarView.agentsHeightKey, SidebarView.agentsCollapsedKey] { UserDefaults.standard.removeObject(forKey: key) }
                make(height: state == "small-window" ? 360 : 700, appearance: NSApp.appearance)
                let marks: [WorkspaceID: AgentMarkCount] = [1: AgentMarkCount(mark: .needsYou, count: 2), 3: AgentMarkCount(mark: .working, count: 2)]
                var groups = self.groups([1, 2, 3], macbook: true)
                groups[0] = SidebarGroup(key: "local", title: "devbox", status: (nil, nil), workspaces: groups[0].workspaces, selected: 1,
                                         isConnected: true, isLocal: true, marks: marks)
                update(state == "empty" ? [] : mixed, groups)
                switch state {
                case "collapsed-needsyou": sidebar.setAgentsCollapsed(true, animated: false)
                case "tall": sidebar.setAgentsHeight(pointerY: 10_000)
                case "short": sidebar.setAgentsHeight(pointerY: -500)
                case "header-cursor":
                    // The keyboard in the sidebar, its cursor walked down to the panel's header.
                    sidebar.takeKeyboard()
                    for _ in 0..<10 where sidebar.cursor != .agentsHeader { try press(125) }
                    XCTAssertTrue(sidebar.agentsHeader.showsCursor)
                default: break
                }
                sidebar.layoutSubtreeIfNeeded()
                guard let rep = sidebar.bitmapImageRepForCachingDisplay(in: sidebar.bounds) else { return XCTFail("no image") }
                sidebar.cacheDisplay(in: sidebar.bounds, to: rep)
                let file = "\(folder)/sidebar-agents-\(state)-\(name).png"
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            }
        }
    }
}
