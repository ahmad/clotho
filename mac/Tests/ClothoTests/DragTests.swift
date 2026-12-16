import AppKit
import ClothoKit
import XCTest
@testable import Clotho

/// Drag to reorder: where a drop lands in the tab bar and the sidebar, what's refused, and that the
/// bar keeps the pressed tab's view through a click so it can be dragged.
@MainActor
final class DragTests: XCTestCase {
    private var window: NSWindow!
    /// The Agents panel's height and collapsed state: the user's own, put back after each test.
    private static let dockKeys = ["AgentsDockHeight", "AgentsDockCollapsed"]
    private var savedDock: [String: Any] = [:]

    override func setUp() {
        _ = NSApplication.shared
        UserDefaults.standard.removeObject(forKey: "CollapsedMachines")
        savedDock = [:]
        for key in Self.dockKeys {
            savedDock[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }

    override func tearDown() {
        window.close()
        for key in Self.dockKeys {
            if let value = savedDock[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    func testPayloadRoundTripsAndInsertionIndex() {
        let payload = ChromeDrag.Payload(kind: .tab, machine: "devbox-key", id: 42, workspace: 7)
        XCTAssertEqual(ChromeDrag.Payload(encoded: payload.encoded), payload)
        XCTAssertNil(ChromeDrag.Payload(encoded: "nonsense"))
        XCTAssertEqual(ChromeDrag.insertionIndex(at: 5, middles: [10, 20, 30]), 0)
        XCTAssertEqual(ChromeDrag.insertionIndex(at: 25, middles: [10, 20, 30]), 2)
        XCTAssertEqual(ChromeDrag.insertionIndex(at: 99, middles: [10, 20, 30]), 3)
    }

    // MARK: Tab bar

    private func bar(_ ids: [TabID], selected: TabID) -> TabBarView {
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 1000, height: 40))
        window.contentView!.addSubview(bar)
        bar.machine = "local"
        bar.workspace = 1
        bar.update(tabs: ids.map { ($0, "tab \($0)", nil, false, nil, nil) }, selected: selected)
        bar.layoutSubtreeIfNeeded()
        return bar
    }

    private func point(_ bar: TabBarView, x: CGFloat) -> NSPoint { bar.convert(NSPoint(x: x, y: 20), to: nil) }

    func testTabDropPositions() throws {
        let bar = bar([10, 11, 12], selected: 10)
        let frames = try [10, 11, 12].map { try XCTUnwrap(bar.frameOfTab($0)) }
        let dragging = ChromeDrag.Payload(kind: .tab, machine: "local", id: 10, workspace: 1)
        // Past the last tab's middle: to the end (index 2 among the other two).
        let end = try XCTUnwrap(bar.tabDrop(dragging, at: point(bar, x: frames[2].maxX - 2)))
        XCTAssertEqual(end.index, 2)
        XCTAssertEqual(end.lineX, frames[2].maxX + s(2), accuracy: 1, "the line just after the last tab")
        // Between 11 and 12.
        XCTAssertEqual(bar.tabDrop(dragging, at: point(bar, x: frames[2].minX + 2))?.index, 1)
        // Over its own place: nothing.
        XCTAssertNil(bar.tabDrop(dragging, at: point(bar, x: frames[0].midX)))
        XCTAssertNil(bar.tabDrop(dragging, at: point(bar, x: frames[1].minX + 2)), "before 11 is where it is")
        // Another machine's or another workspace's tab: nothing.
        XCTAssertNil(bar.tabDrop(ChromeDrag.Payload(kind: .tab, machine: "devbox", id: 10, workspace: 1), at: point(bar, x: frames[2].maxX)))
        XCTAssertNil(bar.tabDrop(ChromeDrag.Payload(kind: .tab, machine: "local", id: 10, workspace: 2), at: point(bar, x: frames[2].maxX)))
        XCTAssertNil(bar.tabDrop(ChromeDrag.Payload(kind: .workspace, machine: "local", id: 1, workspace: 1), at: point(bar, x: frames[2].maxX)))
    }

    /// A click selects on mouse-down; the bar must keep that tab's view so a drag can start from it.
    func testSelectingKeepsTheTabViews() throws {
        let bar = bar([10, 11, 12], selected: 10)
        let before = bar.tabItems
        bar.update(tabs: [10, 11, 12].map { ($0, "tab \($0)", nil, false, nil, nil) }, selected: 11)
        let after = bar.tabItems
        XCTAssertEqual(before.map(ObjectIdentifier.init), after.map(ObjectIdentifier.init), "the same views")
        XCTAssertEqual(after.map(\.isSelected), [false, true, false])
        // A title change still rebuilds.
        bar.update(tabs: [10, 11, 12].map { ($0, "renamed \($0)", nil, false, nil, nil) }, selected: 11)
        let rebuilt = bar.tabItems
        XCTAssertEqual(rebuilt.map(\.label.stringValue), ["renamed 10", "renamed 11", "renamed 12"])
    }

    /// Without the daemon's `move`, nothing drags.
    func testNothingDragsWithoutTheFeature() throws {
        let bar = bar([10, 11], selected: 10)
        let item = try XCTUnwrap(bar.tabItems.first)
        bar.canDrag = { false }
        XCTAssertNil(item.dragPayload?())
        bar.canDrag = { true }
        XCTAssertEqual(item.dragPayload?(), ChromeDrag.Payload(kind: .tab, machine: "local", id: 10, workspace: 1))
    }

    // MARK: Sidebar

    private func sidebar(height: CGFloat = 800, local: [WorkspaceID] = [1, 2, 3], agents: [AgentEntry] = []) -> SidebarView {
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 240, height: height))
        window.contentView!.addSubview(sidebar)
        func group(_ key: String, _ title: String, _ ids: [WorkspaceID]) -> SidebarGroup {
            let workspaces = ids.map { Workspace(id: $0, name: "W\($0)", tabs: [Tab(id: TabID($0 * 10), activePane: PaneID($0 * 10), layout: .pane(PaneID($0 * 10)))]) }
            return SidebarGroup(key: key, title: title, status: (nil, nil), workspaces: workspaces, selected: ids.first,
                                isConnected: true, isLocal: key == "local")
        }
        sidebar.update(agents: agents, groups: [group("local", "This Mac", local), group("devbox", "devbox", [7, 8])])
        sidebar.layoutSubtreeIfNeeded()
        return sidebar
    }

    /// An agent on W1 that needs the user, so the Agents panel has a card.
    private func waiting(_ pane: PaneID) -> AgentEntry {
        let workspace = Workspace(id: 1, name: "W1", tabs: [Tab(id: 10, activePane: 10, layout: .pane(10))])
        return AgentEntry(machine: "local", machineName: "This Mac", pane: pane, workspace: workspace, tab: workspace.tabs[0],
                          paneTitle: "api", tabTitle: "api",
                          info: AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Allow Bash: cargo test",
                                          since: 1000, attention: true, needsUser: true),
                          canReply: true)
    }

