import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// Review images of the Overview (the app launched in this process on the fake backend, as in
/// UIRefreshRenderTests), with the mockup's agents on this Mac and on a second machine: all three lanes,
/// a selected card, the filter in use, a query with no match, one card per lane, many per lane, one lane
/// empty between two full ones, a pill on an empty lane, every lane at 0, and a machine that sends no
/// peek. Each in light and dark, in a narrow window (760×520) and a wide one (1280×800).
///
/// Runs only with CLOTHO_SNAPSHOT_DIR set. The window is drawn from its layers, never the screen.
@MainActor
final class OverviewRenderTests: XCTestCase {
    private var saved: [String: Any] = [:]

    override func tearDown() { ChangesFixture.restore(saved) }

    /// Three more cards in each lane, on the "devbox" machine, in Panes its daemon doesn't have: for the
    /// image of many cards per lane.
    private func more(now: Double) throws -> [OverviewCard] {
        let machine: MachineKey = "devbox"
        let states: [(AgentInfo.State, String)] = [(.waiting, "Asks to run the migration."), (.running, "Writing the release notes."),
                                                   (.done, "The docs build cleanly.")]
        let git = PaneGit(repo: "clotho", root: "/tmp", branch: "review/lanes", head: "b2c3d4e",
                          changes: .init(uncommitted: .init(files: 3, added: 24, removed: 8), branch: nil))
        var cards: [OverviewCard] = []
        for (row, (state, message)) in states.enumerated() {
            for index in 0..<3 {
                let pane = PaneID(900 + row * 10 + index)
                let entry = AgentEntry(machine: machine, machineName: "devbox", pane: pane, workspace: Workspace(id: 9, name: "docs", tabs: []),
                                       tab: Tab(id: TabID(pane + 100), activePane: pane, layout: .pane(pane)), paneTitle: "zsh",
                                       tabTitle: "part-\(row + 1)\(index + 1)",
                                       info: AgentInfo(kind: index == 1 ? "codex" : "claude", state: state, source: "hook", message: message,
                                                       since: now - Double(90 * (index + 1)), attention: state == .running ? nil : true,
                                                       needsUser: state == .done ? false : nil),
                                       canReply: false)
                let source = OverviewSource(features: [machine: [.git, .gitChanges, .peek]], git: [PaneKey(machine: machine, pane: pane): git])
                cards.append(try XCTUnwrap(OverviewCard(entry, source: source, now: Date(timeIntervalSince1970: now))))
            }
        }
        return cards
    }

