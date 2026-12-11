import ClothoKit
import SwiftUI
import UIKit
import WidgetKit
import XCTest
@testable import Clotho

/// Unit tests covering Phase 2 & Phase 3 iOS features:
/// - Diff syntax & intra-line word-diff attribution + Diff-to-Agent commenting
/// - Worktree branch validation & folder preview
/// - Briefing Mode turn fallback & SafeMarkdown rendering (including OSC plain-text & URL scheme filtering)
/// - Triage Deck queue ordering & skip cycling
/// - Curated ClothoTheme presets & Follow Appearance compatibility
/// - Extended AgentsSummary optional fields & NeedsYouView sizes (.accessoryInline, .systemLarge)
/// - iPad SplitPaneMath layout overrides & directional neighbor navigation
/// - Action Button / Siri AppIntents URL parsing
@MainActor
final class Phase23Tests: XCTestCase {
    // MARK: - Git Diff Formatting & Commenting

    func testDiffLineFormatterSanitizesAndHighlightsSafely() {
        // Contains ANSI escape, bidi override, and emoji surrogate pair to verify UTF-16 safety.
        let line = "let msg = \"hello \u{1F680} \u{1B}[31m\u{202E}world\" // comment"
        let attr = DiffLineFormatter.attributed(line: line, path: "Sources/App.swift")
        let rendered = String(attr.characters)
        XCTAssertTrue(rendered.contains("\u{241B}"), "ESC must be pictured via DiffText.display")
        XCTAssertTrue(rendered.contains("<U+202E>"), "bidi override must be pictured")
        XCTAssertFalse(rendered.contains("\u{202E}"))
    }

    func testUnifiedWordHighlightsPairRemovedAndAddedRuns() {
        let lines: [GitDiff.Line] = [
            .init(kind: .context, old: 1, new: 1, text: "func greet() {"),
            .init(kind: .removed, old: 2, new: nil, text: "    let value = 10"),
            .init(kind: .added, old: nil, new: 2, text: "    let value = 42"),
            .init(kind: .context, old: 3, new: 3, text: "}"),
        ]
        let highlights = DiffLineFormatter.unifiedWordHighlights(for: lines)
        XCTAssertNotNil(highlights[1])
        XCTAssertNotNil(highlights[2])
        XCTAssertNil(highlights[0])
        XCTAssertNil(highlights[3])
    }

    func testDiffCommentTargetReferenceBadge() {
        let range = DiffCommentTarget(path: "src/auth.rs", startLine: 42, endLine: 50, preview: nil)
        XCTAssertEqual(range.referenceBadge, "@src/auth.rs:L42-L50")
        let single = DiffCommentTarget(path: "src/auth.rs", startLine: 42, endLine: 42, preview: nil)
        XCTAssertEqual(single.referenceBadge, "@src/auth.rs:L42")
        let formatted = DiffCommentFormatter.format(path: "src/auth.rs", startLine: 42, endLine: 50, note: "Check nil token")
        XCTAssertEqual(formatted, "@src/auth.rs:L42-L50: Check nil token")
    }

    // MARK: - Worktree Helpers

    func testWorktreeValidationAndFolderPreview() {
        XCTAssertTrue(WorktreeLaunchOption.isValidBranchName("feat/phase-2"))
        XCTAssertTrue(WorktreeLaunchOption.isValidBranchName("fix_123.test"))
        XCTAssertFalse(WorktreeLaunchOption.isValidBranchName(""))
        XCTAssertFalse(WorktreeLaunchOption.isValidBranchName("-flag"))
        XCTAssertFalse(WorktreeLaunchOption.isValidBranchName("a..b"))
        XCTAssertFalse(WorktreeLaunchOption.isValidBranchName("feat/"))
        XCTAssertFalse(WorktreeLaunchOption.isValidBranchName("bad space"))
        XCTAssertEqual(WorktreeLaunchOption.folderPreview(repo: "clotho", branchName: "feat/auth"), "clotho-feat-auth")
        XCTAssertNil(WorktreeLaunchOption.shell.command)
        XCTAssertEqual(WorktreeLaunchOption.claude.command, "claude")
        XCTAssertEqual(WorktreeLaunchOption.codex.command, "codex")
    }

    // MARK: - Briefing Mode & SafeMarkdown

    func testSafeMarkdownLinksFilterUnsafeSchemes() {
        let inlines = SafeMarkdown.parseInlines("[Safe](https://example.com) and [Bad](javascript:alert(1)) and [File](file:///etc/passwd)")
        let attr = SafeMarkdownView.attributedInlines(inlines)
        var links: [URL] = []
        for run in attr.runs {
            if let url = run.link { links.append(url) }
        }
        XCTAssertEqual(links, [URL(string: "https://example.com")!])
    }