    /// A sidebar whose Workspaces overflow the top part, with the Agents panel below them.
    private func crowdedSidebar() -> SidebarView {
        sidebar(height: 500, local: Array(1...30), agents: [waiting(10), waiting(11)])
    }

    /// The window rects of the sidebar and of what shows of its Workspaces list.
    private func windowRects(_ sidebar: SidebarView) -> (sidebar: NSRect, visible: NSRect) {
        let clip = sidebar.workspacesScroll.contentView
        return (sidebar.convert(sidebar.bounds, to: nil), clip.convert(clip.bounds, to: nil))
    }

    private func center(_ sidebar: SidebarView, _ machine: MachineKey, _ id: WorkspaceID, dy: CGFloat = 0) -> NSPoint {
        let row = sidebar.workspaceRows(of: machine).first { $0.id == id }!.row
        let frame = row.convert(row.bounds, to: nil)
        return NSPoint(x: frame.midX, y: frame.midY + dy)
    }

    func testWorkspaceReorder() throws {
        let sidebar = sidebar()
        let w1 = ChromeDrag.Payload(kind: .workspace, machine: "local", id: 1, workspace: 1)
        let rowHeight = sidebar.workspaceRows(of: "local")[0].row.frame.height
        // Below W3's middle (window y runs up): to the end.
        guard case .reorder("local", 1, 2, _, _, _)? = sidebar.drop(w1, at: center(sidebar, "local", 3, dy: -rowHeight / 3)) else {
            return XCTFail("W1 below W3 goes to the end")
        }
        // Between W2 and W3: index 1.
        guard case .reorder("local", 1, 1, _, _, _)? = sidebar.drop(w1, at: center(sidebar, "local", 3, dy: rowHeight / 3)) else {
            return XCTFail("W1 between W2 and W3")
        }
        // Over its own place, or over the other machine's rows: nothing.
        XCTAssertNil(sidebar.drop(w1, at: center(sidebar, "local", 1)))
        XCTAssertNil(sidebar.drop(w1, at: center(sidebar, "devbox", 8)), "workspaces stay on their machine")
    }