    func testSnapshotsForReview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        saved = ChangesFixture.prepare(features: "git.changes,agent.decide,agent.mute,peek")
        let savedAppearance = NSApp.appearance
        // This Mac is "imac" in the images, whatever the build Mac is called ("macbook" is another machine).
        ComputerName.nameForTests = "imac"
        let app = ChangesFixture.launch()
        defer {
            ChangesFixture.quit(app)
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
            ComputerName.nameForTests = nil
        }
        try await ChangesFixture.wait("a workspace") { app.store.focusedWorkspace != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let first = app.store.state.workspaces.map(\.id)
        let now = Date().timeIntervalSince1970
        let sleep = SpawnOptions(command: ["/bin/sleep", "600"], cwd: "/tmp")
        func git(_ branch: String, _ added: Int, _ removed: Int) -> PaneGit {
            PaneGit(repo: "clotho", root: "/tmp", branch: branch, head: "a1b2c3d",
                    changes: .init(uncommitted: .init(files: 6, added: added, removed: removed), branch: nil))
        }

        // This Mac: "clotho" with "alerts" (asks for a permission) and "release" (at work), "notes" with
        // "plan" (finished, and asks), "clotho.app" with "hero" (finished).
        let clotho = try await fake.createWorkspace(name: "clotho", spawn: SpawnOptions(command: ["/bin/zsh", "-f"], cwd: "/tmp"))
        for id in first { try await fake.closeWorkspace(id) }
        try await fake.renameTab(clotho.tab, title: "alerts")
        fake.setAgent(clotho.pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Claude needs your permission to use Bash",
                                             since: now - 130, requests: [PermissionRequest(id: "r1", tool: "Bash", summary: "cargo test -p clothod")]))
        fake.setGit(clotho.pane, git("clear-alerts", 128, 32))
        fake.setPeek(clotho.pane, lines: ["● Bash(cargo test -p clothod)", "  ⎿  Waiting for permission…"])
        let release = try await fake.createTab(in: clotho.workspace, spawn: sleep)
        try await fake.renameTab(release.tab, title: "release")
        fake.setAgent(release.pane, AgentInfo(kind: "codex", state: .running, source: "hook", message: "Updating the protocol doc.", since: now - 380))
        fake.setGit(release.pane, git("clear-alerts", 41, 3))
        // The input box and its hints under the output aren't shown.
        fake.setPeek(release.pane, lines: ["✓ agent object: needs_user", "◦ settings: rewrite health", "", "╭──────────────────────────────────────╮",
                                           "│ > Try \"how does the daemon start?\"    │", "╰──────────────────────────────────────╯", "  ? for shortcuts"])
        let notes = try await fake.createWorkspace(name: "notes", spawn: sleep)
        try await fake.renameTab(notes.tab, title: "plan")
        fake.setAgent(notes.pane, AgentInfo(kind: "claude", state: .done, source: "hook",
                                            message: "Asks which option to build, A or B: A replaces the old flow and B keeps it and adds a switch in Settings.",
                                            since: now - 680, needsUser: true))
        fake.setPeek(notes.pane, lines: ["  B keeps the old flow and adds a", "  switch. Which should I build?"])
        let site = try await fake.createWorkspace(name: "clotho.app", spawn: sleep)
        try await fake.renameTab(site.tab, title: "hero")
        fake.setAgent(site.pane, AgentInfo(kind: "claude", state: .done, source: "hook", message: "Rewrote the headline and tightened the hero spacing.",
                                           since: now - 1400, turnStarted: now - 1880, needsUser: false))
        fake.setGit(site.pane, git("main", 18, 22))
        fake.setPeek(site.pane, lines: ["  Both pages build. Nothing else", "  needs changing."])
        try await fake.focus(.pane(clotho.pane))

        // A second machine, with peeks: two agents at work in "ios".
        let devbox = FakeBackend(extraFeatures: ["peek", "git.changes", "agent.mute"])
        let connection = MachineConnection(machine: Machine(id: "devbox", label: "devbox", target: "devbox.example"), backend: devbox)
        app.addSession(connection)
        try await connection.store.start()
        let before = try await devbox.getState().workspaces.map(\.id)
        let ios = try await devbox.createWorkspace(name: "ios", spawn: sleep)
        for id in before { try await devbox.closeWorkspace(id) }
        try await devbox.renameTab(ios.tab, title: "agents-tab")
        devbox.setAgent(ios.pane, AgentInfo(kind: "claude", state: .running, source: "hook", message: "Running the iPhone UI suite.", since: now - 840))
        devbox.setGit(ios.pane, git("ios/labels", 212, 67))
        devbox.setPeek(ios.pane, lines: ["Test Case 'testPinnedAgents' passed", "Test Case 'testMuteSwipe' started"])
        let relay = try await devbox.createTab(in: ios.workspace, spawn: sleep)
        try await devbox.renameTab(relay.tab, title: "relay")
        devbox.setAgent(relay.pane, AgentInfo(kind: "claude", state: .running, source: "hook", message: "Adding the silent flag to the relay.", since: now - 70))
        devbox.setGit(relay.pane, git("ios/labels", 9, 0))
        devbox.setPeek(relay.pane, lines: ["● Edit(ios/relay/src/relay.js)", "  ⎿  Updated with 9 additions"])

