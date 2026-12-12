import ClothoKit
import XCTest
@testable import Clotho

/// The hooks screen's rules over `hooks.status` replies: clothod 0.1.38's four agents (Antigravity where
/// Gemini CLI was), and an older daemon's `gemini`, which is listed only while its hook is there, is never
/// installed, and never counts in the summary or raises the Inbox card when it isn't.
final class RemoteHooksTests: XCTestCase {
    private func decode(_ json: String) throws -> [AgentHookStatus] {
        try JSONDecoder().decode([AgentHookStatus].self, from: Data(json.utf8))
    }

    private func entry(_ agent: String, _ status: String, file: String, dir: Bool = false) -> String {
        let there = status == "installed" || status == "outdated"
        return """
        {"agent":"\(agent)","status":"\(status)","chained":false,"installed":\(there),"up_to_date":\(status == "installed"),\
        "file":"\(file)","exists":\(status != "not_installed"),"dir_exists":\(dir)}
        """
    }

    private let claudeFile = "~/.claude/settings.json"
    private let codexFile = "~/.codex/config.toml"
    private let geminiFile = "~/.gemini/settings.json"
    private let antigravityFile = "~/.gemini/config/hooks.json"
    private let copilotFile = "~/.copilot/hooks/clotho.json"

    func testCurrentDaemonListsFourAgentsInOrder() throws {
        let hooks = try decode("""
        [\(entry("claude", "installed", file: claudeFile, dir: true)),
         \(entry("codex", "outdated", file: codexFile, dir: true)),
         \(entry("antigravity", "not_installed", file: antigravityFile, dir: true)),
         \(entry("copilot", "not_installed", file: copilotFile))]
        """)
        XCTAssertEqual(AgentHookStatus.listed(hooks).map(\.agent), ["claude", "codex", "antigravity", "copilot"])
        XCTAssertEqual(RemoteHooksHelper.displayName(for: "antigravity"), "Antigravity")
        XCTAssertEqual(RemoteHooksHelper.summary(hooks), "1 update available")
        XCTAssertEqual(RemoteHooksHelper.installableTargets(from: hooks).map(\.agent), ["codex", "antigravity", "copilot"])
        XCTAssertFalse(RemoteHooksHelper.shouldSuggestSetup(hooks), "claude's hook is there")

        let fresh = try decode("""
        [\(entry("claude", "not_installed", file: claudeFile, dir: true)),
         \(entry("codex", "not_installed", file: codexFile)),
         \(entry("antigravity", "not_installed", file: antigravityFile)),
         \(entry("copilot", "not_installed", file: copilotFile))]
        """)
        XCTAssertEqual(RemoteHooksHelper.summary(fresh), "Not set up")
        XCTAssertEqual(RemoteHooksHelper.installableTargets(from: fresh).count, 4)
        XCTAssertTrue(RemoteHooksHelper.shouldSuggestSetup(fresh))

        let one = try decode("""
        [\(entry("claude", "installed", file: claudeFile, dir: true)),
         \(entry("codex", "not_installed", file: codexFile)),
         \(entry("antigravity", "not_installed", file: antigravityFile)),
         \(entry("copilot", "not_installed", file: copilotFile))]
        """)
        XCTAssertEqual(RemoteHooksHelper.summary(one), "1 of 4 installed")

        XCTAssertEqual(RemoteHooksHelper.summary(nil), "Check status")
        XCTAssertEqual(RemoteHooksHelper.summary([]), "Check status")
        XCTAssertFalse(RemoteHooksHelper.shouldSuggestSetup(nil))
    }

    func testOlderDaemonGeminiInstalledIsListedAndOnlyRemovable() throws {
        let hooks = try decode("""
        [\(entry("claude", "installed", file: claudeFile, dir: true)),
         \(entry("codex", "installed", file: codexFile, dir: true)),
         \(entry("gemini", "installed", file: geminiFile, dir: true)),
         \(entry("copilot", "installed", file: copilotFile, dir: true))]
        """)
        let listed = AgentHookStatus.listed(hooks)
        XCTAssertEqual(listed.map(\.agent), ["claude", "codex", "gemini", "copilot"])
        let gemini = try XCTUnwrap(listed.first { $0.agent == "gemini" })
        XCTAssertFalse(gemini.offersInstall, "a retired kind is never installed")
        XCTAssertTrue(gemini.isThere, "its hook can be removed")
        XCTAssertEqual(RemoteHooksHelper.note(for: "gemini"), "Gemini CLI hooks are retired; Antigravity replaced it.")
        XCTAssertEqual(RemoteHooksHelper.summary(hooks), "All installed")
        XCTAssertTrue(RemoteHooksHelper.installableTargets(from: hooks).isEmpty)

        // An outdated gemini is still only removable, and isn't an update to offer.
        let outdated = try decode("""
        [\(entry("claude", "installed", file: claudeFile, dir: true)),
         \(entry("gemini", "outdated", file: geminiFile, dir: true))]
        """)
        XCTAssertTrue(RemoteHooksHelper.installableTargets(from: outdated).isEmpty)
        XCTAssertEqual(RemoteHooksHelper.summary(outdated), "1 of 2 installed")
    }