    func testTabOntoWorkspace() throws {
        let sidebar = sidebar()
        let tab = ChromeDrag.Payload(kind: .tab, machine: "local", id: 10, workspace: 1)
        guard case .moveTab("local", 10, 2, _)? = sidebar.drop(tab, at: center(sidebar, "local", 2)) else {
            return XCTFail("a tab onto another workspace of its machine")
        }
        XCTAssertNil(sidebar.drop(tab, at: center(sidebar, "local", 1)), "its own workspace")
        XCTAssertNil(sidebar.drop(tab, at: center(sidebar, "devbox", 7)), "another machine: no drop target")
    }

    /// The Agents panel, its divider and the footer sit below the Workspaces: never a drop there, even
    /// where a Workspace row runs on under them.
    func testNoDropOverTheAgentsPanel() throws {
        let sidebar = crowdedSidebar()
        let (whole, visible) = windowRects(sidebar)
        // Window y runs up: the panel is between the sidebar's bottom and the list's.
        XCTAssertGreaterThan(visible.minY, whole.minY + s(82), "the panel and the footer take the bottom")
        let card = try XCTUnwrap(sidebar.agentRows.first)
        let cardFrame = card.convert(card.bounds, to: nil)
        XCTAssertLessThan(cardFrame.midY, visible.minY, "the agent cards are below the Workspaces")
        let rows = sidebar.workspaceRows(of: "local").map { $0.row.convert($0.row.bounds, to: nil) }
        XCTAssertTrue(rows.contains { $0.minY < visible.minY - s(20) }, "the Workspaces overflow under the panel")

        let tab = ChromeDrag.Payload(kind: .tab, machine: "local", id: 10, workspace: 1)
        let workspace = ChromeDrag.Payload(kind: .workspace, machine: "local", id: 1, workspace: 1)
        var y = whole.minY + 1
        while y < visible.minY {
            let point = NSPoint(x: whole.midX, y: y)
            XCTAssertNil(sidebar.drop(tab, at: point), "a Tab at y \(y), below the list")
            XCTAssertNil(sidebar.drop(workspace, at: point), "a Workspace at y \(y), below the list")
            y += 3
        }
        XCTAssertNil(sidebar.drop(tab, at: NSPoint(x: cardFrame.midX, y: cardFrame.midY)), "onto an agent card")
        // The list itself still takes drops.
        guard case .moveTab("local", 10, 2, _)? = sidebar.drop(tab, at: center(sidebar, "local", 2)) else {
            return XCTFail("a Tab onto a Workspace in the list")
        }
    }