        try await ChangesFixture.wait("the agents") {
            [clotho.pane, release.pane, notes.pane, site.pane].allSatisfy { app.store.state.pane($0)?.agent != nil }
                && app.store.state.pane(site.pane)?.git != nil
                && [ios.pane, relay.pane].allSatisfy { connection.store.state.pane($0)?.agent != nil && connection.store.state.pane($0)?.git != nil }
        }
        let overview = try XCTUnwrap(app.overview)
        func card(_ pane: PaneID, on machine: MachineKey = AppDelegate.localKey) -> OverviewCardView? {
            overview.cardViews[PaneKey(machine: machine, pane: pane)]
        }
        func settle() async throws {
            try await Task.sleep(nanoseconds: 150_000_000)
            app.window.contentView?.layoutSubtreeIfNeeded()
            app.window.displayIfNeeded()
        }

        for (size, width, height) in [("narrow", 760, 520), ("wide", 1280, 800)] as [(String, CGFloat, CGFloat)] {
            app.window.setContentSize(NSSize(width: width, height: height))
            for mode in [Theme.Mode.light, .dark] {
                let name = "\(folder)/overview-\(size)-\(mode.rawValue)"
                app.setAppearance(mode)
                try await settle()
                app.appearanceChanged()
                app.showOverview()
                try await ChangesFixture.wait("the peeks, \(size) \(mode.rawValue)") {
                    card(clotho.pane)?.peekRows.first?.stringValue == "● Bash(cargo test -p clothod)"
                        && card(relay.pane, on: "devbox")?.peekRows.last?.stringValue == "  ⎿  Updated with 9 additions"
                        && card(site.pane)?.peekRows.last?.stringValue == "  needs changing."
                }
                try await settle()

                // All three lanes; the first card (the longest wait) is selected: the ring outside the amber outline.
                XCTAssertEqual(overview.title, "Overview · 6 agents on 2 machines")
                XCTAssertEqual(overview.shownLanes.map(\.lane), [.needsYou, .working, .done])
                XCTAssertEqual(overview.shownLanes.map(\.cards.count), [2, 3, 1])
                XCTAssertEqual(overview.selected, PaneKey(machine: AppDelegate.localKey, pane: notes.pane), "the longest wait first")
                XCTAssertEqual(card(release.pane)?.peekRows.map(\.stringValue), ["✓ agent object: needs_user", "◦ settings: rewrite health"], "no input box")
                XCTAssertEqual(card(site.pane)?.sub.stringValue.hasSuffix("· Claude · took 8 min"), true)
                // Nothing of a card is outside it, and no card is outside the window.
                for view in overview.cardViews.values {
                    XCTAssertGreaterThanOrEqual(view.frame.width, 200, "\(size)")
                    for part in [view.place, view.age, view.message, view.sub, view.branch, view.counts] {
                        XCTAssertTrue(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(part.frame), "\(part.stringValue) is inside its card, \(size)")
                    }
                    let inWindow = view.convert(view.bounds, to: overview)
                    XCTAssertGreaterThanOrEqual(inWindow.minX, 0)
                    XCTAssertLessThanOrEqual(inWindow.maxX, overview.bounds.width)
                }
                saveSnapshot(of: app.container, to: "\(name).png")

                // A card at work selected.
                overview.select(PaneKey(machine: "devbox", pane: ios.pane))
                try await settle()
                XCTAssertEqual(overview.cardViews.values.filter(\.showsRing).count, 1)
                saveSnapshot(of: app.container, to: "\(name)-selected.png")

                // The filter in use, with the keyboard in it; then one that matches nothing.
                overview.focusFilter()
                overview.query = "devbox"
                XCTAssertEqual(overview.shownCards.count, 2)
                try await settle()
                saveSnapshot(of: app.container, to: "\(name)-filter.png")
                // A state word works as a pill: only its lane.
                overview.query = "needs"
                XCTAssertEqual(overview.shownLanes.map(\.lane), [.needsYou])
                XCTAssertEqual(overview.shownLanes.map(\.cards.count), [2])
                try await settle()
                saveSnapshot(of: app.container, to: "\(name)-filter-needs.png")
                // A query with no match: the three lanes at 0, each saying so, and the message under them.
                overview.query = "staging"
                try await settle()
                XCTAssertEqual(overview.shownLanes.map(\.lane), [.needsYou, .working, .done])
                XCTAssertEqual(overview.shownLanes.map(\.cards.count), [0, 0, 0])
                XCTAssertEqual(overview.shownLanes.compactMap { overview.laneViews[$0.lane]?.shownEmptyText }, Array(repeating: OverviewModel.noneMatch, count: 3))
                XCTAssertEqual(overview.emptyTitle.stringValue, "No agents match \u{201C}staging\u{201D}")
                saveSnapshot(of: app.container, to: "\(name)-no-match.png")
                overview.query = ""
                overview.focusGrid()

                // Open Beside refused: the line in the title row.
                overview.select(PaneKey(machine: "devbox", pane: relay.pane))
                let beep = OverviewView.beep
                OverviewView.beep = {}
                overview.openSelectedBeside()
                OverviewView.beep = beep
                XCTAssertEqual(overview.note, "Open Beside works within one machine")
                try await settle()
                XCTAssertGreaterThanOrEqual(overview.noteLabel.frame.width, OverviewCardView.width(of: overview.noteLabel), "the whole line shows, \(size)")
                if overview.noteLabel.frame.minY < OverviewView.titleHeight {
                    XCTAssertLessThanOrEqual(overview.noteLabel.frame.maxX, overview.filterField.frame.minX, "the line ends before the filter")
                } else {
                    XCTAssertGreaterThanOrEqual(overview.scrollView.frame.minY, overview.noteLabel.frame.maxY, "the cards start under the line")
                }
                saveSnapshot(of: app.container, to: "\(name)-beside-refused.png")
                overview.showNote(nil)

                // The lanes in other numbers, from the cards there are (and more like them, on a machine
                // of the review's own that no daemon serves).
                let real = overview.lanes
                func cards(_ lane: AgentStatusGroup) -> [OverviewCard] { real.first { $0.lane == lane }?.cards ?? [] }
                overview.update(lanes: OverviewModel.laneOrder.map { (lane: $0, cards: Array(cards($0).prefix(1))) })
                try await settle()
                XCTAssertEqual(overview.shownLanes.map(\.cards.count), [1, 1, 1])
                saveSnapshot(of: app.container, to: "\(name)-one-each.png")

                let extra = try more(now: now)
                overview.update(lanes: OverviewModel.laneOrder.map { lane in (lane: lane, cards: cards(lane) + extra.filter { $0.lane == lane }) })
                for card in extra { overview.setPeek(card.key, lines: ["● Read(\(card.tabTitle ?? "").md)", "  ⎿  Read 120 lines"]) }
                try await settle()
                XCTAssertEqual(overview.shownLanes.map(\.cards.count), [5, 6, 4])
                saveSnapshot(of: app.container, to: "\(name)-many.png")

                // Working empty between two full lanes: its header and its line.
                overview.update(lanes: [(lane: .needsYou, cards: cards(.needsYou)), (lane: .done, cards: cards(.done))])
                try await settle()
                XCTAssertEqual(overview.shownLanes.map(\.lane), [.needsYou, .working, .done])
                XCTAssertEqual(overview.shownLanes.map(\.cards.count), [2, 0, 1])
                XCTAssertEqual(overview.laneViews[.working]?.shownEmptyText, "No agents working")
                XCTAssertTrue(overview.emptyTitle.isHidden)
                saveSnapshot(of: app.container, to: "\(name)-lane-empty-between.png")

                // Its pill: that lane alone, at 0, with its line and no message.
                overview.setLaneFilter(.working)
                try await settle()
                XCTAssertEqual(overview.shownLanes.map(\.lane), [.working])
                XCTAssertEqual(overview.laneViews[.working]?.title, "Working · 0")
                XCTAssertTrue(overview.emptyTitle.isHidden)
                saveSnapshot(of: app.container, to: "\(name)-pill-empty-lane.png")
                overview.setLaneFilter(nil)

                // No agents anywhere: the three lanes at 0, each with its line, and the message under them.
                overview.update(lanes: [])
                try await settle()
                XCTAssertEqual(overview.shownLanes.map(\.lane), [.needsYou, .working, .done])
                XCTAssertEqual(overview.shownLanes.compactMap { overview.laneViews[$0.lane]?.shownEmptyText },
                               ["Nothing needs you", "No agents working", "Nothing finished"])
                XCTAssertEqual(overview.emptyTitle.stringValue, "No agents")
                XCTAssertGreaterThanOrEqual(overview.emptyTitle.frame.minY, overview.laneViews[.done]?.frame.maxY ?? .infinity, "under the lanes, \(size)")
                saveSnapshot(of: app.container, to: "\(name)-empty.png")
                app.updateOverview(agents: app.agentEntries())
                app.closeOverview()
            }
        }

