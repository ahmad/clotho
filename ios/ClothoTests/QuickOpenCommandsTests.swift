import ClothoKit
import XCTest
@testable import Clotho

/// Quick open's ">" commands on iOS: which ones the phone offers, and the row each one acts on.
@MainActor
final class QuickOpenCommandsTests: XCTestCase {
    private let key = UUID().uuidString

    private var state: ModelState {
        ModelState(workspaces: [
            Workspace(id: 1, name: "api", tabs: [Tab(id: 10, activePane: 100, layout: .pane(100)),
                                                 Tab(id: 11, activePane: 110, layout: .split(id: 1, axis: .horizontal, ratio: 0.5, a: .pane(110), b: .pane(111)))]),
            Workspace(id: 2, name: "web", tabs: []),
        ])
    }

    func testPlaceOfEachRow() {
        XCTAssertEqual(place(.tab(machine: key, 11)).workspace, 1)
        XCTAssertEqual(place(.tab(machine: key, 11)).tab, 11)
        XCTAssertEqual(place(.workspace(machine: key, 2)).workspace, 2)
        XCTAssertNil(place(.workspace(machine: key, 2)).tab, "a workspace row has no tab")
        XCTAssertEqual(place(.agent(machine: key, pane: 111)).tab, 11, "an agent's own tab")
        XCTAssertEqual(place(.agent(machine: key, pane: 111)).workspace, 1)
        XCTAssertEqual(place(.machine(key)).workspace, 2, "a machine: its current workspace")
        XCTAssertNil(place(.tab(machine: key, 99)).workspace, "a tab that went away")
    }

    private func place(_ node: CommandTree.Node) -> (workspace: WorkspaceID?, tab: TabID?) {
        QuickOpenCommands.place(node, state: state, focusedWorkspace: 2)
    }

    /// The phone has no Settings window or sidebar to toggle, and no machine switch yet.
    func testThePhoneLeavesOutWhatItDoesntHave() {
        let context = CommandContext(machine: key, machineName: "devbox", workspace: 1, workspaceName: "api", tab: 10, tabName: "zsh",
                                     connected: true, enabled: true, isLocal: false, unreachable: true, canOpenBeside: true)
        let ids = Set(CommandList.items(for: context, supported: QuickOpenCommands.supported).map(\.id))
        XCTAssertTrue(ids.isDisjoint(with: [.settings, .toggleSidebar, .machineOn, .machineOff]))
        XCTAssertTrue(ids.isSuperset(of: [.newTab, .rename, .moveTab, .openBeside, .closeTab, .claudeHere, .files, .reconnect]))
    }

    func testEveryCommandHasASymbol() {
        for id in CommandListItem.ID.allCases {
            XCTAssertNotNil(UIImage(systemName: QuickOpenCommands.symbol(for: id)), id.rawValue)
        }
        for launch in CommandList.allAgentLaunches {
            XCTAssertNotNil(UIImage(systemName: QuickOpenCommandRow.launch(launch).symbol), launch.kind)
        }
    }

    private var live: CommandContext {
        CommandContext(machine: key, machineName: "devbox", workspace: 1, workspaceName: "api", tab: 10, tabName: "zsh",
                       connected: true, enabled: true, isLocal: false, unreachable: true, canOpenBeside: true)
    }

    private func launches(_ rows: [QuickOpenCommandRow]) -> [(index: Int, launch: CommandList.AgentLaunch)] {
        rows.enumerated().compactMap { index, row in
            if case .launch(let launch) = row { return (index, launch) }
            return nil
        }
    }

    /// The phone starts the agents ClothoKit lists, where Claude Here and Codex Here stood.
    func testAgentLaunchesAreClothoKits() {
        let rows = QuickOpenCommands.rows(for: live)
        let found = launches(rows)
        XCTAssertEqual(found.map { $0.launch.title }, CommandList.allAgentLaunches.map(\.title))
        XCTAssertEqual(found.map { $0.index }, Array((found.first?.index ?? 0)..<(found.first?.index ?? 0) + found.count), "in one run")
        let ids: [CommandListItem.ID] = rows.compactMap { row in
            if case .item(let item) = row { return item.id }
            return nil
        }
        XCTAssertFalse(ids.contains(.claudeHere) || ids.contains(.codexHere), "the launches stand in for the two old commands")
        XCTAssertEqual(rows.map(\.title).filter { $0 == "Claude Here" || $0 == "Codex Here" }.count, 2, "each only once")
        // Resume Last Claude follows the launches, as it followed Codex Here.
        let next = rows[(found.last?.index ?? 0) + 1]
        XCTAssertEqual(next.id, "legacy.\(CommandListItem.ID.resumeClaude.rawValue)")
        XCTAssertEqual(next.title, "Resume Last Claude in This Folder")
        // The rest is ClothoKit's list, in its order.
        let all = CommandList.items(for: live, supported: QuickOpenCommands.supported).map(\.id)
        XCTAssertEqual(ids, all.filter { $0 != .claudeHere && $0 != .codexHere })
    }

    func testAntigravityHereAndNoGeminiHere() {
        let rows = QuickOpenCommands.rows(for: live)
        let antigravity = rows.first { $0.title == "Antigravity Here" }
        XCTAssertEqual(antigravity?.id, "agent.antigravity")
        XCTAssertEqual(antigravity?.symbol, "atom")
        XCTAssertFalse(rows.contains { $0.title == "Gemini Here" })
        XCTAssertFalse(rows.contains { $0.id == "agent.gemini" })
        let matched = CommandList.matching(rows, query: "agy", title: \.title, keywords: \.keywords)
        XCTAssertEqual(matched.map(\.title), ["Antigravity Here"], "its command's name finds it")
        XCTAssertEqual(CommandList.matching(rows, query: "anti", title: \.title, keywords: \.keywords).first?.title, "Antigravity Here")
    }

    func testNoLaunchesWithoutAWorkspace() {
        let machineOnly = CommandContext(machine: key, machineName: "devbox", connected: true, enabled: true, isLocal: false)
        XCTAssertTrue(launches(QuickOpenCommands.rows(for: machineOnly)).isEmpty)
        XCTAssertFalse(QuickOpenCommands.rows(for: machineOnly).isEmpty, "the machine's own commands stay")
        var off = live
        off.connected = false
        XCTAssertTrue(launches(QuickOpenCommands.rows(for: off)).isEmpty, "nor on a machine that isn't connected")
        XCTAssertTrue(launches(QuickOpenCommands.rows(for: CommandContext(connected: false))).isEmpty)
    }

    func testRowIDsAreUnique() {
        let ids = QuickOpenCommands.rows(for: live).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }
}
