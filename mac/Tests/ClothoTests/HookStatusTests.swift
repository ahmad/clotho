@testable import Clotho
import ClothoKit
import XCTest

/// `clothod hooks status` lines and `hooks.status` agents, as refreshHookStatus reads them.
final class HookStatusTests: XCTestCase {
    func testPlainStatuses() {
        let (installed, outdated) = AppDelegate.parseHookStatus("claude: installed\ncodex: not installed\n")
        XCTAssertEqual(installed, ["claude": true, "codex": false])
        XCTAssertEqual(outdated, [])
    }

    func testOutdatedIsNotInstalled() {
        let (installed, outdated) = AppDelegate.parseHookStatus("claude: outdated\ncodex: installed")
        XCTAssertEqual(installed, ["claude": false, "codex": true])
        XCTAssertEqual(outdated, ["claude"])
    }

    /// clothod 0.1.17: Codex Computer Use took over `notify` and calls clotho's hook, which still runs.
    func testChainedCountsAsItsStatus() {
        var (installed, outdated) = AppDelegate.parseHookStatus("claude: installed\ncodex: installed (chained)\n")
        XCTAssertEqual(installed, ["claude": true, "codex": true])
        XCTAssertEqual(outdated, [])
        (installed, outdated) = AppDelegate.parseHookStatus("claude: installed\ncodex: outdated (chained)\n")
        XCTAssertEqual(installed["codex"], false)
        XCTAssertEqual(outdated, ["codex"])
    }

    /// Only `<valid name>: <status>` lines count: the name later goes to a command line.
    func testIgnoresLinesThatAreNotAnAgentAndItsStatus() {
        let forty = String(repeating: "a", count: 40)
        let lines = AppDelegate.parseHookLines("""
            warning: something
            my agent: installed
            ../x: installed
            -rf: installed
            \(forty): installed
            Claude: installed

            codex:installed
            gemini: installed; rm -rf
            """)
        XCTAssertEqual(lines.map(\.agent), ["codex"], "a status is exactly one of clothod's words")
        XCTAssertEqual(lines.map(\.state), [.installed])
    }

    /// clothod 0.1.33 to 0.1.37 print four agents, Gemini CLI among them (the parser still reads its
    /// line); they keep clothod's order, each with its own state.
    func testFourLinesInOrder() {
        let lines = AppDelegate.parseHookLines("claude: installed\ncodex: installed (chained)\ngemini: not installed\ncopilot: outdated\n")
        XCTAssertEqual(lines, [
            HookLine(agent: "claude", state: .installed),
            HookLine(agent: "codex", state: .installed, chained: true),
            HookLine(agent: "gemini", state: .notInstalled),
            HookLine(agent: "copilot", state: .outdated),
        ])
        XCTAssertEqual(lines.map(\.caption), ["Installed", "Installed (chained)", "Not installed", "Update available"])
        XCTAssertEqual(AppDelegate.parseHookLines("codex: outdated (chained)"), [HookLine(agent: "codex", state: .outdated, chained: true)])
    }

    /// A later clothod's fifth agent is kept, and an older one's two lines are two rows.
    func testMoreAndFewerAgents() {
        XCTAssertEqual(AppDelegate.parseHookLines("claude: installed\ncodex: installed\ngemini: installed\ncopilot: installed\nopencode: not installed").map(\.agent),
                       ["claude", "codex", "gemini", "copilot", "opencode"])
        XCTAssertEqual(AppDelegate.parseHookLines("claude: installed\ncodex: not installed\n").count, 2)
        XCTAssertEqual(AppDelegate.parseHookLines("claude: installed\nclaude: outdated").count, 1, "an agent is listed once")
    }

    /// clothod 0.1.38 lists Antigravity where Gemini CLI was.
    func testTheLinesOfClothod0138() {
        let lines = AppDelegate.parseHookLines("claude: installed\ncodex: outdated\nantigravity: not installed\ncopilot: not installed\n")
        XCTAssertEqual(lines.map(\.agent), ["claude", "codex", "antigravity", "copilot"])
        XCTAssertEqual(AppDelegate.listedHookLines(lines), lines, "nothing retired to drop")
        XCTAssertEqual(lines.map(\.isThere), [true, true, false, false])
    }

