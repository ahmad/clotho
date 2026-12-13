import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// Review images for agent status from any program (clothod 0.1.33), from the app launched in this process
/// on the fake backend: the sidebar's inbox and the Overview with eight named kinds, "other" and an unknown
/// kind; an agent from a terminal notification with a long plain-text message; progress on a Tab, a pane
/// header, a row and a card in each state; and the agent status sheet with four agents.
/// Light and dark, narrow and wide, and every View zoom step.
///
/// Antigravity (clothod 0.1.38, in Gemini CLI's place): one agent with its hook and one without (from its
/// terminal notifications, waiting on "Approve Bash: touch x") in the inbox, a pane header and the
/// Overview; the sheet from `hooks.status` with Antigravity not installed, installed and in conflict;
/// Settings > Machines' Agent status row; and the note on a pane restored into an Antigravity session.
///
/// The daemon's `idle` and `plain_text` flags (`testIdleAndPlainTextSnapshotsForReview`): an idle
/// Antigravity's pane header, the sidebar without a row for it and its Tab without a mark; and a waiting
/// Antigravity with its hook whose plain-text message shows as typed on its row, header and card.
///
/// Runs only with CLOTHO_SNAPSHOT_DIR set. The window is drawn from its layers, never the screen.
@MainActor
final class AgentStatusRenderTests: XCTestCase {
    private var saved: [String: Any] = [:]

    override func tearDown() { ChangesFixture.restore(saved) }

    static let long = "Deploy 4 of 12 to eu-west finished with **warnings**: see [the log](http://example.invalid/log) and run `make verify` "
        + "before the next one. Three hosts were skipped because their agents did not answer in time, and two reported a newer build "
        + "than the one being rolled out; nothing was rolled back. This text is a program's own, shown as it was sent."

    static let antigravityAsk = "Approve Bash: touch x"

