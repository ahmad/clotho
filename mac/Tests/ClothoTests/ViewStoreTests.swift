import ClothoKit
import XCTest
@testable import Clotho

@MainActor
final class ViewStoreTests: XCTestCase {
    func testViewLayoutSplittingRemovingAndGeometry() {
        let g1 = ViewGroupID()
        let g2 = ViewGroupID()
        let g3 = ViewGroupID()

        var layout = ViewLayout.group(g1)
        layout = layout.splitting(g1, with: g2, direction: .right, ratio: 0.6)
        XCTAssertEqual(layout.groups, [g1, g2])

        layout = layout.splitting(g2, with: g3, direction: .down, ratio: 0.5)
        XCTAssertEqual(layout.groups, [g1, g2, g3])

        let rect = CGRect(x: 0, y: 0, width: 1001, height: 601)
        let frames = layout.frames(in: rect, divider: 1)
        XCTAssertEqual(frames.dividers.count, 2)
        XCTAssertEqual(frames.groups[g1]?.width ?? 0, 600, accuracy: 0.5)
        XCTAssertEqual(frames.groups[g2]?.width ?? 0, 400, accuracy: 0.5)
        XCTAssertEqual(frames.groups[g2]?.height ?? 0, 300, accuracy: 0.5)
        XCTAssertEqual(frames.groups[g3]?.height ?? 0, 300, accuracy: 0.5)

        // Removing g2 collapses its vertical split back to g3.
        let afterRemove = try! XCTUnwrap(layout.removing(g2))
        XCTAssertEqual(afterRemove.groups, [g1, g3])
        XCTAssertNil(afterRemove.removing(g1)?.removing(g3))
    }