    /// Gemini CLI's hooks are retired: an older clothod's line for it is listed only while they are there.
    func testARetiredAgentIsListedOnlyWhileInstalled() {
        func listed(_ output: String) -> [String] { AppDelegate.listedHookLines(AppDelegate.parseHookLines(output)).map(\.agent) }
        XCTAssertEqual(listed("claude: installed\ncodex: installed\ngemini: not installed\ncopilot: not installed\n"), ["claude", "codex", "copilot"])
        XCTAssertEqual(listed("claude: installed\ncodex: installed\ngemini: installed\ncopilot: not installed\n"), ["claude", "codex", "gemini", "copilot"])
        XCTAssertEqual(listed("claude: not installed\ngemini: outdated\n"), ["claude", "gemini"], "outdated hooks are there too")
        XCTAssertEqual(AppDelegate.listedHookLines([HookLine(agent: "gemini", state: .conflict), HookLine(agent: "gemini", state: .invalid)]), [],
                       "nothing of Clotho's to remove")
        XCTAssertEqual(listed("gemini: not installed\n"), [])
    }

    private func status(_ agent: String, _ status: AgentHookStatus.Status, installed: Bool = false, upToDate: Bool = false,
                        chained: Bool = false, file: String = "", error: String? = nil) -> AgentHookStatus {
        AgentHookStatus(agent: agent, status: status, chained: chained, installed: installed, upToDate: upToDate, file: file, error: error)
    }

    /// `hooks.status` (the RPC): the only source of `conflict` and `invalid`.
    func testALineFromTheRPC() throws {
        XCTAssertEqual(HookLine(status("claude", .installed, installed: true, upToDate: true, file: "/home/me/.claude/settings.json")),
                       HookLine(agent: "claude", state: .installed, file: "/home/me/.claude/settings.json"))
        XCTAssertEqual(HookLine(status("codex", .outdated, installed: true, chained: true))?.caption, "Update available")
        XCTAssertEqual(HookLine(status("codex", .installed, installed: true, upToDate: true, chained: true))?.caption, "Installed (chained)")
        XCTAssertEqual(HookLine(status("copilot", .notInstalled))?.state, .notInstalled)

        let conflict = try XCTUnwrap(HookLine(status("antigravity", .conflict, file: "/home/me/.gemini/config/hooks.json", error: "hook \"clotho\" exists")))
        XCTAssertEqual(conflict.state, .conflict)
        XCTAssertEqual(conflict.error, "hook \"clotho\" exists")
        XCTAssertFalse(conflict.isThere)
        XCTAssertEqual(conflict.caption, "Can\u{2019}t install: another hook named \u{201C}clotho\u{201D} is already in ~/.gemini/config/hooks.json",
                       "the kind's known path, not the daemon's absolute one")
        let invalid = try XCTUnwrap(HookLine(status("antigravity", .invalid, file: "/home/me/.gemini/config/hooks.json")))
        XCTAssertEqual(invalid.state, .invalid)
        XCTAssertFalse(invalid.isThere)
        XCTAssertEqual(invalid.caption, "Can\u{2019}t install: ~/.gemini/config/hooks.json isn\u{2019}t valid JSON")
        XCTAssertEqual(HookLine(status("codex", .invalid))?.caption, "Can\u{2019}t install: ~/.codex/config.toml isn\u{2019}t valid TOML")
        // An agent this app has no path for: the RPC's file, on one line; with none, still a sentence.
        XCTAssertEqual(HookLine(status("newagent", .invalid, file: "/etc/new\nagent.json"))?.caption, "Can\u{2019}t install: /etc/newagent.json isn\u{2019}t valid JSON")
        XCTAssertEqual(HookLine(status("newagent", .conflict))?.caption,
                       "Can\u{2019}t install: another hook named \u{201C}clotho\u{201D} is already in its settings file")

        // A status a later clothod adds reads by its flags.
        XCTAssertEqual(HookLine(status("claude", .unknown, installed: true, upToDate: true))?.state, .installed)
        XCTAssertEqual(HookLine(status("claude", .unknown, installed: true))?.state, .outdated)
        XCTAssertEqual(HookLine(status("claude", .unknown))?.state, .notInstalled)

        // The name later goes to a command line.
        XCTAssertNil(HookLine(status("-rf", .installed, installed: true, upToDate: true)))
        XCTAssertNil(HookLine(status("x; rm -rf ~", .notInstalled)))
        XCTAssertNil(HookLine(status("", .notInstalled)))
        XCTAssertEqual(AppDelegate.hookLines([status("claude", .installed, installed: true, upToDate: true), status("Claude", .installed),
                                              status("claude", .outdated), status("antigravity", .conflict)]).map(\.agent),
                       ["claude", "antigravity"], "valid names, each once, in order")
    }