        // devbox's "monitor agents" switch off: its cards go, and with one machine left, the machine pills
        // too. The lanes stay. Switched back on, its two agents at work come back.
        do {
            defer { UserDefaults.standard.removeObject(forKey: "MonitorAgents.devbox") }
            app.setMonitorsAgents("devbox", false)
            for (size, width, height) in [("narrow", 760, 520), ("wide", 1280, 800)] as [(String, CGFloat, CGFloat)] {
                app.window.setContentSize(NSSize(width: width, height: height))
                for mode in [Theme.Mode.light, .dark] {
                    app.setAppearance(mode)
                    try await settle()
                    app.appearanceChanged()
                    app.showOverview()
                    try await ChangesFixture.wait("the peeks, devbox off, \(size) \(mode.rawValue)") {
                        card(clotho.pane)?.peekRows.first?.stringValue == "● Bash(cargo test -p clothod)"
                    }
                    try await settle()
                    XCTAssertFalse(overview.cardViews.keys.contains { $0.machine == "devbox" }, "no devbox card, \(size) \(mode.rawValue)")
                    XCTAssertFalse(OverviewModel.cards(overview.lanes).contains { $0.key.machine == "devbox" })
                    XCTAssertTrue(overview.machinePillButtons.isEmpty, "no machine pills with one machine, \(size) \(mode.rawValue)")
                    XCTAssertEqual(overview.title, "Overview · 4 agents on 1 machine")
                    XCTAssertEqual(overview.shownLanes.map(\.lane), [.needsYou, .working, .done])
                    XCTAssertEqual(overview.shownLanes.map(\.cards.count), [2, 1, 1])
                    saveSnapshot(of: app.container, to: "\(folder)/overview-\(size)-\(mode.rawValue)-devbox-off.png")
                    app.closeOverview()
                }
            }
            app.setMonitorsAgents("devbox", true)
            app.showOverview()
            try await settle()
            XCTAssertNotNil(card(ios.pane, on: "devbox"), "devbox's agents come back")
            XCTAssertNotNil(card(relay.pane, on: "devbox"))
            XCTAssertEqual(overview.lanes.first { $0.lane == .working }?.cards.filter { $0.key.machine == "devbox" }.count, 2)
            XCTAssertEqual(overview.title, "Overview · 6 agents on 2 machines")
            XCTAssertFalse(overview.machinePillButtons.isEmpty)
            app.closeOverview()
        }

