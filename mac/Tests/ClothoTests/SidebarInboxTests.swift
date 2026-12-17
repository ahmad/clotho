import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// The sidebar's inbox, in the Agents panel below the machines: the agents that need the user, the
/// finished ones and (closed unless opened) the working ones, each on one line. With no agent to show, the
/// panel is its header and one quiet line.
@MainActor
final class SidebarInboxTests: XCTestCase {
    private var window: NSWindow!
    private var sidebar: SidebarView!
    /// The user's own: put back after each test.
    private static let keys = [SidebarView.workingExpandedKey, "CollapsedMachines", SidebarView.agentsHeightKey, SidebarView.agentsCollapsedKey, SidebarView.agentsFilterKey]
    private var saved: [String: Any] = [:]

    override func setUp() {
        _ = NSApplication.shared
        saved = [:]
        for key in Self.keys {
            saved[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        make(width: 236)
    }

    override func tearDown() {
        Pointer.simulation = .off
        window.close()
        for key in Self.keys {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    private func make(width: CGFloat, appearance: NSAppearance? = nil) {
        window?.close()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let appearance { window.appearance = appearance }
        sidebar = SidebarView(frame: window.contentView!.bounds)
        window.contentView = sidebar
    }

    private func entry(_ pane: PaneID, _ state: AgentInfo.State, attention: Bool? = true, needsUser: Bool? = nil,
                       settling: Bool? = nil, muted: Bool? = nil, message: String? = nil, since: Double = 100,
                       requests: [PermissionRequest]? = nil, workspace: String = "clotho", tab: String = "alerts",
                       canMute: Bool = true) -> AgentEntry {
        var entry = AgentEntry(machine: "local", machineName: "devbox", pane: pane,
                               workspace: Workspace(id: 1, name: workspace, tabs: []), tab: nil, paneTitle: nil, tabTitle: tab,
                               info: AgentInfo(kind: "claude", state: state, source: "hook", message: message, since: since,
                                               attention: attention, muted: muted, requests: requests, needsUser: needsUser,
                                               settling: settling),
                               canReply: false)
        entry.canMute = canMute
        return entry
    }

    /// "clotho" (1) with three tabs, selected, and "docs" (2) with one.
    private func group(marks: [WorkspaceID: AgentMarkCount] = [:]) -> SidebarGroup {
        let tab = { (id: UInt64) in Tab(id: TabID(id), activePane: PaneID(id * 10), layout: .pane(PaneID(id * 10))) }
        return SidebarGroup(key: "local", title: "devbox", status: (nil, nil),
                            workspaces: [Workspace(id: 1, name: "clotho", tabs: [tab(10), tab(11), tab(12)]),
                                         Workspace(id: 2, name: "docs", tabs: [tab(20)])],
                            selected: 1, isConnected: true, isLocal: true, marks: marks)
    }

    private func update(_ agents: [AgentEntry], group: SidebarGroup? = nil) {
        sidebar.update(agents: agents, groups: [group ?? self.group()])
        sidebar.layoutSubtreeIfNeeded()
    }

    private func all<T: NSView>(_ type: T.Type) -> [T] {
        func find(_ view: NSView) -> [T] { view.subviews.flatMap { ($0 as? T).map { [$0] } ?? find($0) } }
        return find(sidebar).sorted { $0.convert(NSPoint.zero, to: nil).y > $1.convert(NSPoint.zero, to: nil).y }
    }

    private var headers: [String] { all(SectionHeader.self).map { [$0.title.stringValue, $0.count.isHidden ? nil : $0.count.stringValue].compactMap { $0 }.joined(separator: " ") } }
    private var agentRows: [AgentRow] { all(AgentRow.self) }
    /// The agents' items in `order`, top to bottom.
    private var agentItems: [SidebarView.Item] { sidebar.order.filter { if case .agent = $0 { return true } else { return false } } }

    /// One of each: two that need the user (a wait and a failure), one finished turn that asks, one plain
    /// finished turn, and two working.
    private var mixed: [AgentEntry] {
        [
            entry(1, .running, attention: nil, message: "Editing Sources/Model.swift", since: 400, workspace: "infra", tab: "deploy"),
            entry(2, .done, needsUser: false, message: "All 212 tests pass.", since: 300, workspace: "web", tab: "tests"),
            entry(3, .waiting, needsUser: true, since: 250, requests: [PermissionRequest(id: "r1", tool: "Bash", summary: "cargo test")]),
            entry(4, .error, needsUser: true, message: "The build failed.", since: 200, workspace: "api", tab: "build"),
            entry(5, .done, needsUser: true, message: "Should I push it?", since: 100, workspace: "api", tab: "fix"),
            entry(6, .starting, attention: nil, since: 500, workspace: "infra", tab: "plan"),
        ]
    }

    private func press(_ code: UInt16) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, characters: "",
                                                   charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        sidebar.keyDown(with: event)
    }

    private func click(_ view: NSView) throws {
        view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                              clickCount: 1, pressure: 1)))
    }