    func testSnapshotsForReview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        XCTAssertGreaterThanOrEqual(Self.long.count, 300)
        // "hooks": the sheet reads `hooks.status` (the fake's `setHooks`), which alone says "conflict".
        saved = ChangesFixture.prepare(features: "git.changes,agent.decide,agent.mute,peek,hooks")
        let savedAppearance = NSApp.appearance
        let savedMotion = AgentMarkView.reducesMotion
        let savedExpanded = UserDefaults.standard.object(forKey: SidebarView.workingExpandedKey)
        UserDefaults.standard.set(true, forKey: SidebarView.workingExpandedKey)
        // Still images: the indeterminate bar and the working ring stand still.
        AgentMarkView.reducesMotion = { true }
        // The images name a fixture's machine, not the Mac the test runs on.
        ComputerName.nameForTests = "macbook"
        let app = ChangesFixture.launch()
        let savedScale = UIScale.factor, savedScaleDefault = UserDefaults.standard.object(forKey: UIScale.defaultsKey)
        defer {
            app.setUIScale(savedScale)
            UserDefaults.standard.set(savedScaleDefault, forKey: UIScale.defaultsKey)
            UserDefaults.standard.set(savedExpanded, forKey: SidebarView.workingExpandedKey)
            AgentMarkView.reducesMotion = savedMotion
            ChangesFixture.quit(app)
            ComputerName.nameForTests = nil
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
        }
        try await ChangesFixture.wait("a workspace") { app.store.focusedWorkspace != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let first = app.store.state.workspaces.map(\.id)
        let now = Date().timeIntervalSince1970
        let sleep = SpawnOptions(command: ["/bin/sleep", "600"], cwd: "/tmp")
        let local = AppDelegate.localKey

        // One Tab per kind in "agents", with every state among them and progress in each of its states.
        typealias Spec = (kind: String, tab: String, state: AgentInfo.State, source: String, message: String, needsUser: Bool?, progress: PaneProgress?)
        let specs: [Spec] = [
            ("claude", "api", .waiting, "hook", "Which of the two migrations should run first?", nil, PaneProgress(state: .running, percent: 40)),
            ("codex", "relay", .running, "hook", "Updating the protocol doc.", nil, PaneProgress(state: .indeterminate)),
            ("opencode", "site", .done, "hook", "Both pages build.", false, nil),
            ("antigravity", "tests", .running, "hook", "Running the iPhone UI suite.", nil, PaneProgress(state: .running, percent: 85)),
            ("copilot", "review", .done, "hook", "Asks whether to squash the three commits.", true, nil),
            ("aider", "refactor", .error, "hook", "The API rate limit was reached.", nil, PaneProgress(state: .error, percent: 55)),
            ("amp", "search", .running, "hook", "Indexing the repository.", nil, PaneProgress(state: .paused, percent: 70)),
            ("cursor", "ui", .done, "hook", "Renamed the module.", false, nil),
            ("other", "build", .waiting, "osc", Self.long, true, PaneProgress(state: .running, percent: 100)),
            ("deploy", "deploy", .waiting, "hook", "Deploy needs approval", nil, nil),
            // Antigravity without its hook: what its terminal notification said, with nobody to answer.
            ("antigravity", "agy", .waiting, "osc", Self.antigravityAsk, nil, nil),
        ]
        let withoutHook = specs.count - 1
        let created = try await fake.createWorkspace(name: "agents", spawn: SpawnOptions(command: ["/bin/zsh", "-f"], cwd: "/tmp"))
        for id in first { try await fake.closeWorkspace(id) }
        var panes: [PaneID] = [created.pane]
        var tabs: [TabID] = [created.tab]
        for _ in specs.dropFirst() {
            let tab = try await fake.createTab(in: created.workspace, spawn: sleep)
            panes.append(tab.pane)
            tabs.append(tab.tab)
        }
        for (index, spec) in specs.enumerated() {
            try await fake.renameTab(tabs[index], title: spec.tab)
            fake.setAgent(panes[index], AgentInfo(kind: spec.kind, state: spec.state, source: spec.source, message: spec.message,
                                                  since: now - Double(120 + index * 95), attention: spec.state != .running, needsUser: spec.needsUser))
            fake.setProgress(spec.progress, for: panes[index])
            fake.setPeek(panes[index], lines: ["$ \(spec.tab)", "  \(spec.kind) at work"])
        }
        try await fake.focus(.pane(panes[0]))
        try await ChangesFixture.wait("the agents and their progress") {
            panes.indices.allSatisfy { app.store.state.pane(panes[$0])?.agent?.kind == specs[$0].kind && app.store.state.pane(panes[$0])?.progress == specs[$0].progress }
                && app.store.focusedPane?.id == panes[0]
        }
        let overview: OverviewView = app.overview
        func settle() async throws {
            try await Task.sleep(nanoseconds: 150_000_000)
            app.window.contentView?.layoutSubtreeIfNeeded()
            app.window.displayIfNeeded()
        }
        func key(_ index: Int) -> PaneKey { PaneKey(machine: local, pane: panes[index]) }

        /// Nothing of a row, a card or a tab is outside it or cut short, whatever the size and zoom.
        func check(_ what: String) throws {
            let rows = app.sidebar.agentRows
            XCTAssertEqual(rows.count, specs.count, "every kind has a row, \(what)")
            for row in rows {
                XCTAssertTrue(row.bounds.contains(row.kindGlyph.frame), "the glyph is inside its row, \(what)")
                XCTAssertNotNil(row.kindGlyph.image, what)
                if row.isTwoLineCard {
                    // A Needs you card: the glyph leads its second line, before the text.
                    XCTAssertFalse(row.kindGlyph.isHidden, what)
                    XCTAssertLessThanOrEqual(row.kindGlyph.frame.maxX, row.summary.frame.minX + 0.5, what)
                    XCTAssertLessThanOrEqual(row.summary.frame.maxX, row.bounds.maxX + 0.5, what)
                } else {
                    XCTAssertEqual(row.kindGlyph.isHidden, row.bounds.width < AgentRow.glyphLeastRow, "the glyph only where the row has room, \(what)")
                    XCTAssertLessThanOrEqual(row.summary.frame.maxX, row.kindGlyph.frame.minX + 2.5, what)
                }
                XCTAssertGreaterThanOrEqual(row.label.frame.height + 0.5, row.label.cell?.cellSize.height ?? .infinity, "the row's title has its height, \(what)")
                if !row.summary.isHidden {
                    XCTAssertGreaterThanOrEqual(row.summary.frame.height + 0.5, row.summary.cell?.cellSize.height ?? .infinity, "the row's text has its height, \(what)")
                }
                XCTAssertTrue(row.bounds.contains(row.progressBar.frame), what)
            }
            XCTAssertEqual(rows.filter { !$0.progressBar.isHidden }.count, specs.filter { $0.progress != nil }.count, "a bar on each row whose pane has progress, \(what)")
            for (id, bar) in app.tabBar.progressBars {
                let item = try XCTUnwrap(bar.superview as? ChromeItem)
                XCTAssertTrue(item.bounds.contains(bar.frame), "tab \(id), \(what)")
                XCTAssertFalse(bar.frame.intersects(item.label.frame), "tab \(id): the bar is clear of the title, \(what)")
            }
            let header = try XCTUnwrap(app.paneHosts[key(0)]?.header)
            XCTAssertTrue(header.bounds.contains(header.progressBar.frame), what)
            XCTAssertTrue(header.bounds.contains(header.chip.frame), what)
        }

        func checkCards(_ what: String) throws {
            XCTAssertEqual(overview.cardViews.count, specs.count, "every kind has a card, \(what)")
            for (index, spec) in specs.enumerated() {
                let view = try XCTUnwrap(overview.cardViews[key(index)], "\(spec.kind), \(what)")
                XCTAssertEqual(view.sub.stringValue.contains(AgentKind.of(spec.kind).shortName), true, "\(spec.kind), \(what)")
                XCTAssertNotNil(view.kindGlyph.image, "\(spec.kind), \(what)")
                XCTAssertEqual(view.progress, spec.progress, "\(spec.kind), \(what)")
                for part in [view.place, view.age, view.message, view.sub, view.branch, view.counts] as [NSView] + [view.kindGlyph, view.progressBar] {
                    let frame = part.superview === view.footer ? view.footer.convert(part.frame, to: view.body) : part.frame
                    XCTAssertTrue(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(type(of: part)) of \(spec.kind) is inside its card, \(what)")
                }
                for label in [view.place, view.age, view.sub] {
                    XCTAssertGreaterThanOrEqual(label.frame.height + 0.5, label.cell?.cellSize.height ?? .infinity,
                                                "\u{201C}\(label.stringValue)\u{201D} has its height, \(spec.kind), \(what)")
                }
                XCTAssertLessThanOrEqual(view.kindGlyph.frame.maxX, view.sub.frame.minX, what)
            }
            // The long plain text: as it came, on at most two lines, cut with an ellipsis and never drawn outside.
            let long = try XCTUnwrap(overview.cardViews[key(8)])
            XCTAssertEqual(long.message.stringValue, AgentNotice.plainLine(Self.long))
            XCTAssertTrue(long.message.stringValue.contains("**warnings**"), "no Markdown read")
            XCTAssertLessThanOrEqual(long.message.frame.maxY, long.sub.frame.minY + 0.5, what)
        }

        for (size, sidebar, width, height) in [("narrow", 150, 760, 520), ("wide", 260, 1280, 800)] as [(String, CGFloat, CGFloat, CGFloat)] {
            app.window.setContentSize(NSSize(width: width, height: height))
            app.sidebarWidth.constant = sidebar
            for mode in [Theme.Mode.light, .dark] {
                app.setAppearance(mode)
                try await settle()
                app.appearanceChanged()
                try await settle()
                try check("\(size) \(mode.rawValue)")
                saveSnapshot(of: app.container, to: "\(folder)/agent-status-inbox-\(size)-\(mode.rawValue).png")
                app.showOverview()
                try await ChangesFixture.wait("the cards, \(size) \(mode.rawValue)") { overview.cardViews.count == specs.count && overview.cardViews[key(0)]?.progress != nil }
                try await settle()
                try checkCards("\(size) \(mode.rawValue)")
                saveSnapshot(of: app.container, to: "\(folder)/agent-status-overview-\(size)-\(mode.rawValue).png")
                app.closeOverview()
            }
        }

        // The pane header with its bar in each state (the focused Tab's), light and dark.
        app.window.setContentSize(NSSize(width: 1280, height: 800))
        app.sidebarWidth.constant = 260
        for mode in [Theme.Mode.light, .dark] {
            app.setAppearance(mode)
            try await settle()
            app.appearanceChanged()
            for (index, spec) in specs.enumerated() where [0, 1, 5, 6].contains(index) {
                try await fake.focus(.pane(panes[index]))
                try await ChangesFixture.wait("\(spec.tab) in front") { app.store.focusedPane?.id == panes[index] && app.paneHosts[key(index)]?.header.progressBar.progress == spec.progress }
                try await settle()
                let header = try XCTUnwrap(app.paneHosts[key(index)]?.header)
                XCTAssertEqual(header.chip.symbol, AgentKind.of(spec.kind).symbolName)
                XCTAssertEqual(header.progressBar.accessibilityValue() as? String, spec.progress.map(ProgressBarView.spokenValue))
                saveSnapshot(of: app.container, to: "\(folder)/agent-status-header-\(spec.progress!.state.rawValue)-\(mode.rawValue).png")
            }
        }

        // Antigravity without its hook, close up: its inbox row, its pane's header (no ask bar under it),
        // its Overview card, and the note of a pane restored into its session. Light and dark.
        try await fake.focus(.pane(panes[withoutHook]))
        try await ChangesFixture.wait("the Antigravity tab in front") {
            app.store.focusedPane?.id == panes[withoutHook] && app.paneHosts[key(withoutHook)]?.chrome.agent?.kind == "antigravity"
        }
        for mode in [Theme.Mode.light, .dark] {
            app.setAppearance(mode)
            try await settle()
            app.appearanceChanged()
            try await settle()
            let row = try XCTUnwrap(app.sidebar.agentRows.first { $0.summary.stringValue == Self.antigravityAsk }, "the row shows the text as it came")
            XCTAssertNotNil(row.kindGlyph.image)
            saveCloseUp(of: row, in: app.container, to: "\(folder)/antigravity-inbox-row-\(mode.rawValue).png")

            let host = try XCTUnwrap(app.paneHosts[key(withoutHook)])
            XCTAssertEqual(host.header.chip.symbol, "atom")
            XCTAssertEqual(host.header.chip.text, "Antigravity \u{00B7} Needs you")
            XCTAssertTrue(host.header.bounds.contains(host.header.chip.frame))
            XCTAssertNil(host.askBar, "no request, no ask bar")
            saveCloseUp(of: host.header, in: app.container, to: "\(folder)/antigravity-header-chip-\(mode.rawValue).png")

            // The restored note, as the daemon's mark would show it (the "restorednote:antigravity" step).
            host.showRestored(PaneRestore(at: now, agent: "antigravity", session: "s"))
            try await settle()
            let note = try XCTUnwrap(host.restoredNote)
            XCTAssertEqual(note.label.stringValue, "Restored after restart \u{00B7} resumed Antigravity session")
            XCTAssertTrue(host.bounds.contains(note.frame), "the note is inside the pane")
            XCTAssertGreaterThanOrEqual(note.label.frame.width + 0.5, note.label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000)).width ?? .infinity,
                                        "and shows whole")
            saveCloseUp(of: host, in: app.container, to: "\(folder)/antigravity-restored-note-\(mode.rawValue).png")
            host.showRestored(nil)

            app.showOverview()
            try await ChangesFixture.wait("the cards, Antigravity \(mode.rawValue)") { overview.cardViews.count == specs.count }
            try await settle()
            let card = try XCTUnwrap(overview.cardViews[key(withoutHook)])
            XCTAssertEqual(card.message.stringValue, Self.antigravityAsk)
            XCTAssertTrue(card.sub.stringValue.contains("Antigravity"), card.sub.stringValue)
            XCTAssertNotNil(card.kindGlyph.image)
            saveCloseUp(of: card, in: app.container, to: "\(folder)/antigravity-overview-card-\(mode.rawValue).png")
            app.closeOverview()
        }