        // View ▸ Zoom, every step: the card whose message takes two lines ("notes › plan") shows both.
        let savedScale = UIScale.factor, savedScaleDefault = UserDefaults.standard.object(forKey: UIScale.defaultsKey)
        defer {
            app.setUIScale(savedScale)
            UserDefaults.standard.set(savedScaleDefault, forKey: UIScale.defaultsKey)
        }
        app.setAppearance(.light)
        for (size, width, height) in [("narrow", 760, 520), ("wide", 1280, 800)] as [(String, CGFloat, CGFloat)] {
            app.window.setContentSize(NSSize(width: width, height: height))
            for percent in stride(from: 80, through: 160, by: 10) {
                app.setUIScale(CGFloat(percent) / 100)
                try await settle()
                app.appearanceChanged()
                app.showOverview()
                try await ChangesFixture.wait("the peeks, \(size) at \(percent) %") {
                    card(notes.pane)?.peekRows.last?.stringValue == "  switch. Which should I build?"
                }
                try await settle()
                let view = try XCTUnwrap(card(notes.pane))
                let message = view.message
                let oneLine = NSTextField(labelWithString: "A")
                oneLine.font = message.font
                XCTAssertGreaterThan(message.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: message.frame.width, height: 10000)).height ?? 0,
                                     oneLine.cell?.cellSize.height ?? .infinity, "the message takes more than a line, \(size) at \(percent) %")
                XCTAssertGreaterThanOrEqual(message.frame.height, OverviewCardView.twoLineHeight(of: message, width: message.frame.width),
                                            "room for two lines, \(size) at \(percent) %")
                XCTAssertLessThanOrEqual(message.frame.maxY, view.sub.frame.minY)
                XCTAssertLessThanOrEqual(view.sub.frame.maxY, view.peek.frame.minY)
                saveSnapshot(of: app.container, to: "\(folder)/overview-scale-\(size)-\(percent).png")
                app.closeOverview()
            }
        }
        app.setUIScale(savedScale)
        try await settle()

        // A machine whose clothod sends no peek (older than 0.1.32): its cards have no peek block.
        let old = FakeBackend()
        let oldConnection = MachineConnection(machine: Machine(id: "macbook", label: "macbook", target: "macbook.example"), backend: old)
        app.addSession(oldConnection)
        try await oldConnection.store.start()
        let oldBefore = try await old.getState().workspaces.map(\.id)
        let web = try await old.createWorkspace(name: "website", spawn: sleep)
        for id in oldBefore { try await old.closeWorkspace(id) }
        try await old.renameTab(web.tab, title: "deploy")
        old.setAgent(web.pane, AgentInfo(kind: "claude", state: .running, source: "hook", message: "Deploying the preview.", since: now - 200))
        old.setGit(web.pane, PaneGit(repo: "website", root: "/tmp", branch: "preview", head: "c3d4e5f"))
        try await ChangesFixture.wait("the old machine's agent") { oldConnection.store.state.pane(web.pane)?.agent != nil && oldConnection.store.state.pane(web.pane)?.git != nil }
        for (size, width, height) in [("narrow", 760, 520), ("wide", 1280, 800)] as [(String, CGFloat, CGFloat)] {
            app.window.setContentSize(NSSize(width: width, height: height))
            for mode in [Theme.Mode.light, .dark] {
                app.setAppearance(mode)
                try await settle()
                app.appearanceChanged()
                app.showOverview()
                try await ChangesFixture.wait("the peeks") { card(clotho.pane)?.peekRows.first?.stringValue == "● Bash(cargo test -p clothod)" }
                overview.select(PaneKey(machine: "macbook", pane: web.pane))
                try await settle()
                XCTAssertEqual(overview.title, "Overview · 7 agents on 3 machines")
                XCTAssertEqual(card(web.pane, on: "macbook")?.peek.isHidden, true)
                XCTAssertEqual(card(web.pane, on: "macbook")?.branch.stringValue, "⎇ preview")
                XCTAssertEqual(old.peekCalls, [], "never asked")
                saveSnapshot(of: app.container, to: "\(folder)/overview-\(size)-\(mode.rawValue)-no-peek.png")
                app.closeOverview()
            }
        }
    }
}