    // MARK: Sections

    func testNoAgentsNoInbox() {
        update([])
        XCTAssertTrue(headers.isEmpty, "no inbox titles and no Workspaces title")
        XCTAssertTrue(agentRows.isEmpty)
        XCTAssertTrue(all(DisclosureRow.self).isEmpty)
        XCTAssertFalse(sidebar.agentsEmptyLine.isHidden, "the panel's quiet line instead")
        XCTAssertEqual(sidebar.agentsEmptyLine.stringValue, "Nothing needs you")
        XCTAssertEqual(all(SidebarRow.self).map(\.label.stringValue), ["clotho", "docs"], "the workspace list as before")
        XCTAssertEqual(sidebar.order, [.workspace("local", 1), .workspace("local", 2), .agentsHeader],
                       "the Agents header stays a keyboard stop with no agents")
    }

    func testEachSectionOnlyWhenItHasRows() throws {
        let header = sidebar.agentsHeader!
        update([entry(1, .waiting, needsUser: true)])
        XCTAssertTrue(headers.isEmpty, "segmented filter bar replaces stacked section headers")
        XCTAssertFalse(header.filterTrack.isHidden)
        XCTAssertEqual(header.filterSegments[.all]?.label.stringValue, "All 1")
        XCTAssertEqual(header.filterSegments[.needsYou]?.isHidden, false)
        XCTAssertEqual(header.filterSegments[.done]?.isHidden, true)
        XCTAssertEqual(header.filterSegments[.working]?.isHidden, true)

        update([entry(1, .done, needsUser: false)])
        XCTAssertEqual(header.filterSegments[.needsYou]?.isHidden, false, "Needs you tab stays toggleable even at 0")
        XCTAssertEqual(header.filterSegments[.needsYou]?.label.stringValue, "0")
        XCTAssertEqual(header.filterSegments[.done]?.isHidden, false)
        XCTAssertEqual(header.filterSegments[.working]?.isHidden, true)

        update([entry(1, .running, attention: nil)])
        XCTAssertEqual(header.filterSegments[.needsYou]?.isHidden, false, "Needs you tab stays toggleable even at 0")
        XCTAssertEqual(header.filterSegments[.needsYou]?.label.stringValue, "0")
        XCTAssertEqual(header.filterSegments[.done]?.isHidden, true)
        XCTAssertEqual(header.filterSegments[.working]?.isHidden, false)
        XCTAssertEqual(agentRows.count, 1)

        update(mixed)
        XCTAssertEqual(header.filterSegments[.all]?.label.stringValue, "All 6")
        XCTAssertEqual(header.filterSegments[.needsYou]?.label.stringValue, "3")
        XCTAssertEqual(header.filterSegments[.done]?.label.stringValue, "1")
        XCTAssertEqual(header.filterSegments[.working]?.label.stringValue, "2")
        // The inbox is below the last machine's rows, in the Agents panel's own scroll view.
        let lastWorkspace = try XCTUnwrap(all(SidebarRow.self).last)
        let y = { (view: NSView) in view.convert(NSPoint.zero, to: nil).y }
        XCTAssertTrue(agentRows.allSatisfy { y($0) < y(lastWorkspace) })
        XCTAssertTrue(agentRows.allSatisfy { $0.isDescendant(of: sidebar.agentsScroll) })
    }

    func testNeedsYouHoldsWaitsErrorsAndTurnsThatAskOldestFirst() {
        update(mixed)
        XCTAssertEqual(agentItems.prefix(4), [.agent("local", 5), .agent("local", 4), .agent("local", 3), .agent("local", 2)],
                       "the longest wait first, then Done")
        XCTAssertEqual(agentRows.prefix(3).map(\.mark.mark), [.needsYou, .error, .needsYou])
        XCTAssertEqual(agentRows.prefix(3).map(\.summary.stringValue), ["Should I push it?", "The build failed.", "Run: cargo test"])
    }

