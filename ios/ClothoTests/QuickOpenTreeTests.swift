import ClothoKit
import SwiftUI
import UIKit
import XCTest
@testable import Clotho

/// Quick open's tree on iOS: the outline it builds from the machines' models, and where each row goes.
/// (The tree's own rules are ClothoKit's CommandTreeTests.)
final class QuickOpenTreeTests: XCTestCase {
    private let mac = UUID()
    private let away = UUID()

    private func tab(_ id: TabID, panes: [PaneID], active: PaneID? = nil) -> ClothoKit.Tab {
        let layout = panes.dropFirst().reduce(Layout.pane(panes[0])) { .split(id: SplitID($1), axis: .horizontal, ratio: 0.5, a: $0, b: .pane($1)) }
        return ClothoKit.Tab(id: id, activePane: active ?? panes[0], layout: layout)
    }

    private var state: ModelState {
        ModelState(workspaces: [
            Workspace(id: 1, name: "api", tabs: [tab(10, panes: [100]), tab(11, panes: [110, 111], active: 111)], activeTab: 11),
            Workspace(id: 2, name: "web", tabs: [tab(20, panes: [200])]),
        ])
    }

    private func agent(_ machine: UUID, pane: PaneID, _ state: AgentInfo.State, attention: Bool?) -> AgentRow {
        AgentRow(machineID: machine, machineName: "m", pane: pane, tab: 10, workspace: "api", title: "t",
                 info: AgentInfo(kind: "claude", state: state, source: "hook", attention: attention))
    }

    func testOutlineKeepsTheOrderAndLeavesOfflineMachinesEmpty() {
        let outline = QuickOpenTree.outline([(mac, state), (away, nil)], agents: [])
        XCTAssertEqual(outline.machines.map(\.key), [mac.uuidString, away.uuidString])
        XCTAssertEqual(outline.machines[0].workspaces?.map(\.id), [1, 2])
        XCTAssertEqual(outline.machines[0].workspaces?[0].tabs, [10, 11])
        XCTAssertNil(outline.machines[1].workspaces, "a machine that isn't connected has nothing yet; a tap connects it")
    }

    func testNeedsYouIsWaitingOrErrorWithAttention() {
        let agents = [agent(mac, pane: 100, .waiting, attention: true), agent(mac, pane: 110, .error, attention: true),
                      agent(mac, pane: 111, .waiting, attention: false), agent(mac, pane: 200, .done, attention: true),
                      agent(UUID(), pane: 5, .waiting, attention: true)]
        let outline = QuickOpenTree.outline([(mac, state)], agents: agents)
        XCTAssertEqual(outline.needsYou.map(\.pane), [100, 110], "answered, finished and unknown machines' agents stay out")
        XCTAssertEqual(outline.needsYou.map(\.machine), [mac.uuidString, mac.uuidString])
    }

    func testRoutes() {
        let key = mac.uuidString
        XCTAssertEqual(QuickOpenTree.route(.tab(machine: key, 11), state: state), .pane(mac, 11, 111), "a tab at its active pane")
        XCTAssertEqual(QuickOpenTree.route(.workspace(machine: key, 1), state: state), .pane(mac, 11, 111), "a workspace at its last active tab")
        XCTAssertEqual(QuickOpenTree.route(.workspace(machine: key, 2), state: state), .pane(mac, 20, 200), "no active tab: its first")
        XCTAssertEqual(QuickOpenTree.route(.agent(machine: key, pane: 110), state: state), .pane(mac, 11, 110), "an agent's own pane")
        XCTAssertEqual(QuickOpenTree.route(.machine(key), state: state), .machine(mac))
        XCTAssertNil(QuickOpenTree.route(.tab(machine: key, 99), state: state), "a tab that closed meanwhile")
        XCTAssertNil(QuickOpenTree.route(.tab(machine: "not a uuid", 10), state: state))
    }

    /// The whole path from models to rows: the tree opens on the current workspace, and a tap on a workspace
    /// goes where the Mac would.
    func testTreeFromTheOutline() {
        let outline = QuickOpenTree.outline([(mac, state), (away, nil)], agents: [agent(mac, pane: 200, .waiting, attention: true)])
        var tree = CommandTree(outline: outline, machine: mac.uuidString, workspace: 1, tab: 11)
        XCTAssertEqual(tree.rows.map(\.node), [.agent(machine: mac.uuidString, pane: 200), .workspace(machine: mac.uuidString, 1),
                                               .tab(machine: mac.uuidString, 10), .tab(machine: mac.uuidString, 11),
                                               .workspace(machine: mac.uuidString, 2)])
        tree.showMachines()
        XCTAssertEqual(tree.rows.filter { $0.section == .tree }.map(\.node), [.machine(mac.uuidString), .machine(away.uuidString)])
        tree.select(2)
        XCTAssertEqual(tree.activate(), .connect(away.uuidString))
    }

