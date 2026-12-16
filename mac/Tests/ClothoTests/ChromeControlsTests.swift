import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// The sidebar's bottom bar (Machines, Settings, light or dark), the pane's hover ×, and the empty
/// workspace's New Tab.
@MainActor
final class ChromeControlsTests: XCTestCase {
    override func setUp() {
        _ = NSApplication.shared
        UserDefaults.standard.removeObject(forKey: Theme.Mode.defaultsKey)
    }

    override func tearDown() { UserDefaults.standard.removeObject(forKey: Theme.Mode.defaultsKey) }

    func testBottomBarButtons() throws {
        let footer = SidebarFooter(frame: NSRect(x: 0, y: 0, width: 220, height: SidebarFooter.height))
        var machines = 0, settings = 0
        var chosen: [Theme.Mode] = []
        footer.onMachines = { machines += 1 }
        footer.onSettings = { settings += 1 }
        footer.onSetAppearance = { chosen.append($0) }
        footer.machinesButton.performClick(nil)
        footer.settingsButton.performClick(nil)
        XCTAssertEqual([machines, settings], [1, 1])
        XCTAssertEqual(footer.machinesButton.accessibilityLabel(), "Machines")
        XCTAssertNotNil(footer.machinesButton.toolTip)
        XCTAssertNotNil(footer.settingsButton.toolTip)

        // A click flips what's shown; the menu offers all three, the current one checked.
        footer.appearance = NSAppearance(named: .darkAqua)
        footer.appearanceButton.performClick(nil)
        footer.appearance = NSAppearance(named: .aqua)
        footer.appearanceButton.performClick(nil)
        XCTAssertEqual(chosen, [.light, .dark])
        UserDefaults.standard.set("dark", forKey: Theme.Mode.defaultsKey)
        footer.updateAppearanceButton()
        let menu = try XCTUnwrap(footer.appearanceButton.menu)
        XCTAssertEqual(menu.items.map(\.title), ["Match System", "Light", "Dark"])
        XCTAssertEqual(menu.items.map(\.state), [.off, .off, .on])
        let system = menu.items[0]
        _ = (system.target as? NSObject)?.perform(system.action, with: system)
        XCTAssertEqual(chosen.last, .system, "the way back to the system's choice")
    }