    /// A row scrolled down under the panel can't take a drop; one that shows still can, and a reorder
    /// still counts the rows scrolled out above.
    func testNoDropOnAScrolledOutRow() throws {
        let sidebar = crowdedSidebar()
        let scroll = try XCTUnwrap(sidebar.workspacesScroll)
        let clip = scroll.contentView
        // Scroll W6 to the top.
        let local = sidebar.workspaceRows(of: "local")
        let w6 = try XCTUnwrap(local.first { $0.id == 6 }).row
        let top = clip.convert(w6.bounds, from: w6)
        clip.scroll(to: NSPoint(x: 0, y: clip.isFlipped ? top.minY : top.maxY - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        sidebar.layoutSubtreeIfNeeded()
        let (whole, visible) = windowRects(sidebar)

        let frames = local.map { (id: $0.id, frame: $0.row.convert($0.row.bounds, to: nil)) }
        let tab = ChromeDrag.Payload(kind: .tab, machine: "local", id: 10, workspace: 1)
        // A row whose lower part (or all of it) is clipped under the panel, but still inside the sidebar.
        let hidden = try XCTUnwrap(frames.first { $0.id != 1 && $0.frame.minY < visible.minY - 2 && $0.frame.maxY > whole.minY + 2 },
                                   "a row runs on under the panel")
        let under = NSPoint(x: hidden.frame.midX,
                            y: (max(hidden.frame.minY, whole.minY) + min(hidden.frame.maxY, visible.minY)) / 2)
        XCTAssertTrue(hidden.frame.contains(under))
        XCTAssertNil(sidebar.drop(tab, at: under), "W\(hidden.id) is out of sight under the panel")

        // Rows that show in full.
        let shown = frames.filter { visible.contains($0.frame) }
        XCTAssertGreaterThanOrEqual(shown.count, 3)
        XCTAssertFalse(shown.contains { $0.id == 1 }, "W1 is scrolled out above")
        let target = shown[1]
        guard case .moveTab("local", 10, let to, _)? = sidebar.drop(tab, at: NSPoint(x: target.frame.midX, y: target.frame.midY)) else {
            return XCTFail("a Tab onto a Workspace that shows")
        }
        XCTAssertEqual(to, target.id)

        // The first row that shows, dropped just below the third's middle: it goes after the third,
        // counted among all of its machine's Workspaces.
        let moving = ChromeDrag.Payload(kind: .workspace, machine: "local", id: shown[0].id, workspace: shown[0].id)
        let third = shown[2]
        let expected = try XCTUnwrap(frames.firstIndex { $0.id == third.id })
        guard case .reorder("local", shown[0].id, let index, _, _, _)? =
                sidebar.drop(moving, at: NSPoint(x: third.frame.midX, y: third.frame.midY - third.frame.height / 3)) else {
            return XCTFail("a reorder within the rows that show")
        }
        XCTAssertEqual(index, expected)
    }

    /// Scrolls the list so the bottom `hidden` part (0...1) of `id`'s row is under the Agents divider.
    private func scroll(_ sidebar: SidebarView, hiding hidden: CGFloat, of id: WorkspaceID) throws {
        let scroll = try XCTUnwrap(sidebar.workspacesScroll)
        let clip = scroll.contentView
        let row = try XCTUnwrap(sidebar.workspaceRows(of: "local").first { $0.id == id }).row
        let inClip = clip.convert(row.bounds, from: row)
        let edge = clip.isFlipped ? inClip.maxY - hidden * inClip.height : inClip.minY + hidden * inClip.height
        clip.scroll(to: NSPoint(x: 0, y: clip.isFlipped ? edge - clip.bounds.height : edge))
        scroll.reflectScrolledClipView(clip)
        sidebar.layoutSubtreeIfNeeded()
    }

    /// A Tab over the half that shows of a row running on under the Agents divider: the highlight is
    /// only that half, and stops at the divider.
    func testDropHighlightStaysInsideTheList() throws {
        let sidebar = crowdedSidebar()
        try scroll(sidebar, hiding: 0.5, of: 12)
        let (_, visible) = windowRects(sidebar)
        let row = try XCTUnwrap(sidebar.workspaceRows(of: "local").first { $0.id == 12 }).row
        let frame = row.convert(row.bounds, to: nil)
        // Window y runs up: the row's bottom is below the list's.
        XCTAssertLessThan(frame.minY, visible.minY - 2, "W12 runs on under the divider")
        XCTAssertGreaterThan(frame.maxY, visible.minY + 2, "W12's top half shows")

        let tab = ChromeDrag.Payload(kind: .tab, machine: "local", id: 10, workspace: 1)
        let point = NSPoint(x: frame.midX, y: (visible.minY + frame.maxY) / 2)
        guard case .moveTab("local", 10, 12, let target)? = sidebar.drop(tab, at: point) else {
            return XCTFail("a Tab onto the half of W12 that shows")
        }
        // The sidebar sits at the window's origin, so its coordinates are the window's.
        XCTAssertTrue(visible.insetBy(dx: -0.5, dy: -0.5).contains(target), "\(target) inside the list \(visible)")
        XCTAssertLessThan(target.height, frame.height - 2, "only the part that shows")

        ChromeDrag.begin(tab)
        defer { ChromeDrag.end() }
        XCTAssertEqual(sidebar.draggingUpdated(FakeDrag(at: point)), .move)
        XCTAssertEqual(sidebar.dropTarget.target, 12)
        XCTAssertFalse(sidebar.dropTarget.isHidden)
        let divider = sidebar.agentsDivider.frame
        XCTAssertGreaterThanOrEqual(sidebar.dropTarget.frame.minY, divider.maxY - 0.5,
                                    "the highlight \(sidebar.dropTarget.frame) stops at the divider \(divider)")
    }

    /// The last of a machine's Workspaces with its bottom under the divider: a Workspace dropped after
    /// it gets its line at the list's edge, not over the divider.
    func testReorderLineStaysInsideTheList() throws {
        let sidebar = crowdedSidebar()
        try scroll(sidebar, hiding: 0.25, of: 30)
        let (_, visible) = windowRects(sidebar)
        let row = try XCTUnwrap(sidebar.workspaceRows(of: "local").last).row
        let frame = row.convert(row.bounds, to: nil)
        XCTAssertLessThan(frame.minY, visible.minY - 1, "W30's bottom is under the divider")
        XCTAssertGreaterThan(frame.midY, visible.minY + 1, "W30's middle shows")

        // W1 (scrolled out above), just below W30's middle: to the end.
        let w1 = ChromeDrag.Payload(kind: .workspace, machine: "local", id: 1, workspace: 1)
        let point = NSPoint(x: frame.midX, y: (visible.minY + frame.midY) / 2)
        guard case .reorder("local", 1, 29, let lineY, _, _)? = sidebar.drop(w1, at: point) else {
            return XCTFail("W1 after W30")
        }
        XCTAssertGreaterThanOrEqual(lineY - 1, visible.minY, "the line's bottom at y \(lineY - 1) is inside \(visible)")
        XCTAssertLessThanOrEqual(lineY + 1, visible.maxY)

        ChromeDrag.begin(w1)
        defer { ChromeDrag.end() }
        XCTAssertEqual(sidebar.draggingUpdated(FakeDrag(at: point)), .move)
        XCTAssertFalse(sidebar.dropLine.isHidden)
        XCTAssertGreaterThanOrEqual(sidebar.dropLine.frame.minY, sidebar.agentsDivider.frame.maxY,
                                    "the line \(sidebar.dropLine.frame) stays above the divider")
    }
}

/// Just enough of a drag for the sidebar's dragging callbacks: where it is. The payload comes from
/// `ChromeDrag.current`, so the pasteboard stays empty. (NSObject already answers the deprecated
/// `namesOfPromisedFilesDropped(atDestination:)`.)
private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingLocation: NSPoint
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("app.clotho.tests.drag"))

    init(at point: NSPoint) { draggingLocation = point }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