    func testBriefingFallbackRespectsOscPlainTextOnly() {
        let osc = AgentInfo(kind: "other", state: .done, source: "osc", message: "**Bold** [link](https://example.com)", attention: true)
        let cards = PaneBriefingView.fallbackCards(for: osc, plainTextOnly: true)
        XCTAssertEqual(cards.count, 1)
        // Plain text mode keeps literal markdown characters as `.text` without parsing links or bold.
        XCTAssertEqual(cards[0].replyBlocks, [.paragraph([.text("**Bold** [link](https://example.com)")])])
    }

    // MARK: - Triage Deck Ordering

    func testTriageDeckOrderPrioritizesLongestWaitAndCyclesSkips() {
        let machine = UUID()
        func makeRow(pane: PaneID, state: AgentInfo.State, since: Double, needsUser: Bool?) -> AgentRow {
            let info = AgentInfo(kind: "claude", state: state, source: "hook", message: "msg \(pane)",
                                 since: since, attention: state != .running, needsUser: needsUser)
            return AgentRow(machineID: machine, machineName: "devbox", pane: pane, tab: 1,
                            workspace: "Main", title: "Tab \(pane)", info: info)
        }
        let oldest = makeRow(pane: 1, state: .waiting, since: 100, needsUser: true)
        let newer = makeRow(pane: 2, state: .waiting, since: 200, needsUser: true)
        let done = makeRow(pane: 3, state: .done, since: 50, needsUser: false)
        let running = makeRow(pane: 4, state: .running, since: 10, needsUser: nil)

        let initial = TriageDeckOrder.queue(from: [newer, done, running, oldest], skippedIDs: [])
        XCTAssertEqual(initial.map(\.pane), [1, 2], "only Needs you rows, longest wait first")

        let afterSkipFirst = TriageDeckOrder.queue(from: [newer, done, running, oldest], skippedIDs: [oldest.id])
        XCTAssertEqual(afterSkipFirst.map(\.pane), [2, 1], "skipped row moves to end")

        let afterSkipBoth = TriageDeckOrder.queue(from: [newer, done, running, oldest], skippedIDs: [oldest.id, newer.id])
        XCTAssertEqual(afterSkipBoth.map(\.pane), [1, 2], "skip order preserved when all cycled")
    }

    // MARK: - Curated ClothoTheme Presets

    func testThemeChoiceFollowsAppearanceAndCuratedPresets() {
        let lightTraits = UITraitCollection(userInterfaceStyle: .light)
        let darkTraits = UITraitCollection(userInterfaceStyle: .dark)

        // Follow Appearance matches AppearanceUITests (#F7F7F5 light, #1D2022 dark).
        XCTAssertEqual(ThemeChoice.resolveTheme(for: lightTraits, choice: .followAppearance).palette.background, 0xF7F7F5)
        XCTAssertEqual(ThemeChoice.resolveTheme(for: darkTraits, choice: .followAppearance).palette.background, 0x1D2022)

        // Curated presets override system appearance deterministically and produce matching TerminalColors.
        let tokyo = ThemeChoice.resolveTheme(for: lightTraits, choice: .tokyoNight)
        XCTAssertEqual(tokyo.id, .tokyoNight)
        XCTAssertEqual(tokyo.palette.background, 0x1A1B26)
        XCTAssertEqual(tokyo.terminalColors, TerminalColors(tokyo.palette))

        let mocha = ThemeChoice.resolveTheme(for: lightTraits, choice: .catppuccinMocha)
        XCTAssertEqual(mocha.palette.background, 0x1E1E2E)

        let solarized = ThemeChoice.resolveTheme(for: darkTraits, choice: .solarizedDark)
        XCTAssertEqual(solarized.palette.background, 0x002B36)

        let hc = ThemeChoice.resolveTheme(for: lightTraits, choice: .highContrast)
        XCTAssertEqual(hc.palette.background, 0x000000)
        XCTAssertEqual(hc.palette.foreground, 0xFFFFFF)
    }

    // MARK: - Extended AgentsSummary & NeedsYouWidget Sizes