    /// Row titles share a left edge: every symbol a row can show fits the one symbol column, at the default
    /// text size and at every other up to the largest accessibility size (the column scales with body text,
    /// as the symbols do). A fixed 24 pt column, or one that grows per row, let "laptopcomputer" push its own
    /// title right of the others.
    func testEverySymbolFitsTheSymbolColumn() throws {
        let categories: [UIContentSizeCategory] = [
            .extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge, .extraExtraExtraLarge,
            .accessibilityMedium, .accessibilityLarge, .accessibilityExtraLarge, .accessibilityExtraExtraLarge,
            .accessibilityExtraExtraExtraLarge,
        ]
        for category in categories {
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            // What @ScaledMetric(relativeTo: .body) gives the column at this size.
            let column = UIFontMetrics(forTextStyle: .body).scaledValue(for: QuickOpenSymbol.columnWidth, compatibleWith: traits)
            let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
            for name in QuickOpenSymbol.symbols {
                let image = try XCTUnwrap(UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(font: font)), name)
                XCTAssertLessThanOrEqual(image.size.width, column,
                                         "\(name) is \(image.size.width) pt wide in a \(column) pt column at \(category.rawValue)")
            }
        }
    }

    /// The size a row's label takes when offered `width`, at a text size.
    @MainActor private func labelSize(symbol: String, title: String, subtitle: String? = "Connected", at size: DynamicTypeSize,
                                      width: CGFloat = 2000) -> CGSize {
        let label = QuickOpenRowLabel(symbol: symbol, title: Text(title), subtitle: subtitle)
            .environment(\.dynamicTypeSize, size)
        return UIHostingController(rootView: label).sizeThatFits(in: CGSize(width: width, height: 10_000))
    }

    /// Every row's title starts at the same place, whatever its symbol, at every text size: the label is the
    /// symbol column, a gap and the title, so with one title its width is the same for every symbol. With a
    /// column that grew per row (`minWidth`), the laptop's label was wider: its title started further right.
    @MainActor func testTitlesStartAtTheSamePlaceWhateverTheSymbol() {
        for size in DynamicTypeSize.allCases {
            let widths = QuickOpenSymbol.symbols.map { labelSize(symbol: $0, title: "Platform", at: size).width }
            let first = widths[0]
            XCTAssertGreaterThan(first, 0)
            for (symbol, width) in zip(QuickOpenSymbol.symbols, widths) {
                XCTAssertEqual(width, first, accuracy: 0.01, "\(symbol)'s title starts \(width - first) pt off at \(size)")
            }
        }
        // And the column grows with the text: the same label is wider at a larger size by more than its text grew.
        let small = labelSize(symbol: "terminal", title: "", subtitle: nil, at: .large).width
        let large = labelSize(symbol: "terminal", title: "", subtitle: nil, at: .accessibility5).width
        XCTAssertEqual(small, QuickOpenSymbol.columnWidth + 12, accuracy: 1)
        XCTAssertGreaterThan(large, 2 * small)
    }

    /// At the accessibility sizes a title that doesn't fit one line wraps instead of truncating ("Local…");
    /// at the usual sizes it stays on one line.
    @MainActor func testTitleWrapsAtAccessibilitySizesOnly() {
        // The row's width on an iPhone, less the list's margins and the chevron.
        let width: CGFloat = 300
        for size in [DynamicTypeSize.accessibility3, .accessibility5] {
            let one = labelSize(symbol: "laptopcomputer", title: "Lo", subtitle: nil, at: size, width: width).height
            let long = labelSize(symbol: "laptopcomputer", title: "Local Mac (dev)", subtitle: nil, at: size, width: width).height
            XCTAssertGreaterThan(long, 1.8 * one, "the title didn't wrap at \(size)")
        }
        let one = labelSize(symbol: "laptopcomputer", title: "Lo", subtitle: nil, at: .large, width: 120).height
        let long = labelSize(symbol: "laptopcomputer", title: "A Tab with a long title that can't fit", subtitle: nil, at: .large, width: 120).height
        XCTAssertEqual(long, one, accuracy: 0.5, "one line at the default size")
    }
}