    func testDoneHoldsPlainFinishedTurnsWithAttention() {
        update([entry(1, .done, needsUser: false, message: "All 212 tests pass."), entry(2, .done, attention: false, needsUser: false),
                entry(3, .done)])
        XCTAssertEqual(sidebar.agentsHeader.filterSegments[.done]?.label.stringValue, "2", "a resolved one is gone; an older daemon's done counts")
        XCTAssertEqual(Set(agentRows.map(\.mark.mark)), [.done])
    }

    func testWorkingShowsUnderAllAndFiltersCleanly() throws {
        update(mixed)
        XCTAssertEqual(agentRows.count, 6, "All shows Needs you, Done and Working together")
        XCTAssertEqual(agentItems.suffix(2), [.agent("local", 6), .agent("local", 1)], "the most recent first")
        XCTAssertEqual(agentRows.suffix(2).map(\.mark.mark), [.working, .working])
        XCTAssertTrue(agentRows.suffix(2).allSatisfy { $0.actions == nil }, "nothing to resolve on a working agent")

        let workingTab = try XCTUnwrap(sidebar.agentsHeader.filterSegments[.working])
        XCTAssertTrue(workingTab.accessibilityPerformPress())
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(sidebar.agentFilter, .working)
        XCTAssertEqual(agentRows.count, 2)
        XCTAssertEqual(agentItems, [.agent("local", 6), .agent("local", 1)])
    }

    func testSettlingAndMutedAgentsAreInNoSection() {
        update([entry(1, .done, attention: false, settling: true), entry(2, .waiting, needsUser: true, muted: true),
                entry(3, .waiting, attention: false), entry(4, .done, attention: false)])
        XCTAssertTrue(headers.isEmpty, "nor idle and resolved ones: no inbox at all")
        XCTAssertTrue(agentRows.isEmpty)
        XCTAssertTrue(all(DisclosureRow.self).isEmpty)
    }

    private func idleInfo(attention: Bool? = false) -> AgentInfo {
        var info = AgentInfo(kind: "antigravity", state: .done, source: "osc", since: 100, attention: attention)
        info.idle = true
        return info
    }

    private func entry(_ pane: PaneID, _ info: AgentInfo) -> AgentEntry {
        var entry = AgentEntry(machine: "local", machineName: "devbox", pane: pane, workspace: Workspace(id: 1, name: "clotho", tabs: []),
                               tab: nil, paneTitle: nil, tabTitle: "agy", info: info, canReply: false)
        entry.canMute = true
        return entry
    }

    /// An agent the daemon reports idle has no row, and its Workspace no mark.
    func testAnIdleAgentIsInNoSection() {
        let idle = entry(1, idleInfo()), raised = entry(2, idleInfo(attention: true))
        let marks = AgentMark.summary(of: [idle.info, raised.info]).map { [WorkspaceID(1): $0] } ?? [:]
        XCTAssertTrue(marks.isEmpty, "no mark for the Workspace")
        update([idle, raised], group: group(marks: marks))
        XCTAssertTrue(headers.isEmpty, "no inbox at all")
        XCTAssertTrue(agentRows.isEmpty)
        XCTAssertTrue(all(DisclosureRow.self).isEmpty)
        XCTAssertTrue(all(SidebarRow.self).allSatisfy { $0.mark == nil }, "no chip on a Workspace")
        XCTAssertEqual(all(SidebarRow.self).map(\.label.stringValue), ["clotho", "docs"], "the Workspace list alone")

        // Beside a waiting one, only that one shows.
        update([idle, entry(3, .waiting, needsUser: true)])
        XCTAssertEqual(sidebar.agentsHeader.filterSegments[.needsYou]?.label.stringValue, "1")
        XCTAssertEqual(agentItems, [.agent("local", 3)])
    }

