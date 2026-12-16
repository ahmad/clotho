import AppKit
import XCTest
@testable import Clotho

/// The sidebar's show/hide button in the title row: at the sidebar's right edge when it's shown, right
/// after the window buttons when it's hidden (where the tabs make room for it), in line with the buttons,
/// and it toggles.
@MainActor
final class SidebarToggleTests: XCTestCase {
    func testTheToggleStaysVisibleAndInLineEitherWay() throws {
        _ = NSApplication.shared
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        let corner = WindowButtons(target: self, close: #selector(NSObject.description), minimize: #selector(NSObject.description),
                                   fullScreen: #selector(NSObject.description))
        let sidebar = NSView()
        var toggled = 0
        let toggle = AppDelegate.makeSidebarToggle { toggled += 1 }
        for view in [sidebar, corner] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        container.addSubview(toggle)
        let width = sidebar.widthAnchor.constraint(equalToConstant: 240)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: container.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            width,
            corner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            corner.topAnchor.constraint(equalTo: container.topAnchor),
            corner.widthAnchor.constraint(equalToConstant: WindowButtons.width),
            corner.heightAnchor.constraint(equalToConstant: TabBarView.height),
        ] + AppDelegate.sidebarToggleConstraints(toggle, corner: corner, sidebar: sidebar))

        // Shown: at the sidebar's right edge, clear of the window buttons, centred on their row.
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(toggle.frame.maxX, 240 - s(8), accuracy: 0.5)
        XCTAssertGreaterThan(toggle.frame.minX, corner.frame.maxX)
        XCTAssertEqual(toggle.frame.midY, corner.frame.midY, accuracy: 0.5)
        XCTAssertFalse(toggle.isHidden)
        XCTAssertEqual(toggle.toolTip, "Show/Hide Sidebar (⌘/)")

        // Hidden: still there, right after the window buttons, and left of where the tabs now start.
        width.constant = 0
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(toggle.frame.minX, corner.frame.maxX + s(4), accuracy: 0.5)
        XCTAssertLessThanOrEqual(toggle.frame.maxX, AppDelegate.hiddenTabBarInset - s(4), "the tabs make room for it")
        XCTAssertEqual(toggle.frame.midY, corner.frame.midY, accuracy: 0.5)
        XCTAssertGreaterThan(toggle.frame.width, 0)

        toggle.performClick(nil)
        XCTAssertEqual(toggled, 1, "it toggles")
    }

    /// The Workspaces list ends at the Agents panel's divider, and the panel sits on the footer. The panel
    /// has no View menu command of its own (its header collapses it).
    func testTheWorkspacesListEndsAtTheAgentsPanel() throws {
        _ = NSApplication.shared
        let keys = [SidebarView.agentsHeightKey, SidebarView.agentsCollapsedKey]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 240, height: 700))
        sidebar.layoutSubtreeIfNeeded()
        let divider = try XCTUnwrap(sidebar.agentsDivider), panel = try XCTUnwrap(sidebar.agentsPanel)
        XCTAssertEqual(sidebar.workspacesScroll.frame.minY, divider.frame.maxY, accuracy: 0.5, "the list reaches the divider")
        XCTAssertEqual(sidebar.workspacesScroll.frame.maxY, 700 - SidebarView.topInset, accuracy: 0.5)
        XCTAssertEqual(divider.frame.minY, panel.frame.maxY, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minY, sidebar.footer.frame.maxY, accuracy: 0.5, "the panel sits on the footer")
        func scrolls(_ view: NSView) -> [NSScrollView] { view.subviews.flatMap { ($0 as? NSScrollView).map { [$0] } ?? scrolls($0) } }
        let lists = scrolls(sidebar)
        XCTAssertEqual(lists.count, 2, "two scrolling lists")
        XCTAssertTrue(lists[0] === sidebar.workspacesScroll)
        XCTAssertTrue(lists[1] === sidebar.agentsScroll)
        let menu = AppDelegate.makeMainMenu()
        let titles = menu.items.compactMap(\.submenu).flatMap(\.items).map(\.title)
        XCTAssertFalse(titles.contains("Show Agents Panel"))
        XCTAssertTrue(titles.contains("Toggle Sidebar"), "the View menu's other commands are there")
    }
}
