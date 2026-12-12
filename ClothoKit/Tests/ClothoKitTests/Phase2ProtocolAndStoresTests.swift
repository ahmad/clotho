import XCTest
@testable import ClothoFake
@testable import ClothoKit

/// Unit and fake-backend tests for Phase 2 (`clothod 0.1.35`) protocol models, stores,
/// `SafeMarkdown`, `DiffCommentFormatter`, `DiffSyntaxTokenizer`, `DiffWordDiff`,
/// `ChangesStore`, `OverviewStore`, `AgentBriefingStore`, `ClothoTheme`, and `CommandList`.
final class Phase2ProtocolAndStoresTests: XCTestCase {
    // MARK: 0.1.35 Protocol Decoding & Features

    func testHelloFeaturesAndModelsDecode0135() throws {
        let features: [Hello.Feature] = [.agentTurns, .paneCommands, .gitV2, .searchAll]
        XCTAssertEqual(features.map(\.rawValue), ["agent.turns", "pane.commands", "git.v2", "search.all"])

        let agentJSON = """
        {"kind":"claude","state":"error","attention":true,"stalled":true,"tier":"action","message":"No output for 10m"}
        """
        let agent = try JSONDecoder().decode(AgentInfo.self, from: Data(agentJSON.utf8))
        XCTAssertTrue(agent.isStalled)
        XCTAssertEqual(agent.effectiveTier, .action)

        let turnsJSON = """
        {
          "pane": 7, "max": 50,
          "turns": [{
            "turn_id": 3, "session": "abc-123", "prompt": "Fix auth", "started_at": 1000.0, "ended_at": 1125.0,
            "state": "done", "tier": "review", "summary": "Fixed auth token refresh.",
            "full_reply": "## Fixed\\n- Updated `refresh()`",
            "tools": [{"name": "Edit", "input": "auth.swift", "ok": true, "ms": 42}, {"name": "Bash", "input": "swift test", "ok": false}],
            "diff_delta": {"files": 2, "added": 30, "removed": 5, "paths": ["auth.swift", "tests.swift"]}
          }],
          "active": null
        }
        """
        let turns = try JSONDecoder().decode(AgentTurnsResult.self, from: Data(turnsJSON.utf8))
        XCTAssertEqual(turns.pane, 7)
        XCTAssertEqual(turns.turns.count, 1)
        let t = try XCTUnwrap(turns.turns.first)
        XCTAssertEqual(t.turnId, 3)
        XCTAssertEqual(t.duration, 125.0)
        XCTAssertEqual(t.failedToolCount, 1)
        XCTAssertEqual(t.diffDelta?.compactText, "+30 \u{2212}5 · 2f")

        let cmdJSON = """
        {"pane": 7, "max": 500, "commands": [{"index": 1, "command": "cargo test", "started_at": 10.0, "ended_at": 22.0, "exit_code": 0, "row_start": 5, "row_end": 25}]}
        """
        let cmds = try JSONDecoder().decode(PaneCommandsResult.self, from: Data(cmdJSON.utf8))
        XCTAssertEqual(cmds.commands.first?.succeeded, true)
        XCTAssertEqual(cmds.commands.first?.duration, 12.0)

        let outJSON = """
        {"pane": 7, "index": 1, "command": "cargo test", "exit_code": 0, "output": "ok", "truncated": false, "evicted": false}
        """
        let out = try JSONDecoder().decode(CommandOutput.self, from: Data(outJSON.utf8))
        XCTAssertEqual(out.output, "ok")

        let commitsJSON = """
        {
          "root": "/repo", "branch": "feat", "head": "abcdef1", "base": "main", "merge_base": "1234567",
          "branch_only": true, "truncated": false,
          "commits": [{"sha": "abcdef1234567890abcdef1234567890abcdef12", "short_sha": "abcdef1", "subject": "Add feature", "author": "Dev", "authored_at": 1700000000}]
        }
        """
        let commits = try JSONDecoder().decode(GitCommitsResult.self, from: Data(commitsJSON.utf8))
        XCTAssertTrue(commits.branchOnly)
        XCTAssertEqual(commits.commits.first?.shortSha, "abcdef1")

        let wtJSON = """
        {"path": "/repo-wt", "head": "abcdef1", "branch": "feat", "detached": false, "bare": false, "locked": false, "prunable": false, "is_main": false}
        """
        let wt = try JSONDecoder().decode(WorktreeInfo.self, from: Data(wtJSON.utf8))
        XCTAssertEqual(wt.branch, "feat")
        XCTAssertFalse(wt.isMain)

        let searchJSON = """
        {"matches": [{"pane": 2, "start": {"line": -4, "col": 1}, "end": {"line": -4, "col": 6}, "text": "error", "line_text": "fatal error"}], "truncated": true}
        """
        let search = try JSONDecoder().decode(SearchAllResult.self, from: Data(searchJSON.utf8))
        XCTAssertEqual(search.matches.first?.pane, 2)
        XCTAssertTrue(search.truncated)

        let settingsJSON = """
        {"scrollback_lines": 2000, "stall_timeout_secs": 900, "limits": {"scrollback_lines": {"min": 0, "max": 50000, "default": 2000}, "stall_timeout_secs": {"min": 0, "max": 86400, "default": 600}}}
        """
        let settings = try JSONDecoder().decode(DaemonSettings.self, from: Data(settingsJSON.utf8))
        XCTAssertEqual(settings.stallTimeoutSecs, 900)
        XCTAssertEqual(settings.limits.stallTimeoutSecs?.default, 600)
    }