        try await fake.focus(.pane(panes[0]))
        try await ChangesFixture.wait("the first tab again") { app.store.focusedPane?.id == panes[0] }

        // View > Zoom, every step, narrow and wide: nothing new is cut at any of them.
        app.setAppearance(.light)
        for (size, sidebar, width, height) in [("narrow", 150, 760, 520), ("wide", 260, 1280, 800)] as [(String, CGFloat, CGFloat, CGFloat)] {
            app.window.setContentSize(NSSize(width: width, height: height))
            for percent in stride(from: 80, through: 160, by: 10) {
                app.setUIScale(CGFloat(percent) / 100)
                app.sidebarWidth.constant = sidebar
                try await settle()
                app.appearanceChanged()
                try await settle()
                try check("\(size) at \(percent) %")
                saveSnapshot(of: app.container, to: "\(folder)/agent-status-scale-inbox-\(size)-\(percent).png")
                app.showOverview()
                try await ChangesFixture.wait("the cards, \(size) at \(percent) %") { overview.cardViews.count == specs.count && overview.cardViews[key(0)]?.progress != nil }
                try await settle()
                try checkCards("\(size) at \(percent) %")
                saveSnapshot(of: app.container, to: "\(folder)/agent-status-scale-overview-\(size)-\(percent).png")
                app.closeOverview()
            }
        }
        app.setUIScale(savedScale)
        try await settle()