    func testPaneCloseShowsOnHoverAndCloses() async throws {
        let backend = FakeBackend()
        let store = ModelStore(backend: backend)
        defer { store.stop() }
        try await store.start()
        let created = try await backend.createWorkspace(name: "One", spawn: SpawnOptions(command: ["/bin/sleep", "30"]))
        let deadline = Date().addingTimeInterval(5)
        while store.state.pane(created.pane) == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let host = PaneHostView(pane: try XCTUnwrap(store.state.pane(created.pane)), store: store, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        host.layoutSubtreeIfNeeded()
        let size = host.fittedSize()

        host.setCornerHover(true)
        XCTAssertNil(host.closeButton, "no × without a close action")
        var closed = 0
        host.onClose = { closed += 1 }
        XCTAssertTrue(host.closeCorner.maxX == host.bounds.maxX && host.closeCorner.minY == 0, "the top-right corner (flipped)")
        host.setCornerHover(true)
        host.layoutSubtreeIfNeeded()
        let close = try XCTUnwrap(host.closeButton)
        XCTAssertTrue(host.closeCorner.contains(close.frame), "inside the corner it shows for")
        XCTAssertEqual(host.bounds.maxX - close.frame.maxX, PaneHostView.closeMargin, accuracy: 0.5, "a margin from the host's right edge")
        XCTAssertTrue(host.header.frame.contains(close.frame), "inside the header")
        XCTAssertEqual(close.frame.midY, host.header.frame.midY, accuracy: 0.5, "centred in it")
        XCTAssertEqual(host.fittedSize(), size, "it takes no rows")
        close.button.performClick(nil)
        XCTAssertEqual(closed, 1)
        host.setCornerHover(false)
        XCTAssertNil(host.closeButton)
    }

    /// A pane another client sized (an iPhone's 40 columns) leaves the terminal far narrower than the
    /// host. The × still sits in the host's top-right corner, where the pointer hovers, not at the
    /// terminal's right edge mid-pane; and it stays there as the host resizes.
    func testPaneCloseStaysInTheHostCornerWhenTheTerminalIsNarrower() async throws {
        let backend = FakeBackend()
        let store = ModelStore(backend: backend)
        defer { store.stop() }
        try await store.start()
        let created = try await backend.createWorkspace(name: "One", spawn: SpawnOptions(command: ["/bin/sleep", "30"]))
        let deadline = Date().addingTimeInterval(5)
        while store.state.pane(created.pane) == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        var pane = try XCTUnwrap(store.state.pane(created.pane))
        pane.cols = 40
        pane.rows = 12
        let host = PaneHostView(pane: pane, store: store, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.onClose = {}
        for width: CGFloat in [1200, 900] {
            host.frame = NSRect(x: 0, y: 0, width: width, height: 700)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThan(host.terminal.frame.maxX, width / 2, "the terminal is much narrower than the host")
            host.setCornerHover(true)
            let close = try XCTUnwrap(host.closeButton)
            XCTAssertEqual(close.frame.maxX, width - PaneHostView.closeMargin, accuracy: 0.5, "at the host's right edge, not the terminal's")
            XCTAssertTrue(host.header.frame.contains(close.frame), "inside the header")
            XCTAssertGreaterThan(close.frame.minX, host.terminal.frame.maxX, "not mid-pane")
            XCTAssertTrue(host.closeCorner.contains(close.frame), "inside the corner it shows for")
        }
    }

    func testEmptyWorkspaceOffersNewTab() {
        let view = EmptyStateView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        var opened = 0
        view.show(symbol: "terminal", title: "Workspace 4", line: "This workspace has no tabs open.", action: "New Tab", shortcut: "⌘T") { opened += 1 }
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.isHidden)
        XCTAssertEqual(view.title.stringValue, "Workspace 4")
        // [ New Tab (⌘T) ]: the shortcut inside the button, in parentheses, dimmer.
        let title = view.button.attributedTitle
        XCTAssertEqual(title.string, "New Tab (⌘T)")
        let open = (title.string as NSString).range(of: "(").location
        XCTAssertEqual((title.attribute(.foregroundColor, at: open, effectiveRange: nil) as? NSColor)?.alphaComponent ?? 0, 0.6, accuracy: 0.01,
                       "the parentheses are dim too")
        XCTAssertEqual(view.shortcut, "⌘T")
        let label = title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let key = title.attribute(.foregroundColor, at: title.length - 1, effectiveRange: nil) as? NSColor
        XCTAssertEqual(label?.alphaComponent, 1)
        XCTAssertEqual(key?.alphaComponent ?? 0, 0.6, accuracy: 0.01)
        XCTAssertEqual(title.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, title.attribute(.font, at: title.length - 1, effectiveRange: nil) as? NSFont,
                       "the same text")
        XCTAssertEqual(view.button.accessibilityLabel(), "New Tab (⌘T)")
        XCTAssertGreaterThanOrEqual(view.button.frame.width, title.size().width + 30, "room for both")
        let frame = view.button.convert(view.button.bounds, to: view)
        XCTAssertEqual(frame.midY, view.bounds.midY, accuracy: 120, "near the middle")
        view.button.performClick(nil)
        XCTAssertEqual(opened, 1)
    }

    func testUnreachableMachineOffersReconnect() throws {
        UserDefaults.standard.removeObject(forKey: "CollapsedMachines")
        let sidebar = SidebarView(frame: NSRect(x: 0, y: 0, width: 240, height: 700))
        var asked: [MachineKey] = []
        sidebar.onReconnect = { asked.append($0) }
        func texts(_ text: String) -> [NSTextField] {
            func all(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? [] + view.subviews.flatMap(all) }
            return all(sidebar).filter { $0.stringValue == text }
        }
        func buttons() -> [NSButton] {
            func all(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? [] + view.subviews.flatMap(all) }
            return all(sidebar).filter { $0.title.trimmingCharacters(in: .whitespaces) == "Reconnect" }
        }
        let group = { (paused: String?) in
            SidebarGroup(key: "devbox", title: "devbox", status: paused == nil ? (nil, "Checking devbox…") : AppDelegate.pausedStatus("devbox"),
                         workspaces: [], selected: nil, isConnected: true, isLocal: false, retryPaused: paused)
        }
        sidebar.update(agents: [], groups: [group(nil)])
        XCTAssertTrue(buttons().isEmpty, "no button while it's still trying")
        sidebar.update(agents: [], groups: [group("Can't resolve devbox")])
        XCTAssertTrue(texts("New Workspace").isEmpty, "no New Workspace on a machine it can't reach")
        XCTAssertTrue(texts("devbox is unreachable, so its agents aren't shown").isEmpty, "the machine's own header says it")
        let status = try XCTUnwrap(texts("Can't reach devbox").first)
        XCTAssertEqual(status.textColor, Theme.dimText, "muted, not red")
        let button = try XCTUnwrap(buttons().first)
        XCTAssertEqual(AppDelegate.pausedStatus("devbox").1, "Can't reach devbox")
        XCTAssertTrue(button.toolTip?.contains("Can't resolve devbox") == true, "the reason, on hover")
        button.performClick(nil)
        XCTAssertEqual(asked, ["devbox"])
    }

    // MARK: The footer at the sidebar's minimum width

    /// A footer of `width` laid out at the current zoom (rescaled, as the app does when it zooms).
    private func layOut(_ footer: SidebarFooter, width: CGFloat) {
        footer.applyScale()
        footer.frame = NSRect(x: 0, y: 0, width: width, height: SidebarFooter.height)
        footer.layoutSubtreeIfNeeded()
    }

    /// The Overview count is a corner badge on the Overview icon, so it takes no width: at the sidebar's
    /// minimum width, at any zoom and with any count, the four buttons stay apart and the badge stays in the
    /// footer, on Overview and nothing else.
    func testFooterNothingOverlapsAtTheMinimumWidth() {
        let saved = UIScale.factor
        defer { UIScale.factor = saved }
        UIScale.factor = 1
        let footer = SidebarFooter(frame: NSRect(x: 0, y: 0, width: 220, height: SidebarFooter.height))
        for factor in [1, 1.25, 1.6] as [CGFloat] {
            UIScale.factor = factor
            let width = AppDelegate.sidebarMinimumWidth
            layOut(footer, width: width)
            for count in [0, 1, 12, 128] {
                footer.setUrgentCount(count)
                footer.layoutSubtreeIfNeeded()
                let what = "at \(Int(factor * 100)) %, \(Int(width)) pt, count \(count)"
                let buttons: [(String, NSButton)] = [("machines", footer.machinesButton), ("settings", footer.settingsButton),
                                                     ("appearance", footer.appearanceButton), ("overview", footer.overviewButton)]
                let frames = buttons.map { ($0.0, $0.1.convert($0.1.bounds, to: footer)) }
                for (index, (name, frame)) in frames.enumerated() {
                    XCTAssertTrue(footer.bounds.contains(frame), "\(name) inside the footer, \(what)")
                    XCTAssertEqual(frame.width, s(24), accuracy: 1, "\(name) at its size (frames are on whole points), \(what)")
                    for (other, otherFrame) in frames[(index + 1)...] {
                        XCTAssertFalse(frame.intersects(otherFrame), "\(name) and \(other) apart, \(what)")
                    }
                }
                XCTAssertGreaterThanOrEqual(frames[3].1.minX - frames[2].1.maxX, s(6) - 1, "a gap before Overview, \(what)")
                XCTAssertEqual(footer.overviewBadge.isHidden, count == 0, what)
                guard count > 0 else { continue }
                XCTAssertEqual(footer.overviewBadge.stringValue, " \(count) ")
                // The frame is what shows (the layer's pill); constraints place the narrower alignment rect.
                let badge = footer.overviewBadge.frame
                XCTAssertTrue(footer.bounds.contains(badge), "the badge inside the footer, \(what): \(badge)")
                XCTAssertLessThanOrEqual(badge.maxX, footer.bounds.maxX - s(2) + 0.5, "clear of the edge, \(what)")
                XCTAssertGreaterThanOrEqual(footer.overviewBadge.alignmentRect(forFrame: badge).width, footer.overviewBadge.intrinsicContentSize.width - 0.01,
                                            "the whole count shows, \(what)")
                XCTAssertTrue(badge.intersects(frames[3].1), "on the Overview button, \(what)")
                for (name, frame) in frames.dropLast() {
                    XCTAssertFalse(badge.intersects(frame), "the badge clear of \(name), \(what)")
                }
                let index = { (view: NSView) in footer.subviews.firstIndex(of: view) ?? -1 }
                XCTAssertGreaterThan(index(footer.overviewBadge), index(footer.overviewButton), "drawn over the button")
                XCTAssertNil(footer.overviewBadge.hitTest(NSPoint(x: badge.midX, y: badge.midY)), "a click on it goes to Overview")
            }
        }
    }

    /// 150 pt at 100 %; at a larger zoom, at least what the footer needs.
    func testSidebarMinimumGrowsWithZoom() {
        let saved = UIScale.factor
        defer { UIScale.factor = saved }
        UIScale.factor = 1
        XCTAssertEqual(AppDelegate.sidebarMinimumWidth, 150)
        XCTAssertLessThanOrEqual(SidebarFooter.minimumWidth, 150, "the footer fits the old minimum at 100 %")
        UIScale.factor = 0.8
        XCTAssertEqual(AppDelegate.sidebarMinimumWidth, 150, "never narrower than 150")
        UIScale.factor = 1.6
        XCTAssertEqual(SidebarFooter.minimumWidth, 144 * 1.6, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(AppDelegate.sidebarMinimumWidth, SidebarFooter.minimumWidth)
        XCTAssertLessThan(AppDelegate.sidebarMinimumWidth, AppDelegate.sidebarMaximumWidth)
    }

    /// Zooming in widens a sidebar the user dragged to its minimum, shown or hidden, without saving that: zooming
    /// back out returns the user's own width.
    func testZoomRaisesTheSidebarToItsMinimumAndBack() async throws {
        let saved = ChangesFixture.prepare(features: "")
        let savedFactor = UIScale.factor, savedDefault = UserDefaults.standard.object(forKey: UIScale.defaultsKey)
        UserDefaults.standard.set(150.0, forKey: "SidebarWidth")
        UIScale.factor = 1
        let app = ChangesFixture.launch()
        defer {
            app.setUIScale(savedFactor)
            UserDefaults.standard.set(savedDefault, forKey: UIScale.defaultsKey)
            ChangesFixture.quit(app)
            ChangesFixture.restore(saved)
        }
        XCTAssertEqual(app.sidebarWidth.constant, 150)
        app.setUIScale(1.6)
        XCTAssertEqual(app.sidebarWidth.constant, SidebarFooter.minimumWidth, accuracy: 0.001, "wide enough for the footer")
        XCTAssertEqual(UserDefaults.standard.double(forKey: "SidebarWidth"), 150, "the user's width is kept")
        app.setUIScale(1)
        XCTAssertEqual(app.sidebarWidth.constant, 150, "back to the user's width")

        app.showOrHideSidebar(nil)
        XCTAssertTrue(app.isSidebarHidden)
        app.setUIScale(1.6)
        XCTAssertTrue(app.isSidebarHidden, "a hidden sidebar stays hidden")
        XCTAssertEqual(app.sidebarLeading.constant, -app.sidebarWidth.constant, "all of it out of view")
        app.showOrHideSidebar(nil)
        XCTAssertEqual(app.sidebarLeading.constant, 0)
        XCTAssertEqual(app.sidebarWidth.constant, SidebarFooter.minimumWidth, accuracy: 0.001)
    }

    /// The footer at 150 pt, light and dark, with a one-digit and a three-digit badge, and at 160 % zoom at
    /// its minimum. Runs only with CLOTHO_SNAPSHOT_DIR set.
    func testFooterSnapshotsForReview() throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        let savedAppearance = NSApp.appearance, savedFactor = UIScale.factor
        defer {
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
            UIScale.factor = savedFactor
        }
        UIScale.factor = 1
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            Theme.followAppAppearance()
            for (factor, counts) in [(1, [3, 128]), (1.6, [128])] as [(CGFloat, [Int])] {
                UIScale.factor = factor
                let width = AppDelegate.sidebarMinimumWidth
                let back = NSView(frame: NSRect(x: 0, y: 0, width: width, height: SidebarFooter.height))
                back.appearance = NSApp.appearance
                back.wantsLayer = true
                back.withAppearance { back.layer?.backgroundColor = Theme.sidebar.cgColor }
                let footer = SidebarFooter(frame: back.bounds)
                back.addSubview(footer)
                footer.viewDidChangeEffectiveAppearance()
                for count in counts {
                    footer.setUrgentCount(count)
                    back.layoutSubtreeIfNeeded()
                    guard let rep = back.bitmapImageRepForCachingDisplay(in: back.bounds) else { return XCTFail("no image") }
                    back.cacheDisplay(in: back.bounds, to: rep)
                    let file = "\(folder)/footer-\(Int(width))pt-\(Int((factor * 100).rounded()))pct-badge\(count)-\(name).png"
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
                }
                UIScale.factor = 1
            }
        }
    }
}