    func testDropZone5WayHitTesting() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 200)
        XCTAssertEqual(ViewDropZone.zone(at: CGPoint(x: 200, y: 100), in: rect, isFlipped: true), .center)
        XCTAssertEqual(ViewDropZone.zone(at: CGPoint(x: 20, y: 100), in: rect, isFlipped: true), .left)
        XCTAssertEqual(ViewDropZone.zone(at: CGPoint(x: 380, y: 100), in: rect, isFlipped: true), .right)
        XCTAssertEqual(ViewDropZone.zone(at: CGPoint(x: 200, y: 15), in: rect, isFlipped: true), .top)
        XCTAssertEqual(ViewDropZone.zone(at: CGPoint(x: 200, y: 185), in: rect, isFlipped: true), .bottom)
    }

    func testCrossMachineSplitsTabsPromotionPopOutAndPersistence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clotho-viewstore-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("views-layout.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ViewStore(storageURL: file)
        let (rootA, groupA, macTerm) = store.createRootView(with: .terminal(machine: "local", pane: 1), title: "Work")
        let linuxTerm = try XCTUnwrap(store.addView(.terminal(machine: "linux", pane: 10), title: "Dev Box", into: groupA))

        // Open an HTML preview right beside the terminal group.
        let (htmlView, previewGroup) = try XCTUnwrap(
            store.openBeside(.filePreview(machine: "linux", path: "/srv/app/mockup.html", line: nil), from: groupA, direction: .right)
        )
        XCTAssertEqual(store.roots[rootA]?.layout.groups, [groupA, previewGroup])
        XCTAssertEqual(store.machines(in: rootA), ["local", "linux"])
        XCTAssertEqual(store.viewCount(in: rootA), 3)

        // Opening a second file preview reuses the companion preview group as a tab (no endless tiny splits).
        let (mdView, previewGroup2) = try XCTUnwrap(
            store.openBeside(.filePreview(machine: "local", path: "/tmp/spec.md", line: nil), from: groupA, direction: .right)
        )
        XCTAssertEqual(previewGroup2, previewGroup)
        XCTAssertEqual(store.groups[previewGroup]?.views, [htmlView, mdView])
        XCTAssertEqual(store.groups[previewGroup]?.activeView, mdView)

        // Re-opening the same file with a line number focuses & updates it in place instead of duplicating.
        let (sameHTML, sameGroup) = try XCTUnwrap(
            store.openBeside(.filePreview(machine: "linux", path: "/srv/app/mockup.html", line: 42), from: groupA, direction: .right)
        )
        XCTAssertEqual(sameHTML, htmlView)
        XCTAssertEqual(sameGroup, previewGroup)
        XCTAssertEqual(store.views[htmlView]?.content, .filePreview(machine: "linux", path: "/srv/app/mockup.html", line: 42))

        // Dragging linuxTerm out into its own bottom split under previewGroup works across groups.
        store.splitWithView(linuxTerm, targetGroup: previewGroup, direction: .down)
        XCTAssertEqual(store.groups[groupA]?.views, [macTerm])
        let linuxGroup = try XCTUnwrap(store.groupContaining(linuxTerm))
        XCTAssertEqual(store.roots[rootA]?.layout.groups, [groupA, previewGroup, linuxGroup])

        // Promote previewGroup (both HTML + MD tabs!) to its own top-level Sidebar View.
        let promotedRoot = try XCTUnwrap(store.promoteGroupToSidebar(previewGroup, at: 0))
        XCTAssertEqual(store.sidebarOrder, [promotedRoot, rootA])
        XCTAssertEqual(store.groups[previewGroup]?.views, [htmlView, mdView])
        XCTAssertEqual(store.roots[rootA]?.layout.groups, [groupA, linuxGroup])

        // Pop out linuxTerm into its own peer window.
        let (popWin, popRoot) = try XCTUnwrap(store.popOutView(linuxTerm, frame: CGRect(x: 100, y: 100, width: 900, height: 600)))
        XCTAssertEqual(store.windows[popWin]?.activeRoot, popRoot)
        XCTAssertEqual(store.windows[popWin]?.sidebarVisible, false)
        XCTAssertEqual(store.roots[popRoot]?.pinnedToSidebar, false)
        XCTAssertEqual(store.roots[rootA]?.layout.groups, [groupA], "source split collapsed cleanly")

        // Persistence round-trip preserves everything identically.
        store.saveNow()
        let reloaded = ViewStore(storageURL: file)
        XCTAssertEqual(reloaded.snapshot(), store.snapshot())

        // Closing a popped-out window pins its root into the sidebar so live shells are never orphaned.
        reloaded.removeWindow(popWin)
        XCTAssertTrue(reloaded.sidebarOrder.contains(popRoot))
        XCTAssertEqual(reloaded.roots[popRoot]?.pinnedToSidebar, true)
    }

    func testReconcileHydratesDaemonWorkspacesAndPreservesCustomCrossMachinePlacement() throws {
        let store = ViewStore()

        let macState = ModelState(
            focus: Focus(workspace: 1, tab: 10, pane: 100),
            workspaces: [Workspace(id: 1, name: "Mac Work", tabs: [
                Tab(id: 10, title: "Shell", activePane: 100, layout: .pane(100)),
                Tab(id: 11, title: "Claude", activePane: 101, layout: .pane(101)),
            ])],
            panes: [Pane(id: 100, cols: 80, rows: 24), Pane(id: 101, cols: 80, rows: 24)]
        )
        let linuxState = ModelState(
            focus: Focus(workspace: 2, tab: 20, pane: 200),
            workspaces: [Workspace(id: 2, name: "Linux", tabs: [
                Tab(id: 20, title: "Codex", activePane: 200, layout: .pane(200)),
            ])],
            panes: [Pane(id: 200, cols: 80, rows: 24)]
        )

        store.reconcile(machine: "local", state: macState)
        store.reconcile(machine: "linux", state: linuxState)
        XCTAssertEqual(store.sidebarOrder.count, 2)

        // Move Linux pane 200 into a split next to Mac pane 100!
        let macEntry = try XCTUnwrap(store.view(forTerminal: PaneKey(machine: "local", pane: 100)))
        let linuxEntry = try XCTUnwrap(store.view(forTerminal: PaneKey(machine: "linux", pane: 200)))
        store.splitWithView(linuxEntry.view, targetGroup: macEntry.group, direction: .right)
        XCTAssertEqual(store.sidebarOrder.count, 1, "empty Linux root collapsed cleanly")
        XCTAssertEqual(store.machines(in: macEntry.root), ["local", "linux"])

        // Reconciling again MUST preserve the user's cross-machine split!
        store.reconcile(machine: "linux", state: linuxState)
        XCTAssertEqual(store.sidebarOrder.count, 1)
        XCTAssertEqual(store.view(forTerminal: PaneKey(machine: "linux", pane: 200))?.root, macEntry.root)

        // When pane 200 exits on the Linux daemon, reconcile removes it and collapses the split.
        let emptyLinux = ModelState(focus: Focus(workspace: nil, tab: nil, pane: nil), workspaces: [], panes: [])
        store.reconcile(machine: "linux", state: emptyLinux)
        XCTAssertNil(store.view(forTerminal: PaneKey(machine: "linux", pane: 200)))
        XCTAssertEqual(store.roots[macEntry.root]?.layout.groups.count, 1)
    }
}