    // MARK: FakeBackend & ModelStore Phase 2 RPCs + 12-Line Peek

    @MainActor
    func testFakeBackendAndModelStorePhase2RPCsAndEvents() async throws {
        let fake = FakeBackend(extraFeatures: ["peek", "agent.turns", "pane.commands", "git.v2", "search.all"])
        let store = ModelStore(backend: fake)
        var receivedTurns: [(PaneID, AgentTurn)] = []
        store.onAgentTurn = { receivedTurns.append(($0, $1)) }
        try await store.start()
        defer { store.stop() }

        let ws = try await fake.createWorkspace(name: "Phase2")
        let pane = ws.pane

        // 12-line peek supported when `agent.turns` is present.
        let lines12 = (1...14).map { "line-\($0)" }
        fake.setPeek(pane, lines: lines12)
        let peeks = try await fake.peekSubscribe(panes: [pane], lines: 12)
        XCTAssertEqual(peeks.first?.lines.count, 12)
        XCTAssertEqual(peeks.first?.lines.first, "line-3")

        // Turns + live agent.turn event
        let turn = AgentTurn(turnId: 1, prompt: "Ship it", startedAt: 100, endedAt: 160, state: "done",
                             tier: .review, summary: "Shipped.", fullReply: "Full **reply** body.",
                             tools: [AgentTurnTool(name: "Bash", input: "swift test", ok: true, ms: 500)],
                             diffDelta: TurnDiffDelta(files: 1, added: 10, removed: 2, paths: ["a.swift"]))
        fake.emitAgentTurn(pane, turn)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(receivedTurns.last?.0, pane)
        XCTAssertEqual(receivedTurns.last?.1.hasFullReply, true)
        XCTAssertNil(receivedTurns.last?.1.fullReply, "live agent.turn event omits full_reply")

        let fetchedTurns = try await store.agentTurns(pane, limit: 10)
        XCTAssertEqual(fetchedTurns.turns.first?.fullReply, "Full **reply** body.")

        // Commands & output
        fake.setPaneCommands(pane, [CommandMark(index: 1, command: "make test", startedAt: 1, endedAt: 5, exitCode: 0)],
                             outputs: [1: CommandOutput(pane: pane, index: 1, command: "make test", exitCode: 0, output: "PASS")])
        let cmds = try await store.paneCommands(pane)
        XCTAssertEqual(cmds.commands.count, 1)
        let cmdOut = try await store.paneCommandOutput(pane)
        XCTAssertEqual(cmdOut.output, "PASS")

        // Commits & worktrees
        fake.setGitCommits(pane, GitCommitsResult(branch: "main", commits: [
            GitCommit(sha: String(repeating: "a", count: 40), shortSha: "aaaaaaa", subject: "Init", author: "Dev", authoredAt: 10)
        ]))
        let commits = try await store.gitCommits(pane)
        XCTAssertEqual(commits.commits.count, 1)

        fake.setWorktrees(pane, [
            WorktreeInfo(path: "/repo", branch: "main", isMain: true),
            WorktreeInfo(path: "/repo-feat", branch: "feat", isMain: false),
        ])
        let initialWorktrees = try await store.worktreeList(pane)
        XCTAssertEqual(initialWorktrees.count, 2)
        let removed = try await store.worktreeRemove(pane, path: "/repo-feat", force: false)
        XCTAssertTrue(removed.removed)
        let remainingWorktrees = try await store.worktreeList(pane)
        XCTAssertEqual(remainingWorktrees.count, 1)

        // Search all & stall_timeout_secs
        fake.setSearchAllResult(SearchAllResult(matches: [
            SearchAllMatch(pane: pane, start: CellPosition(line: 0, col: 0), end: CellPosition(line: 0, col: 4), text: "PASS", lineText: "PASS")
        ]))
        let found = try await store.searchAllPanes(query: "PASS")
        XCTAssertEqual(found.matches.count, 1)

        let updated = try await store.changeSettings(.init(stallTimeoutSecs: 300))
        XCTAssertEqual(updated.stallTimeoutSecs, 300)
    }