        // The agent status sheet with four agents, from `hooks.status`, light and dark, three times:
        // Antigravity not installed, installed, and with another hook named "clotho" in its file.
        func hooks(antigravity status: AgentHookStatus.Status) -> [AgentHookStatus] {
            [AgentHookStatus(agent: "claude", status: .installed, installed: true, upToDate: true, file: "/Users/me/.claude/settings.json", exists: true, dirExists: true),
             AgentHookStatus(agent: "codex", status: .installed, chained: true, installed: true, upToDate: true, file: "/Users/me/.codex/config.toml", exists: true, dirExists: true),
             AgentHookStatus(agent: "antigravity", status: status, installed: status == .installed, upToDate: status == .installed,
                             file: "/Users/me/.gemini/config/hooks.json", exists: status != .notInstalled, dirExists: true,
                             error: status == .conflict ? "another hook named clotho is already there" : nil),
             AgentHookStatus(agent: "copilot", status: .outdated, installed: true, upToDate: false, file: "/Users/me/.copilot/hooks/clotho.json", exists: true, dirExists: true)]
        }
        // What each state's row says and offers. The conflict's words are the app's own (HookLine).
        let conflict = HookLine(agent: "antigravity", state: .conflict, file: "/Users/me/.gemini/config/hooks.json").caption
        let states: [(name: String, status: AgentHookStatus.Status, caption: String, install: String?, remove: String?)] = [
            ("not-installed", .notInstalled, "Not installed", "Install", nil),
            ("installed", .installed, "Installed", nil, "Remove"),
            ("conflict", .conflict, conflict, nil, nil),
        ]
        XCTAssertTrue(app.store.features.contains(.hooks), "the status comes from the RPC")
        for mode in [Theme.Mode.light, .dark] {
            app.setAppearance(mode)
            try await settle()
            for state in states {
                fake.setHooks(hooks(antigravity: state.status))
                app.setUpAgentHooks(on: local)
                let sheet = try XCTUnwrap(app.window.attachedSheet as? AgentHooksSheet)
                try await ChangesFixture.wait("the status, Antigravity \(state.name)") {
                    sheet.list.rows.count == 4 && sheet.list.rows[2].captionLabel.stringValue == state.caption && sheet.list.rows[3].installButton != nil
                }
                sheet.contentView?.layoutSubtreeIfNeeded()
                sheet.displayIfNeeded()
                let rows = sheet.list.rows
                XCTAssertEqual(rows.map(\.titleLabel.stringValue), ["Claude Code", "Codex", "Antigravity", "GitHub Copilot CLI"])
                XCTAssertEqual(rows.map(\.captionLabel.stringValue), ["Installed", "Installed (chained)", state.caption, "Update available"])
                XCTAssertEqual(rows[2].installButton?.title, state.install, state.name)
                XCTAssertEqual(rows[2].removeButton?.title, state.remove, state.name)
                XCTAssertNotNil(rows[2].icon.image)
                let content = try XCTUnwrap(sheet.contentView)
                for row in rows {
                    XCTAssertTrue(content.bounds.contains(row.convert(row.bounds, to: content)), "the row is inside the sheet, \(state.name)")
                    for label in [row.titleLabel, row.captionLabel] {
                        XCTAssertTrue(row.bounds.contains(label.convert(label.bounds, to: row)), "\(label.stringValue) is inside its row, \(state.name)")
                    }
                }
                saveSnapshot(of: content, to: "\(folder)/agent-status-sheet-\(state.name)-\(mode.rawValue).png")
                app.window.endSheet(sheet)
                try await settle()
            }
        }