    func testOlderDaemonGeminiNotInstalledIsLeftOut() throws {
        let hooks = try decode("""
        [\(entry("claude", "installed", file: claudeFile, dir: true)),
         \(entry("codex", "installed", file: codexFile, dir: true)),
         \(entry("gemini", "not_installed", file: geminiFile, dir: true)),
         \(entry("copilot", "not_installed", file: copilotFile))]
        """)
        XCTAssertEqual(AgentHookStatus.listed(hooks).map(\.agent), ["claude", "codex", "copilot"])
        XCTAssertEqual(RemoteHooksHelper.summary(hooks), "2 of 3 installed")
        XCTAssertEqual(RemoteHooksHelper.installableTargets(from: hooks).map(\.agent), ["copilot"])

        let all = try decode("""
        [\(entry("claude", "installed", file: claudeFile, dir: true)),
         \(entry("codex", "installed", file: codexFile, dir: true)),
         \(entry("gemini", "not_installed", file: geminiFile, dir: true)),
         \(entry("copilot", "installed", file: copilotFile, dir: true))]
        """)
        XCTAssertEqual(RemoteHooksHelper.summary(all), "All installed")

        // Gemini CLI is the only agent on the machine: nothing Clotho installs for, so no card.
        let onlyGemini = try decode("""
        [\(entry("claude", "not_installed", file: claudeFile)),
         \(entry("codex", "not_installed", file: codexFile)),
         \(entry("gemini", "not_installed", file: geminiFile, dir: true)),
         \(entry("copilot", "not_installed", file: copilotFile))]
        """)
        XCTAssertFalse(RemoteHooksHelper.shouldSuggestSetup(onlyGemini))
        XCTAssertEqual(RemoteHooksHelper.summary(onlyGemini), "Not set up")
        // With Claude Code there too, the card is for Claude Code.
        var withClaude = onlyGemini
        withClaude[0].dirExists = true
        XCTAssertTrue(RemoteHooksHelper.shouldSuggestSetup(withClaude))
        XCTAssertFalse(RemoteHooksHelper.shouldSuggestSetup([onlyGemini[2]]))
    }

    func testAntigravityConflictAndInvalidAreNeverInstalled() throws {
        let hooks = try decode("""
        [\(entry("claude", "not_installed", file: claudeFile, dir: true)),
         {"agent":"antigravity","status":"conflict","installed":false,"up_to_date":false,"file":"\(antigravityFile)","exists":true,"dir_exists":true,"error":"raw conflict"},
         {"agent":"codex","status":"invalid","installed":false,"up_to_date":false,"file":"\(codexFile)","exists":true,"dir_exists":true,"error":"raw toml"},
         {"agent":"copilot","status":"invalid","installed":false,"up_to_date":false,"file":"","exists":false,"dir_exists":true}]
        """)
        let conflict = hooks[1]
        var invalid = conflict
        invalid.status = .invalid
        XCTAssertFalse(conflict.offersInstall)
        XCTAssertFalse(invalid.offersInstall)
        XCTAssertFalse(conflict.isThere)
        XCTAssertEqual(RemoteHooksHelper.problem(for: conflict),
                       "Can\u{2019}t install: another hook named \u{201C}clotho\u{201D} is already in ~/.gemini/config/hooks.json")
        XCTAssertEqual(RemoteHooksHelper.problem(for: invalid),
                       "Can\u{2019}t install: ~/.gemini/config/hooks.json isn\u{2019}t valid JSON")
        XCTAssertEqual(RemoteHooksHelper.problem(for: hooks[2]),
                       "Can\u{2019}t install: ~/.codex/config.toml isn\u{2019}t valid TOML")
        XCTAssertEqual(RemoteHooksHelper.problem(for: hooks[3]),
                       "Can\u{2019}t install: its settings file isn\u{2019}t valid JSON")
        XCTAssertNil(RemoteHooksHelper.problem(for: hooks[0]))
        XCTAssertEqual(RemoteHooksHelper.installableTargets(from: hooks).map(\.agent), ["claude"])
        XCTAssertEqual(RemoteHooksHelper.installableTargets(from: [hooks[0], invalid]).map(\.agent), ["claude"])
        XCTAssertTrue(HookConfirmAction(operation: .install, targets: [conflict, invalid]).agents.isEmpty)
    }

    func testInstallNeverSendsGemini() throws {
        let hooks = try decode("""
        [\(entry("claude", "not_installed", file: claudeFile, dir: true)),
         \(entry("gemini", "outdated", file: geminiFile, dir: true)),
         \(entry("gemini", "not_installed", file: geminiFile, dir: true))]
        """)
        let install = HookConfirmAction(operation: .install, targets: hooks)
        XCTAssertEqual(install.agents, ["claude"])
        XCTAssertEqual(install.files, [claudeFile])
        XCTAssertEqual(install.acted.map(\.agent), ["claude"])
        XCTAssertEqual(install.buttonTitle, "Install Hooks")

        let onlyGemini = HookConfirmAction(operation: .install, targets: [hooks[1]])
        XCTAssertTrue(onlyGemini.agents.isEmpty, "an install holding only gemini sends nothing")
        XCTAssertTrue(onlyGemini.files.isEmpty)

        let uninstall = HookConfirmAction(operation: .uninstall, targets: [hooks[0], hooks[1]])
        XCTAssertEqual(uninstall.agents, ["claude", "gemini"])
        XCTAssertEqual(uninstall.files, [claudeFile, geminiFile])
    }

    func testNotes() {
        XCTAssertEqual(
            RemoteHooksHelper.note(for: "antigravity"),
            "Without the hook Clotho still shows running, waiting and done; the hook adds the prompt, the tool and the conversation to resume.")
        XCTAssertNil(RemoteHooksHelper.note(for: "claude"))
        XCTAssertNil(RemoteHooksHelper.note(for: "codex"))
        XCTAssertNil(RemoteHooksHelper.note(for: "copilot"))
    }
}