    func testExtendedAgentsSummaryRoundTripsAndRendersInlineAndLarge() throws {
        let now = Date(timeIntervalSince1970: 1_761_512_345)
        let machine = UUID(uuidString: "00000000-0000-0000-0000-00000000C10D")!
        let agent = AgentsSummary.Agent(
            machine: machine,
            machineName: "devbox",
            pane: 7,
            workspace: "Clotho",
            kind: "claude",
            state: "waiting",
            since: now.timeIntervalSince1970 - 120,
            needsUser: true,
            headline: "Allow `cargo test --release`?\u{1B}[31m",
            tabTitle: "phase-2",
            changes: "+42 \u{2212}8 · 3f"
        )
        let encoded = try JSONEncoder().encode(agent)
        let decoded = try JSONDecoder().decode(AgentsSummary.Agent.self, from: encoded)
        XCTAssertEqual(decoded, agent)

        // Headline sanitization via DiffText.display + inline ticker wording.
        let ticker = NeedsYouView.inlineTicker(decoded, totalNeeding: 3)
        XCTAssertTrue(ticker.hasPrefix("✋ Claude:"))
        XCTAssertTrue(ticker.hasSuffix("(+2)"))
        XCTAssertFalse(ticker.contains("\u{1B}"))

        let summary = AgentsSummary(updated: now.timeIntervalSince1970, agents: [
            decoded,
            .init(machine: machine, machineName: "devbox", pane: 8, workspace: "Clotho", kind: "codex", state: "done",
                  since: now.timeIntervalSince1970 - 300, needsUser: false, headline: "Added 12 unit tests", tabTitle: "tests", changes: "+90 −4 · 2f"),
        ])
        let entry = NeedsYouEntry(date: now, summary: summary)

        for (family, size) in [(WidgetFamily.accessoryInline, CGSize(width: 240, height: 28)),
                               (.systemLarge, CGSize(width: 364, height: 382))] {
            let view = NeedsYouView(entry: entry, family: family)
                .padding(family == .systemLarge ? 16 : 2)
                .frame(width: size.width, height: size.height)
                .background(Color(.secondarySystemBackground))
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage, "failed to render \(family)")
            XCTAssertEqual(image.size, size)
        }
    }

    // MARK: - iPad Multi-Pane Split Math

    func testSplitPaneMathOverridesAndDirectionalNeighbors() {
        // 2x2 split grid:
        // [ 1 | 2 ]
        // [ 3 | 4 ]
        let layout: Layout = .split(
            id: 10,
            axis: .vertical,
            ratio: 0.5,
            a: .split(id: 11, axis: .horizontal, ratio: 0.5, a: .pane(1), b: .pane(2)),
            b: .split(id: 12, axis: .horizontal, ratio: 0.5, a: .pane(3), b: .pane(4))
        )

        XCTAssertEqual(SplitPaneMath.neighbor(of: 1, toward: .right, in: layout), 2)
        XCTAssertEqual(SplitPaneMath.neighbor(of: 1, toward: .down, in: layout), 3)
        XCTAssertNil(SplitPaneMath.neighbor(of: 1, toward: .left, in: layout))
        XCTAssertNil(SplitPaneMath.neighbor(of: 1, toward: .up, in: layout))
        XCTAssertEqual(SplitPaneMath.neighbor(of: 4, toward: .left, in: layout), 3)
        XCTAssertEqual(SplitPaneMath.neighbor(of: 4, toward: .up, in: layout), 2)

        let overridden = SplitPaneMath.applying(overrides: [11: 0.7], to: layout)
        let frames = overridden.frames(in: CGRect(x: 0, y: 0, width: 1006, height: 606), divider: 6)
        XCTAssertEqual(frames.panes[1]?.width ?? 0, 700, accuracy: 2)
        XCTAssertEqual(frames.panes[2]?.width ?? 0, 300, accuracy: 2)
    }

    // MARK: - AppIntents & Deep-Link URL Routing

    func testClothoAppActionURLParsing() {
        let machine = UUID()
        XCTAssertEqual(
            ClothoAppAction.parse(url: URL(string: "clotho://pane/\(machine.uuidString)/42")!),
            .openPane(machine: machine, pane: 42)
        )
        XCTAssertEqual(
            ClothoAppAction.parse(url: URL(string: "clotho://resolve/\(machine.uuidString)/9")!),
            .resolveAgent(machine: machine, pane: 9)
        )
        XCTAssertEqual(ClothoAppAction.parse(url: URL(string: "clotho://agents")!), .checkAgents)
        XCTAssertEqual(ClothoAppAction.parse(url: URL(string: "clotho://pinned")!), .openPinnedAgent)
        XCTAssertNil(ClothoAppAction.parse(url: URL(string: "https://example.com/pane/1/2")!))
        XCTAssertNil(ClothoAppAction.parse(url: URL(string: "clotho://resolve/not-a-uuid/9")!))
    }
}