    // MARK: SafeMarkdown, DiffCommentFormatter, DiffSyntaxTokenizer & DiffWordDiff

    func testSafeMarkdownSanitizesBidiControlsAndUnsafeLinks() {
        let hostile = "Hello \u{202E}evil\u{202C}\u{0007} **bold** `code` [ok](https://example.com) [bad](javascript:alert(1))\n\n```swift\nlet x = 1\n```\n- one\n- two"
        let blocks = SafeMarkdown.parse(hostile)
        XCTAssertEqual(blocks.count, 3)

        if case let .paragraph(inlines) = blocks[0] {
            let plain = SafeMarkdown.plainText(of: inlines)
            XCTAssertFalse(plain.contains("\u{202E}"), "bidi overrides must be stripped")
            XCTAssertFalse(plain.contains("\u{0007}"), "control characters must be stripped")
            XCTAssertTrue(inlines.contains(.bold("bold")))
            XCTAssertTrue(inlines.contains(.code("code")))
            XCTAssertTrue(inlines.contains(.link(label: "ok", url: URL(string: "https://example.com"))))
            XCTAssertTrue(inlines.contains(.link(label: "bad", url: nil)), "javascript: scheme must be stripped")
        } else {
            XCTFail("expected paragraph")
        }

        XCTAssertEqual(blocks[1], .codeBlock(language: "swift", code: "let x = 1"))
        if case let .bulletList(items) = blocks[2] {
            XCTAssertEqual(items.count, 2)
        } else {
            XCTFail("expected bullet list")
        }

        // Untrusted OSC text stays plain text without Markdown parsing.
        let oscBlocks = SafeMarkdown.plainTextBlocks("**not bold** [x](https://example.com)")
        XCTAssertEqual(oscBlocks, [.paragraph([.text("**not bold** [x](https://example.com)")])])
    }

    func testDiffCommentFormatterSyntaxTokenizerAndWordDiff() {
        XCTAssertEqual(DiffCommentFormatter.format(path: "src/auth.swift", startLine: 42, endLine: 50, note: "handle empty input"),
                       "@src/auth.swift:L42-L50: handle empty input")
        XCTAssertEqual(DiffCommentFormatter.format(path: "src/auth.swift", startLine: 42, endLine: 42, note: "check nil"),
                       "@src/auth.swift:L42: check nil")
        XCTAssertEqual(DiffCommentFormatter.format(path: "src/auth.swift", startLine: nil, note: "refactor"),
                       "@src/auth.swift: refactor")

        let spans = DiffSyntaxTokenizer.tokenize("func verify(count: Int) -> Bool { return \"ok\" // done", path: "file.swift")
        XCTAssertTrue(spans.contains { $0.kind == .keyword })
        XCTAssertTrue(spans.contains { $0.kind == .type })
        XCTAssertTrue(spans.contains { $0.kind == .string })
        XCTAssertTrue(spans.contains { $0.kind == .comment })

        let pair = DiffWordDiff.highlight(removed: "let timeout = 30", added: "let timeout = 60")
        XCTAssertEqual(pair.removedRange, NSRange(location: 14, length: 1))
        XCTAssertEqual(pair.addedRange, NSRange(location: 14, length: 1))
    }