        // Settings > Machines: the Agent status row counts what is installed (the conflict isn't).
        XCTAssertEqual(MachinesSettingsController.hooksSummary(lines: app.agentHooks.lines[local], unanswered: false), "3 of 4 installed, 1 update available")
        app.showMachineManager(nil)
        let settings = try XCTUnwrap(app.settingsWindow)
        defer { settings.window?.close() }
        try await ChangesFixture.wait("the Agent status row") { settings.machines.hooksRow?.captionLabel?.stringValue == "3 of 4 installed, 1 update available" }
        for mode in [Theme.Mode.light, .dark] {
            app.setAppearance(mode)
            try await settle()
            // The appearance reloads Settings: the row is the one shown now.
            try await ChangesFixture.wait("the Agent status row, \(mode.rawValue)") {
                settings.machines.hooksRow?.captionLabel?.stringValue == "3 of 4 installed, 1 update available"
            }
            settings.fitWindowToTab(animate: false)
            let tab: NSView = settings.machines.view
            tab.layoutSubtreeIfNeeded()
            settings.window?.displayIfNeeded()
            let row = try XCTUnwrap(settings.machines.hooksRow)
            XCTAssertEqual(row.titleLabel.stringValue, "Agent status")
            XCTAssertTrue(tab.bounds.contains(row.convert(row.bounds, to: tab)), "the row is inside the tab")
            let button = try XCTUnwrap(row.control as? NSButton)
            XCTAssertTrue(row.bounds.contains(button.convert(button.bounds, to: row)), "the button is inside its row")
            saveSnapshot(of: row, to: "\(folder)/agent-status-settings-row-\(mode.rawValue).png")
            saveSnapshot(of: tab, to: "\(folder)/agent-status-settings-machines-\(mode.rawValue).png")
        }
    }

    static let plainAsk = "Approve Bash: touch `x_y` *now*"

    /// The daemon's `idle` and `plain_text` flags, close up, light and dark:
    /// - an idle Antigravity (its program runs with nothing going on): its pane's header ("Antigravity ·
    ///   Idle"), the sidebar with no inbox row for it, and its Tab with no mark;
    /// - a waiting Antigravity with its hook whose message is plain text: its inbox row, its pane's header
    ///   and its Overview card, the text as typed (the backticks and asterisks stay).
    func testIdleAndPlainTextSnapshotsForReview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        saved = ChangesFixture.prepare(features: "git.changes,agent.decide,agent.mute,peek")
        let savedAppearance = NSApp.appearance
        let savedMotion = AgentMarkView.reducesMotion
        AgentMarkView.reducesMotion = { true }
        // The images name a fixture's machine, not the Mac the test runs on.
        ComputerName.nameForTests = "macbook"
        let app = ChangesFixture.launch()
        defer {
            AgentMarkView.reducesMotion = savedMotion
            ChangesFixture.quit(app)
            ComputerName.nameForTests = nil
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
        }
        try await ChangesFixture.wait("a workspace") { app.store.focusedWorkspace != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let first = app.store.state.workspaces.map(\.id)
        let now = Date().timeIntervalSince1970
        let local = AppDelegate.localKey
        let created = try await fake.createWorkspace(name: "agents", spawn: SpawnOptions(command: ["/bin/zsh", "-f"], cwd: "/tmp"))
        for id in first { try await fake.closeWorkspace(id) }
        let second = try await fake.createTab(in: created.workspace, spawn: SpawnOptions(command: ["/bin/sleep", "600"], cwd: "/tmp"))
        try await fake.renameTab(created.tab, title: "agy")
        try await fake.renameTab(second.tab, title: "approve")
        let idlePane = created.pane, waitPane = second.pane
        let idleKey = PaneKey(machine: local, pane: idlePane), waitKey = PaneKey(machine: local, pane: waitPane)
        app.window.setContentSize(NSSize(width: 1280, height: 800))
        app.sidebarWidth.constant = 260
        func settle() async throws {
            try await Task.sleep(nanoseconds: 150_000_000)
            app.window.contentView?.layoutSubtreeIfNeeded()
            app.window.displayIfNeeded()
        }
        func look(_ mode: Theme.Mode) async throws {
            app.setAppearance(mode)
            try await settle()
            app.appearanceChanged()
            try await settle()
        }

        // The idle Antigravity alone: a done the daemon marks idle, with no attention.
        var idle = AgentInfo(kind: "antigravity", state: .done, source: "osc", since: now - 240, attention: false)
        idle.idle = true
        fake.setAgent(idlePane, idle)
        try await fake.focus(.pane(idlePane))
        try await ChangesFixture.wait("the idle agent in its pane's header") {
            app.store.focusedPane?.id == idlePane && app.paneHosts[idleKey]?.chrome.agent?.isIdle == true
        }
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let host = try XCTUnwrap(app.paneHosts[idleKey])
            XCTAssertEqual(host.header.chip.text, "Antigravity \u{00B7} Idle")
            XCTAssertEqual(host.header.chip.symbol, "atom")
            XCTAssertNil(host.header.chip.mark)
            XCTAssertEqual(host.header.chip.accessibilityLabel(), "Antigravity: Idle")
            XCTAssertTrue(host.header.bounds.contains(host.header.chip.frame))
            XCTAssertTrue(host.outline.isHidden, "no amber outline")
            XCTAssertNil(host.askBar)
            saveCloseUp(of: host.header, in: app.container, to: "\(folder)/antigravity-idle-header-\(mode.rawValue).png")

            XCTAssertTrue(app.sidebar.agentRows.isEmpty, "no inbox row for an idle agent")
            XCTAssertNil(app.agentMark(machine: local, panes: [idlePane, waitPane]), "and no mark on its Workspace")
            saveCloseUp(of: app.sidebar, in: app.container, to: "\(folder)/antigravity-idle-sidebar-\(mode.rawValue).png")

            let tab = try XCTUnwrap(app.tabBar.tabItems.first { $0.label.stringValue == "agy" }, "its Tab")
            XCTAssertTrue(tab.descendants(of: AgentMarkView.self).isEmpty, "no mark on its Tab")
            XCTAssertNil(app.agentMark(machine: local, panes: [idlePane]))
            saveCloseUp(of: tab, in: app.container, to: "\(folder)/antigravity-idle-tab-\(mode.rawValue).png")
        }

        // A waiting Antigravity with its hook, whose message the daemon marks plain text.
        var wait = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: Self.plainAsk, since: now - 95, attention: true)
        wait.plainText = true
        fake.setAgent(waitPane, wait)
        try await fake.focus(.pane(waitPane))
        try await ChangesFixture.wait("the waiting agent in its pane's header") {
            app.store.focusedPane?.id == waitPane && app.paneHosts[waitKey]?.chrome.agent?.drawsPlainText == true
                && app.sidebar.agentRows.count == 1
        }
        XCTAssertEqual(app.store.state.pane(waitPane)?.agent?.inboxText, Self.plainAsk)
        XCTAssertEqual(app.store.state.pane(waitPane)?.agent?.plainMessage, Self.plainAsk)
        let overview: OverviewView = app.overview
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            XCTAssertEqual(app.sidebar.agentRows.count, 1, "the waiting one's row alone")
            let row = try XCTUnwrap(app.sidebar.agentRows.first)
            XCTAssertEqual(row.summary.stringValue, Self.plainAsk, "the row shows the text as typed")
            XCTAssertNotNil(row.kindGlyph.image)
            saveCloseUp(of: row, in: app.container, to: "\(folder)/antigravity-plain-wait-inbox-row-\(mode.rawValue).png")

            let host = try XCTUnwrap(app.paneHosts[waitKey])
            XCTAssertEqual(host.header.chip.text, "Antigravity \u{00B7} Needs you")
            XCTAssertEqual(host.header.chip.mark, .needsYou)
            XCTAssertTrue(host.header.bounds.contains(host.header.chip.frame))
            XCTAssertNil(host.askBar, "no request, no ask bar")
            saveCloseUp(of: host.header, in: app.container, to: "\(folder)/antigravity-plain-wait-header-\(mode.rawValue).png")

            app.showOverview()
            try await ChangesFixture.wait("the card, \(mode.rawValue)") { overview.cardViews[waitKey] != nil }
            try await settle()
            XCTAssertNil(overview.cardViews[idleKey], "no card for the idle agent")
            XCTAssertEqual(overview.cardViews.count, 1)
            let card = try XCTUnwrap(overview.cardViews[waitKey])
            XCTAssertEqual(card.message.stringValue, Self.plainAsk, "the card shows the text as typed")
            XCTAssertTrue(card.sub.stringValue.contains("Antigravity"), card.sub.stringValue)
            XCTAssertTrue(card.sub.stringValue.contains("macbook"), card.sub.stringValue)
            XCTAssertNotNil(card.kindGlyph.image)
            saveCloseUp(of: card, in: app.container, to: "\(folder)/antigravity-plain-wait-overview-card-\(mode.rawValue).png")
            app.closeOverview()
            try await settle()
        }
    }

    /// `view`'s part of a picture of `root` (the window's content). A view under flipped ancestors comes
    /// out upside down when its layer is drawn alone, so the whole is drawn and cut.
    private func saveCloseUp(of view: NSView, in root: NSView, to path: String) {
        let whole = path + ".whole.png"
        saveSnapshot(of: root, to: whole)
        defer { try? FileManager.default.removeItem(atPath: whole) }
        guard let data = FileManager.default.contents(atPath: whole), let image = NSBitmapImageRep(data: data)?.cgImage,
              root.bounds.width > 0 else { return XCTFail("no picture of the window for \(path)") }
        let scale = CGFloat(image.width) / root.bounds.width
        var rect = view.convert(view.bounds, to: root)
        if !root.isFlipped { rect.origin.y = root.bounds.height - rect.maxY }
        let cut = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let part = image.cropping(to: cut) else { return XCTFail("\(path): the view is outside the window") }
        try? NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