    /// In the app: a waiting agent with a request, then the daemon's idle (the fake sends `agent` and then
    /// `agent.resolved`, as clothod does). The row, the ask bar, the amber outline and the marks go, with
    /// no `running` in between; a fresh idle agent raises none of them.
    func testAWaitThenIdleClearsTheRowTheAskBarAndTheOutline() async throws {
        let saved = ChangesFixture.prepare(features: "agent.decide,agent.mute,agent.history,peek")
        defer { ChangesFixture.restore(saved) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let local = AppDelegate.localKey
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        let panes = try XCTUnwrap(app.store.focusedWorkspace?.tabs.flatMap(\.layout.panes))
        let key = PaneKey(machine: local, pane: pane)
        func agent() -> AgentInfo? { app.store.state.pane(pane)?.agent }

        // A fresh idle agent: its chip, and nothing else.
        fake.setAgent(pane, idleInfo())
        try await ChangesFixture.wait("the idle agent in the header") { app.paneHosts[key]?.chrome.agent?.isIdle == true }
        let host = try XCTUnwrap(app.paneHosts[key])
        XCTAssertEqual(host.header.chip.text, "Antigravity \u{00B7} Idle")
        XCTAssertTrue(app.sidebar.agentRows.isEmpty, "no row")
        XCTAssertNil(app.agentMark(machine: local, panes: [pane]), "no mark on its Tab")
        XCTAssertNil(app.agentMark(machine: local, panes: panes), "nor on its Workspace")
        XCTAssertTrue(host.outline.isHidden)
        XCTAssertNil(host.askBar)

        // It asks.
        fake.setAgent(pane, AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: "Approve Bash: touch x", since: 100,
                                      attention: true, requests: [PermissionRequest(id: "r1", tool: "Bash", summary: "touch x")]))
        try await ChangesFixture.wait("the row, the ask bar and the outline") {
            app.sidebar.agentRows.count == 1 && host.askBar != nil && !host.outline.isHidden
        }
        XCTAssertEqual(app.agentMark(machine: local, panes: [pane])?.mark, .needsYou)

        // Answered in its own terminal: the daemon says idle, never running.
        var states: [AgentInfo.State] = []
        fake.setAgent(pane, idleInfo())
        try await ChangesFixture.wait("the row, the ask bar and the outline gone") {
            if let state = agent()?.state, states.last != state { states.append(state) }
            return app.sidebar.agentRows.isEmpty && host.askBar == nil && host.outline.isHidden
        }
        XCTAssertFalse(states.contains(.running), "\(states)")
        XCTAssertEqual(agent()?.state, .done)
        XCTAssertEqual(agent()?.isIdle, true)
        XCTAssertEqual(host.askBarHeight, 0, "no room kept for the bar")
        XCTAssertFalse(host.showsNeedsYouOutline)
        XCTAssertEqual(host.header.chip.text, "Antigravity \u{00B7} Idle")
        XCTAssertNil(host.header.chip.mark)
        XCTAssertNil(app.agentMark(machine: local, panes: [pane]))
        XCTAssertNil(app.agentMark(machine: local, panes: panes))
        XCTAssertFalse(app.agentMenu(machine: local, pane: pane, canReply: false).items.contains { $0.title == "Resolve" })
    }

    func testInboxTitlesHaveTheNotificationSwitches() throws {
        let menu = NSMenu()
        menu.addItem(withTitle: "Notify When Done", action: nil, keyEquivalent: "")
        sidebar.agentsMenu = { menu }
        update(mixed)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertTrue(sidebar.agentsHeader.menu(for: event) === menu, "the Agents panel's header carries the notification switches")
    }

    // MARK: Rows