    /// A conflict or an invalid file isn't installed: not in the count, the menu or onboarding.
    @MainActor
    func testConflictAndInvalidAreNotInstalled() {
        let lines = [HookLine(agent: "claude", state: .installed), HookLine(agent: "codex", state: .outdated),
                     HookLine(agent: "antigravity", state: .conflict), HookLine(agent: "copilot", state: .invalid)]
        XCTAssertEqual(MachinesSettingsController.hooksSummary(lines: lines, unanswered: false), "2 of 4 installed, 1 update available")
        let broken = Array(lines.suffix(2))
        XCTAssertEqual(MachinesSettingsController.hooksSummary(lines: broken, unanswered: false), "0 of 2 installed")
        XCTAssertEqual(AppDelegate.hooksMenuTitle(lines: broken, seenHookAgent: false), "Set Up Agent Status\u{2026}")
        XCTAssertEqual(broken.filter(\.isThere), [])
        // The denominator is the lines the app lists: an old clothod's Gemini CLI, not installed, isn't one.
        let old = AppDelegate.listedHookLines(AppDelegate.parseHookLines("claude: installed\ncodex: installed\ngemini: not installed\ncopilot: not installed\n"))
        XCTAssertEqual(MachinesSettingsController.hooksSummary(lines: old, unanswered: false), "2 of 3 installed")
    }

    /// The confirmations say what each agent's hook is for.
    func testTheConfirmationsByAgent() {
        let install = AppDelegate.hooksInstallText(agent: "antigravity", machine: "devbox")
        XCTAssertEqual(install, "Antigravity will also report its prompt, the tool it runs and the conversation to resume. "
            + "Without the hook Clotho still shows running, waiting and done. Clotho runs `clothod hooks install antigravity` on devbox, "
            + "which makes the changes below and keeps a backup of any file it edits. Remove undoes it.")
        XCTAssertFalse(install.contains("guessing"))
        XCTAssertTrue(AppDelegate.hooksInstallText(agent: "claude", machine: "devbox")
            .hasPrefix("Claude Code will report when it starts, waits for you, finishes or fails (including PostToolUseFailure for repeated tool-error loops), instead of Clotho guessing from the terminal. Clotho runs `clothod hooks install claude` on devbox,"))
        XCTAssertTrue(AppDelegate.hooksInstallText(agent: "copilot", machine: "devbox").hasSuffix("\n\n" + AgentHookRow.copilotNote))
        XCTAssertEqual(AppDelegate.hooksRemoveText(agent: "antigravity", machine: "devbox"),
                       "Clotho runs `clothod hooks uninstall antigravity` on devbox. Clotho still shows running, waiting and done for Antigravity, "
                           + "without the prompt, the tool or the conversation to resume. Anything else in its hooks file stays.")
        XCTAssertEqual(AppDelegate.hooksRemoveText(agent: "gemini", machine: "devbox"),
                       "Clotho runs `clothod hooks uninstall gemini` on devbox, which removes the hooks an older clothod installed for Gemini CLI. "
                           + "They are retired and can\u{2019}t be installed again. Anything else in its settings stays.")
        XCTAssertEqual(AppDelegate.hooksRemoveText(agent: "codex", machine: "devbox"),
                       "Clotho runs `clothod hooks uninstall codex` on devbox. Codex is then detected from the terminal again, which is less exact. Anything else in its settings stays.")
        XCTAssertEqual(AppDelegate.keptAntigravityEntries(["clotho": 1, "lint": 1, "audit": 1]), ["audit", "lint"], "every entry but Clotho's is kept")
    }