    // MARK: AgentBriefingStore, ChangesStore, OverviewStore

    func testAgentBriefingStorePreservesFullReplyAndAggregatesTools() {
        var briefing = AgentBriefingStore(pane: 5)
        let full = AgentTurn(turnId: 1, prompt: "Add tests", startedAt: 100, endedAt: 145, state: "done",
                             tier: .review, summary: "Added 5 tests", fullReply: "Detailed **markdown** reply.",
                             tools: [
                                AgentTurnTool(name: "Edit", ok: true),
                                AgentTurnTool(name: "Edit", ok: true),
                                AgentTurnTool(name: "Bash", ok: false),
                             ],
                             diffDelta: TurnDiffDelta(files: 2, added: 40, removed: 3, paths: ["a.swift", "b.swift"]))
        briefing.merge(AgentTurnsResult(pane: 5, turns: [full]))

        // Lightweight event arriving later must not erase already-fetched `fullReply`.
        let light = AgentTurn(turnId: 1, prompt: "Add tests", startedAt: 100, endedAt: 145, state: "done",
                              tier: .review, summary: "Rewritten summary", fullReply: nil, hasFullReply: true)
        briefing.apply(liveTurn: light, pane: 5)
        XCTAssertEqual(briefing.turns.first?.fullReply, "Detailed **markdown** reply.")
        XCTAssertEqual(briefing.turns.first?.summary, "Rewritten summary")

        let cards = briefing.cards()
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].durationText, "45s")
        XCTAssertEqual(cards[0].diffBadge, "+40 \u{2212}3 · 2f")
        XCTAssertEqual(cards[0].toolPills.map(\.label), ["Edit ×2", "Bash (1 failed)"])
        XCTAssertTrue(AgentBriefingStore.copyableSummary(for: full).contains("Detailed markdown reply."))
    }

    func testOverviewStoreFilteringAndDoneKeys() {
        let ws = Workspace(id: 1, name: "Platform", tabs: [
            Tab(id: 1, activePane: 1, layout: .pane(1)),
            Tab(id: 2, activePane: 2, layout: .pane(2)),
        ])
        let p1 = Pane(id: 1, cols: 80, rows: 24, agent: AgentInfo(kind: "claude", state: .waiting, since: 100, attention: true))
        let p2 = Pane(id: 2, cols: 80, rows: 24, agent: AgentInfo(kind: "codex", state: .done, since: 200, attention: true, needsUser: false))
        let snap = AgentDirectory.MachineSnapshot(machineID: "local", machineName: "Mac",
                                                  state: ModelState(workspaces: [ws], panes: [p1, p2]),
                                                  features: [.peek, .git, .gitChanges, .agentMute, .agentDecide])
        let dir = AgentDirectory.build(from: [snap])
        let lanes = OverviewStore.lanes(from: dir, source: OverviewSourceData(features: ["local": snap.features]))
        let all = OverviewStore.cards(lanes)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(OverviewStore.filter(all, lane: .needsYou).map(\.key.pane), [1])
        XCTAssertEqual(OverviewStore.resolvableDoneKeys(in: all), [AlertPaneKey(machine: "local", pane: 2)])
        XCTAssertEqual(OverviewStore.machines(in: all).map(\.id), ["local"])
    }

    @MainActor
    func testChangesStoreFoundationWorksWithoutAppKit() async throws {
        let fake = FakeBackend(extraFeatures: ["git.changes", "git.changes.token"])
        try await fake.start()
        defer { fake.stop() }
        let ws = try await fake.createWorkspace(name: "Repo")
        let file = GitChangedFile(path: "src/app.swift", status: .modified, added: 5, removed: 1)
        let changes = GitChanges(root: "/repo", branch: "main", head: "1234567",
                                 uncommitted: .init(files: [file], added: 5, removed: 1), token: "t1")
        fake.setChanges(ws.pane, .success(changes))

        let store = ChangesStore()
        store.backend = { _ in fake }
        store.pollsByTimer = false
        store.isVisible = true
        store.setFocused(.init(machine: "local", machineName: "Mac", pane: ws.pane,
                               git: PaneGit(repo: "repo", root: "/repo", branch: "main", head: "1234567", changes: changes.summary),
                               featureOn: true, connected: true, tokenOn: true))
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if case .loaded = store.list { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard case let .loaded(loaded) = store.list else { return XCTFail("expected loaded changes") }
        XCTAssertEqual(loaded.uncommitted.files, [file])
    }

    // MARK: ClothoTheme & CommandList

    func testClothoThemesHaveValidANSIAndWCAGContrast() {
        XCTAssertEqual(ClothoTheme.all.count, 6)
        for theme in ClothoTheme.all {
            XCTAssertEqual(theme.palette.ansi.count, 16, "\(theme.name) must define 16 ANSI colors")
            let ratio = ClothoPalette.contrast(theme.palette.foreground, theme.palette.background)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(theme.name) foreground contrast must meet WCAG AA (4.5:1)")
            XCTAssertEqual(theme.terminalColors.ansi?.count, 16)
        }
        let hcRatio = ClothoPalette.contrast(ClothoTheme.highContrast.palette.foreground,
                                             ClothoTheme.highContrast.palette.background)
        XCTAssertGreaterThanOrEqual(hcRatio, 15.0)
    }

    func testCommandListExpandedCoversEveryLaunchableAgentAndTriageCommands() {
        XCTAssertEqual(AgentKind.allCodingAgents.count, 9)
        // Gemini CLI is gone from the launches (Antigravity replaced it); its kind is still recognised.
        XCTAssertEqual(CommandList.allAgentLaunches.map(\.kind), AgentKind.allCodingAgents.filter { $0 != "gemini" })
        XCTAssertEqual(CommandList.allAgentLaunches.count, 8)
        XCTAssertFalse(CommandList.allAgentLaunches.contains { $0.command == "gemini" || $0.title.contains("Gemini") })
        XCTAssertTrue(AgentKind.of("gemini").isCodingAgent)
        XCTAssertEqual(AgentKind.of("gemini").name, "Gemini CLI")

        let base = CommandContext(machine: "local", machineName: "Mac", workspace: 1, workspaceName: "Core",
                                  tab: 2, tabName: "zsh", connected: true, enabled: true, isLocal: true)
        let ctx = CommandList.PaletteContext(base: base, hasAttention: true, hasAgent: true, isMuted: false,
                                             canWorktree: true, canInspectChanges: true, canInspectActivity: true,
                                             canTurnReview: true, isZenMode: false)
        let items = CommandList.paletteItems(for: ctx)
        let actions = Set(items.map(\.action))
        for launch in CommandList.allAgentLaunches {
            XCTAssertTrue(actions.contains(.launchAgent(kind: launch.kind, command: launch.command)), "missing \(launch.kind)")
        }
        XCTAssertFalse(items.contains { $0.title == "Gemini Here" }, "no Gemini CLI to start")
        XCTAssertFalse(actions.contains(.launchAgent(kind: "gemini", command: "gemini")))
        XCTAssertTrue(actions.contains(.inspectorChanges))
        XCTAssertTrue(actions.contains(.inspectorFiles))
        XCTAssertTrue(actions.contains(.inspectorActivity))
        XCTAssertTrue(actions.contains(.resolveAgent))
        XCTAssertTrue(actions.contains(.toggleMuteAgent))
        XCTAssertTrue(actions.contains(.snooze15m))
        XCTAssertTrue(actions.contains(.toggleZenMode))
        XCTAssertTrue(actions.contains(.toggleOverview))
        XCTAssertTrue(actions.contains(.newWorktreeTab))
        XCTAssertTrue(actions.contains(.clearPane))
        XCTAssertTrue(actions.contains(.turnReview))
    }
}