    func testRowsAreOneLineWithNoButtonsOutsideTheHoverOverlay() throws {
        update(mixed)
        XCTAssertEqual(agentRows.count, 6)
        for row in agentRows {
            XCTAssertEqual(row.label.stringValue.components(separatedBy: " · ").count, 2, "workspace · tab, no machine")
            XCTAssertEqual(row.label.textColor, Theme.foreground)
            let isUrgentCard = row.isTwoLineCard && (row.mark.mark == .needsYou || row.mark.mark == .error)
            let expectedSummaryColor = isUrgentCard
                ? Theme.foreground.withAlphaComponent(0.94)
                : (row.isTwoLineCard ? Theme.secondaryText : Theme.dimText)
            XCTAssertEqual(row.summary.textColor, expectedSummaryColor)
            XCTAssertEqual(row.summary.maximumNumberOfLines, 1)
            XCTAssertTrue(row.subviews.compactMap { $0 as? NSButton }.isEmpty, "no buttons in the row itself")
            XCTAssertEqual(row.subviews.compactMap { $0 as? NSImageView }, [row.kindGlyph], "the mark and kind glyph")
            XCTAssertNotNil(row.kindGlyph.image)
            if row.isTwoLineCard {
                // Needs you and Done-with-message render as calm 2-line cards (line 1: place + age; line 2: glyph + headline).
                XCTAssertEqual(row.frame.height, AgentRow.cardHeight, accuracy: 0.5)
                XCTAssertLessThan(row.summary.frame.midY, row.label.frame.midY, "headline sits below place on line 2")
            } else {
                // Working (and message-less Done) stay compact 1-line rows.
                XCTAssertEqual(row.frame.height, AgentRow.height, accuracy: 0.5)
                XCTAssertEqual(row.label.frame.midY, row.summary.frame.midY, accuracy: 1.5, "one line")
            }
        }
        // Done with a message renders as a readable 2-line card.
        XCTAssertTrue(agentRows[3].isTwoLineCard)
        // On a 1-line row (Working with message), mark sits left of label, label starts at nameInset, summary takes the rest.
        let oneLine = agentRows[5]
        XCTAssertFalse(oneLine.isTwoLineCard)
        XCTAssertLessThan(oneLine.mark.frame.maxX, oneLine.label.frame.minX)
        XCTAssertEqual(oneLine.label.alignmentRect(forFrame: oneLine.label.frame).minX, MachineHeader.nameInset, accuracy: 1)
        XCTAssertLessThan(oneLine.label.frame.maxX, oneLine.summary.frame.minX + 1)
        XCTAssertLessThanOrEqual(oneLine.summary.frame.maxX, oneLine.bounds.maxX)
        XCTAssertGreaterThan(oneLine.summary.frame.width, 30, "it takes the rest")
    }

    func testALongTitleLeavesRoomForTheText() {
        update([entry(1, .waiting, needsUser: true, message: "Allow running the whole suite again?",
                      workspace: "a workspace with a very long name indeed", tab: "and a tab whose title goes on and on")])
        let row = agentRows[0]
        XCTAssertTrue(row.isTwoLineCard, "Needs you card gives the headline its own full second line")
        XCTAssertGreaterThan(row.label.frame.width, 40, "title still shows on line 1")
        XCTAssertGreaterThan(row.summary.frame.width, 40, "headline gets full width on line 2")
        // A 1-line Done row with no message gives the title the full row.
        update([entry(1, .done, needsUser: false, workspace: "a workspace with a very long name indeed", tab: "and a tab whose title goes on and on")])
        XCTAssertFalse(agentRows[0].isTwoLineCard)
        XCTAssertTrue(agentRows[0].summary.isHidden)
        XCTAssertGreaterThan(agentRows[0].label.frame.maxX, agentRows[0].bounds.width * AgentRow.titleShare)
        XCTAssertLessThanOrEqual(agentRows[0].label.frame.maxX, agentRows[0].bounds.maxX)
    }

    func testTooltipAndAccessibilityLabelSayEverything() {
        UserDefaults.standard.set(true, forKey: SidebarView.workingExpandedKey)
        update(mixed)
        let waiting = agentRows[2]
        XCTAssertEqual(waiting.accessibilityLabel(), "Needs you: Claude Code, clotho › alerts on devbox. Run: cargo test")
        XCTAssertEqual(waiting.toolTip, waiting.accessibilityLabel())
        XCTAssertEqual(agentRows[1].accessibilityLabel(), "Error: Claude Code, api › build on devbox. The build failed.")
        XCTAssertEqual(agentRows[3].accessibilityLabel(), "Done: Claude Code, web › tests on devbox. All 212 tests pass.")
        XCTAssertEqual(agentRows[4].accessibilityLabel(), "Working: Claude Code, infra › plan on devbox", "nothing said: no text")
        XCTAssertTrue(agentRows.allSatisfy { $0.isAccessibilityElement() })
        XCTAssertEqual(sidebar.agentsHeader.accessibilityLabel(), "Agents, 3 need you, 1 done, 2 working")
        XCTAssertEqual(agentRows[0].mark.accessibilityLabel(), "Needs you")
    }