    /// The machine menu's item: what there is to do.
    func testTheMenuTitle() {
        let none = [HookLine(agent: "claude", state: .notInstalled), HookLine(agent: "gemini", state: .notInstalled)]
        XCTAssertEqual(AppDelegate.hooksMenuTitle(lines: nil, seenHookAgent: false), "Set Up Agent Status\u{2026}")
        XCTAssertEqual(AppDelegate.hooksMenuTitle(lines: none, seenHookAgent: false), "Set Up Agent Status\u{2026}")
        XCTAssertEqual(AppDelegate.hooksMenuTitle(lines: none, seenHookAgent: true), "Agent Status\u{2026}", "a coding agent already reports through hooks")
        XCTAssertEqual(AppDelegate.hooksMenuTitle(lines: [HookLine(agent: "claude", state: .installed)] + none, seenHookAgent: false), "Agent Status\u{2026}")
        XCTAssertEqual(AppDelegate.hooksMenuTitle(lines: [HookLine(agent: "claude", state: .installed), HookLine(agent: "codex", state: .outdated)],
                                                  seenHookAgent: true), "Update Agent Status\u{2026}")
    }

    /// A script's `clothod report --kind deploy` is hook-sourced, and says nothing of hooks being set up.
    func testOnlyACodingAgentsHooksCount() {
        XCTAssertTrue(AppDelegate.showsHooksAreSetUp(AgentInfo(kind: "claude", state: .running, source: "hook")))
        XCTAssertTrue(AppDelegate.showsHooksAreSetUp(AgentInfo(kind: "gemini", state: .running, source: "hook")))
        XCTAssertFalse(AppDelegate.showsHooksAreSetUp(AgentInfo(kind: "deploy", state: .waiting, source: "hook")))
        XCTAssertFalse(AppDelegate.showsHooksAreSetUp(AgentInfo(kind: "other", state: .waiting, source: "osc")))
        XCTAssertFalse(AppDelegate.showsHooksAreSetUp(AgentInfo(kind: "claude", state: .running, source: "detected")))
    }

    func testThePreviewLeadNamesEachAgentsFile() {
        XCTAssertEqual(AppDelegate.hooksPreviewLead("antigravity"),
                       "Antigravity: sets one entry named `clotho` in ~/.gemini/config/hooks.json; other hooks there stay:")
        XCTAssertEqual(AppDelegate.hooksPreviewLead("gemini"), "`clothod hooks install gemini` makes these changes:", "retired: no words of its own")
        XCTAssertTrue(AppDelegate.hooksPreviewLead("copilot").contains("~/.copilot/hooks/clotho.json, a file of Clotho\u{2019}s own"))
        XCTAssertEqual(AppDelegate.hooksPreviewLead("opencode"), "`clothod hooks install opencode` makes these changes:")
    }

    func testOnboardingNamesTheInstalledAgents() {
        XCTAssertEqual(OnboardingController.hooksLine([]), "")
        XCTAssertEqual(OnboardingController.hooksLine(["Claude Code"]), "\u{2713}  Set up for Claude Code")
        XCTAssertEqual(OnboardingController.hooksLine(["Claude Code", "Antigravity"]), "\u{2713}  Set up for Claude Code and Antigravity")
        XCTAssertEqual(OnboardingController.hooksLine(["Claude Code", "Codex", "Antigravity"]), "\u{2713}  Set up for Claude Code, Codex and Antigravity")
    }
}