    func testHoverShowsMuteAndResolveAndMovesNothing() throws {
        var resolved: [PaneID] = [], muted: [PaneID] = []
        sidebar.onResolveAgent = { resolved.append($1) }
        sidebar.onMuteAgent = { muted.append($1) }
        update(mixed)
        let row = agentRows[0]
        let actions = try XCTUnwrap(row.actions)
        XCTAssertEqual(actions.alphaValue, 0, "hidden at rest")
        let before = (row.label.frame, row.summary.frame, row.mark.frame, actions.frame)
        row.setHovering(true)
        sidebar.layoutSubtreeIfNeeded()
        XCTAssertEqual(actions.alphaValue, 1)
        XCTAssertEqual(row.label.frame, before.0)
        XCTAssertEqual(row.summary.frame, before.1)
        XCTAssertEqual(row.mark.frame, before.2)
        XCTAssertEqual(actions.frame, before.3)
        XCTAssertTrue(row.bounds.contains(actions.frame), "inside the row")
        let mute = try XCTUnwrap(row.mute), resolve = try XCTUnwrap(row.resolve)
        XCTAssertEqual([mute.accessibilityLabel(), resolve.accessibilityLabel()], ["Mute", "Resolve"])
        XCTAssertLessThan(mute.convert(NSPoint.zero, to: row).x, resolve.convert(NSPoint.zero, to: row).x, "Mute is left of Resolve")
        resolve.performClick(nil)
        mute.performClick(nil)
        XCTAssertEqual(resolved, [5])
        XCTAssertEqual(muted, [5])
        row.setHovering(false)
        XCTAssertEqual(actions.alphaValue, 0)
        // Done rows have them too; a daemon that can't mute offers Resolve alone.
        XCTAssertNotNil(agentRows[3].actions)
        update([entry(1, .waiting, needsUser: true, canMute: false)])
        XCTAssertNil(agentRows[0].mute)
        XCTAssertNotNil(agentRows[0].resolve)
    }

    func testRightClickAndClick() throws {
        var asked: [(MachineKey, PaneID, Bool)] = [], opened: [PaneID] = []
        let menu = NSMenu()
        for title in ["Open Pane", "Resolve", "Mute"] { menu.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        sidebar.agentRowMenu = { asked.append(($0, $1, $2)); return menu }
        sidebar.onOpenAgent = { opened.append($1) }
        update(mixed)
        let shown = try XCTUnwrap(agentRows[0].contextMenu?())
        XCTAssertEqual(shown.items.map(\.title), ["Open Pane", "Resolve", "Mute"])
        XCTAssertEqual(asked.map(\.1), [5])
        try click(agentRows[1])
        XCTAssertEqual(opened, [4], "a click opens the agent's pane")
    }

    /// The app's own menu for a row: Resolve and Mute among its items.
    func testTheAgentMenuHasResolveAndMute() async throws {
        let app = AppDelegate()
        let fake = FakeBackend(extraFeatures: ["agent.mute"])
        let connection = MachineConnection(machine: .local, backend: fake)
        app.connections[AppDelegate.localKey] = connection
        try await connection.store.start()
        defer { connection.store.stop() }
        let pane = try await fake.createWorkspace(name: "clotho", spawn: SpawnOptions(command: ["/bin/sleep", "30"])).pane
        fake.setAgent(pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, needsUser: true))
        let deadline = Date().addingTimeInterval(5)
        while connection.store.state.pane(pane)?.agent == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let titles = app.agentMenu(machine: AppDelegate.localKey, pane: pane, canReply: false).items.map(\.title)
        XCTAssertEqual(Array(titles.prefix(3)), ["Open Pane", "Resolve", "Mute"])
    }

    // MARK: Keyboard

    func testArrowsReachInboxRowsAndReturnOpens() throws {
        update(mixed)
        var selected: [WorkspaceID] = [], opened: [PaneID] = []
        sidebar.onSelect = { selected.append($1) }
        sidebar.onOpenAgent = { opened.append($1) }
        sidebar.takeKeyboard()
        XCTAssertEqual(sidebar.cursor, .workspace("local", 1), "it starts on the selected workspace, not in the panel")
        try press(125)  // ↓ to Workspace 2: selected as the cursor reaches it
        XCTAssertEqual(sidebar.cursor, .workspace("local", 2))
        XCTAssertEqual(selected, [2])
        try press(125)  // ↓ onto the Agents panel's header
        XCTAssertEqual(sidebar.cursor, .agentsHeader)
        XCTAssertEqual(selected, [2], "the header selects nothing")
        try press(125)  // ↓ into the Agents panel: the first Needs-you card
        XCTAssertEqual(sidebar.cursor, .agent("local", 5))
        XCTAssertTrue(agentRows[0].showsCursor)
        XCTAssertEqual(selected, [2], "an agent's row only takes the cursor")
        XCTAssertTrue(opened.isEmpty, "and nothing opens until Return")
        try press(36)   // Return
        XCTAssertEqual(opened, [5])
        try press(126)  // ↑ back on the header
        XCTAssertEqual(sidebar.cursor, .agentsHeader)
        try press(126)  // ↑ back on Workspace 2
        XCTAssertEqual(sidebar.cursor, .workspace("local", 2))
        XCTAssertEqual(selected, [2, 2])
        // Return on a workspace still renames it.
        try press(36)
        XCTAssertTrue(sidebar.isEditing)
        XCTAssertEqual(opened, [5])
        all(SidebarRow.self).forEach { $0.endEditing(commit: false) }
    }

    func testOnlyInboxRowsStillStartsOnAWorkspace() {
        var group = self.group()
        group = SidebarGroup(key: group.key, title: group.title, status: (nil, nil), workspaces: group.workspaces, selected: nil,
                             isConnected: true, isLocal: true)
        update(mixed, group: group)
        sidebar.takeKeyboard()
        XCTAssertEqual(sidebar.cursor, .workspace("local", 1), "nothing selected here: the first workspace")
    }

    // MARK: Narrow

    func testAtTheNarrowestSidebarEveryLabelIsInsideItsRow() {
        make(width: 150)
        update(mixed, group: group(marks: [1: AgentMarkCount(mark: .needsYou, count: 12), 2: AgentMarkCount(mark: .done, count: 1)]))
        XCTAssertEqual(agentRows.count, 6)
        func check(_ row: NSView, _ name: String, expectedWidth: CGFloat) {
            XCTAssertEqual(row.frame.width, expectedWidth, accuracy: 0.5, name)
            func walk(_ view: NSView) {
                for sub in view.subviews where !sub.isHidden {
                    if sub is NSTextField || sub is AgentMarkView || sub is AgentChip {
                        let frame = row.convert(sub.bounds, from: sub)
                        XCTAssertTrue(row.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(name): \(type(of: sub)) at \(frame)")
                        XCTAssertGreaterThan(frame.width, 0, "\(name): \(type(of: sub)) has no room")
                    }
                    walk(sub)
                }
            }
            walk(row)
        }
        let colWidth = 150 - SidebarView.columnLeading - SidebarView.columnTrailing
        for row in agentRows {
            check(row, row.label.stringValue, expectedWidth: colWidth)
            XCTAssertGreaterThan(row.label.frame.width, 20)
            if !row.summary.isHidden { XCTAssertGreaterThan(row.summary.frame.width, 20, row.label.stringValue) }
        }
        for row in all(SidebarRow.self) {
            check(row, row.label.stringValue, expectedWidth: colWidth - MachineHeader.treeRowInset)
            XCTAssertLessThanOrEqual(row.label.frame.maxX, row.badge.frame.minX)
            XCTAssertLessThanOrEqual(row.badge.frame.maxX, row.tabCount.frame.minX)
        }
        XCTAssertTrue(sidebar.agentsHeader.bounds.contains(sidebar.agentsHeader.filterTrack.frame))
    }

    // MARK: Review images

    /// The sidebar with all three sections, light and dark, at 150 and 236 pt, Working open and closed.
    /// Runs only with CLOTHO_SNAPSHOT_DIR set.
    func testSnapshotsForReview() throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        let saved = NSApp.appearance
        defer {
            NSApp.appearance = saved
            Theme.followAppAppearance()
        }
        let marks: [WorkspaceID: AgentMarkCount] = [1: AgentMarkCount(mark: .needsYou, count: 2), 2: AgentMarkCount(mark: .working, count: 1)]
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            Theme.followAppAppearance()
            for width in [150, 236] as [CGFloat] {
                for open in [false, true] {
                    UserDefaults.standard.set(open, forKey: SidebarView.workingExpandedKey)
                    make(width: width, appearance: NSApp.appearance)
                    update(mixed, group: group(marks: marks))
                    guard let rep = sidebar.bitmapImageRepForCachingDisplay(in: sidebar.bounds) else { return XCTFail("no image") }
                    sidebar.cacheDisplay(in: sidebar.bounds, to: rep)
                    let file = "\(folder)/sidebar-inbox-\(name)-\(Int(width))-working-\(open ? "open" : "closed").png"
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
                }
            }
        }
    }
}
