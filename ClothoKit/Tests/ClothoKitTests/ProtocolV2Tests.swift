import ClothoFake
import XCTest
@testable import ClothoKit

/// Protocol v2 (`clothod 0.1.34`) feature flags, models, resilient decoding, PushPayload v1/v2/clear,
/// and FakeBackend/ModelStore wiring for `client.presence`, `notify.set`, `push.log`, `hooks.*`, and `agent.resolved`.
final class ProtocolV2Tests: XCTestCase {
    func testV2Features() {
        XCTAssertEqual(Hello.Feature(rawValue: "presence"), .presence)
        XCTAssertEqual(Hello.Feature(rawValue: "alerts.v2"), .alertsV2)
        XCTAssertEqual(Hello.Feature(rawValue: "agent.rich"), .agentRich)
        XCTAssertEqual(Hello.Feature(rawValue: "hooks"), .hooks)
    }

    func testAgentPaneWorkspaceV2DecodingAndResilience() throws {
        let paneJSON = """
        {
          "id": 7,
          "cols": 120,
          "rows": 40,
          "seq": 99,
          "notify_mode": "action_only",
          "watch_once": true,
          "snooze_until": 1800000000,
          "agent": {
            "kind": "claude",
            "state": "waiting",
            "source": "hook",
            "attention": true,
            "tier": "action",
            "attention_id": 42,
            "choices": ["Option A", "Option B"],
            "requests": [
              {"id": "req-1", "tool": "AskUserQuestion", "summary": "Pick DB", "choices": ["Postgres", "SQLite"]}
            ]
          }
        }
        """
        let pane = try JSONDecoder().decode(Pane.self, from: Data(paneJSON.utf8))
        XCTAssertEqual(pane.notifyMode, .actionOnly)
        XCTAssertEqual(pane.watchOnce, true)
        XCTAssertTrue(pane.isWatchOnce)
        XCTAssertEqual(pane.snoozeUntil, 1800000000)
        XCTAssertTrue(pane.isSnoozed(at: Date(timeIntervalSince1970: 1799999999)))
        XCTAssertFalse(pane.isSnoozed(at: Date(timeIntervalSince1970: 1800000001)))
        XCTAssertEqual(pane.agent?.tier, .action)
        XCTAssertEqual(pane.agent?.attentionId, 42)
        XCTAssertEqual(pane.agent?.choices, ["Option A", "Option B"])
        XCTAssertEqual(pane.agent?.pendingChoices, ["Option A", "Option B"])
        XCTAssertEqual(pane.agent?.pendingRequests.first?.choices, ["Postgres", "SQLite"])

        // Unknown future tier / notify_mode must decode as nil without breaking the pane or workspace.
        let futurePaneJSON = """
        {
          "id": 8,
          "cols": 80,
          "rows": 24,
          "seq": 0,
          "notify_mode": "future_mode",
          "agent": {"kind": "claude", "state": "done", "attention": true, "tier": "future_tier"}
        }
        """
        let futurePane = try JSONDecoder().decode(Pane.self, from: Data(futurePaneJSON.utf8))
        XCTAssertNil(futurePane.notifyMode)
        XCTAssertNil(futurePane.agent?.tier)
        XCTAssertEqual(futurePane.agent?.effectiveTier, .review)

        let workspaceJSON = """
        {"id": 1, "name": "Core", "tabs": [], "notify_mode": "notify_done", "watch_once": false, "snooze_until": 1234}
        """
        let workspace = try JSONDecoder().decode(Workspace.self, from: Data(workspaceJSON.utf8))
        XCTAssertEqual(workspace.notifyMode, .notifyDone)
        XCTAssertEqual(workspace.watchOnce, false)
        XCTAssertEqual(workspace.snoozeUntil, 1234)

        let unknownWsJSON = """
        {"id": 2, "name": "Other", "tabs": [], "notify_mode": "mystery"}
        """
        let unknownWs = try JSONDecoder().decode(Workspace.self, from: Data(unknownWsJSON.utf8))
        XCTAssertNil(unknownWs.notifyMode)
    }

    func testDaemonSettingsV2AndChangeParams() throws {
        let json = """
        {
          "scrollback_lines": 4000,
          "limits": {
            "scrollback_lines": {"min": 0, "max": 50000, "default": 2000},
            "min_turn_secs": {"min": 0, "max": 3600, "default": 30}
          },
          "notification_rewrite": true,
          "min_turn_secs": 45,
          "notify_mode": "smart",
          "watch_once": false,
          "snooze_until": null
        }
        """
        let settings = try JSONDecoder().decode(DaemonSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.minTurnSecs, 45)
        XCTAssertEqual(settings.notifyMode, .smart)
        XCTAssertEqual(settings.limits.minTurnSecs, .init(min: 0, max: 3600, default: 30))

        let change = DaemonSettings.Change(minTurnSecs: 60)
        XCTAssertEqual(change.params as? [String: Int], ["min_turn_secs": 60])
    }

    func testPushRegistrationAndDeviceV2Fields() throws {
        let reg = PushRegistration(device: "dev-1", handle: "h", key: "k", label: "mac", relay: "https://r.invalid",
                                   env: "production", clearEnabled: true, donePush: .never)
        let encoded = try JSONEncoder().encode(reg)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(dict["clear_enabled"] as? Bool, true)
        XCTAssertEqual(dict["done_push"] as? String, "never")

        let decodedReg = try JSONDecoder().decode(PushRegistration.self, from: encoded)
        XCTAssertEqual(decodedReg, reg)

        let deviceJSON = """
        {"device": "d1", "label": "mac", "relay": "https://r.invalid", "env": "production", "clear_enabled": true, "done_push": "always"}
        """
        let device = try JSONDecoder().decode(PushDevice.self, from: Data(deviceJSON.utf8))
        XCTAssertEqual(device.clearEnabled, true)
        XCTAssertEqual(device.donePush, .always)

        let unknownDonePush = """
        {"device": "d2", "label": "mac", "relay": "https://r.invalid", "env": "production", "done_push": "future"}
        """
        let resilient = try JSONDecoder().decode(PushDevice.self, from: Data(unknownDonePush.utf8))
        XCTAssertNil(resilient.donePush)
    }

    func testPushLogAndHooksDecoding() throws {
        let logJSON = """
        {
          "entries": [
            {"at": 1700000100, "decision": "suppressed", "pane": 5, "agent": "claude", "state": "done", "tier": "review",
             "label": "Platform › tests", "silent": false, "devices": 1, "reason": "user focused at pane"}
          ],
          "max": 200
        }
        """
        let log = try JSONDecoder().decode(PushDecisionLog.self, from: Data(logJSON.utf8))
        XCTAssertEqual(log.max, 200)
        XCTAssertEqual(log.entries.count, 1)
        XCTAssertEqual(log.entries[0].parsedTier, .review)
        XCTAssertEqual(log.entries[0].reason, "user focused at pane")

        let hooksJSON = """
        {
          "results": [
            {"agent": "claude", "file": "/Users/test/.claude/settings.json", "changed": true, "status": "installed", "backup": null, "message": "installed"}
          ],
          "agents": [
            {"agent": "claude", "status": "installed", "chained": false, "installed": true, "up_to_date": true,
             "file": "/Users/test/.claude/settings.json", "exists": true, "dir_exists": true},
            {"agent": "codex", "status": "future_state", "chained": false, "installed": false, "up_to_date": false,
             "file": "/Users/test/.codex/config.toml", "exists": false, "dir_exists": true}
          ]
        }
        """
        let hooks = try JSONDecoder().decode(HooksMutationResult.self, from: Data(hooksJSON.utf8))
        XCTAssertEqual(hooks.results.count, 1)
        XCTAssertEqual(hooks.agents[0].status, .installed)
        XCTAssertEqual(hooks.agents[1].status, .unknown)
    }

    func testPushPayloadV1V2BatchAndClearEnvelope() throws {
        let v1JSON = """
        {"v":1,"m":"devbox","p":3,"k":"claude","s":"waiting","msg":"Need approval","t":1700000000,"w":"Platform","tb":"tests","pj":"clotho","tool":"Bash","cmd":"cargo test","rq":"req-9","nu":true}
        """
        guard case .alert(let v1) = try PushEnvelope.decode(from: Data(v1JSON.utf8)) else {
            return XCTFail("expected alert envelope")
        }
        XCTAssertEqual(v1.version, 1)
        XCTAssertEqual(v1.tier, .action)
        XCTAssertTrue(v1.hasPermissionRequest)
        XCTAssertEqual(v1.category, .permission)
        XCTAssertEqual(v1.notificationIdentifier, "agent.devbox.3")
        XCTAssertEqual(v1.threadIdentifier, "devbox")

        let uuid = "550E8400-E29B-41D4-A716-446655440000"
        let v2JSON = """
        {
          "v": 2, "m": "\(uuid) My Studio", "p": 4, "k": "claude", "s": "done", "msg": "Finished refactor.", "t": 1700000200,
          "w": "Platform", "wid": 11, "tb": "refactor", "pj": "clotho", "d": 180, "sm": "Refactored parser.",
          "nu": false, "tr": "r", "src": "hook", "replyable": true, "gc": "+128 −32 · 6f",
          "choices": ["Merge", "Rebase"], "ny": [3],
          "batch": [
            {"p": 4, "tb": "refactor", "k": "claude", "sm": "Refactored parser."},
            {"p": 5, "tb": "docs", "k": "codex", "sm": "Updated README"}
          ]
        }
        """
        guard case .alert(let v2) = try PushEnvelope.decode(from: Data(v2JSON.utf8)) else {
            return XCTFail("expected v2 alert envelope")
        }
        XCTAssertEqual(v2.tier, .review)
        XCTAssertEqual(v2.machineID, uuid)
        XCTAssertEqual(v2.machineName, "My Studio")
        XCTAssertEqual(v2.notificationIdentifier, "agent.\(uuid).4")
        XCTAssertEqual(v2.threadIdentifier, "\(uuid)/11")
        XCTAssertEqual(v2.category, .review)
        XCTAssertEqual(v2.needsYouPanes, [3])
        XCTAssertEqual(v2.choices, ["Merge", "Rebase"])
        XCTAssertEqual(v2.batch?.count, 2)

        // Default machineName uses parsed display name (without UUID prefix), and batch excludes primary pane 4.
        let defaultNotice = v2.notice()
        XCTAssertEqual(defaultNotice.title, "Done · Platform › refactor")
        XCTAssertEqual(defaultNotice.subtitle, "Claude · My Studio · clotho · 3m · +128 −32 · 6f")
        XCTAssertEqual(defaultNotice.body, "Refactored parser. (+1 more finished)")

        // Batch containing only the primary pane adds no "(+N more finished)" suffix.
        var singleBatch = v2
        singleBatch.batch = [PushBatchItem(pane: 4, tab: "refactor", kind: "claude", summary: "Refactored parser.")]
        XCTAssertEqual(singleBatch.notice().body, "Refactored parser.")

        // Explicit `replyable: true` yields a replyable category even for custom/unknown agent kinds;
        // explicit `replyable: false` suppresses reply category even for coding agents.
        var customReplyable = v2
        customReplyable.kind = "custom-runner"
        customReplyable.tierCode = "a"
        customReplyable.replyable = true
        XCTAssertEqual(customReplyable.category, .question)
        var nonReplyable = v2
        nonReplyable.replyable = false
        XCTAssertNil(nonReplyable.category)

        let clearJSON = """
        {"v": 2, "op": "clear", "m": "\(uuid) My Studio", "cleared": [3, 4], "ny": [9], "pad": "xxxx"}
        """
        guard case .clear(let clear) = try PushEnvelope.decode(from: Data(clearJSON.utf8)) else {
            return XCTFail("expected clear envelope")
        }
        XCTAssertEqual(clear.machineID, uuid)
        XCTAssertEqual(clear.machineName, "My Studio")
        XCTAssertEqual(clear.cleared, [3, 4])
        XCTAssertEqual(clear.needsYouPanes, [9])
        XCTAssertEqual(clear.clearedIdentifiers, ["agent.\(uuid).3", "agent.\(uuid).4"])
    }

    func testClothodBackendHooksNilAgentsSendsAllSupportedAgents() async throws {
        let daemon = ScriptedDaemon(features: ["hooks"])
        let backend = ClothodBackend(configuration: .init(transport: daemon, clientName: "test"))
        try await backend.start()
        defer { backend.stop() }
        try await daemon.waitFor { $0.contains { $0.method == "events.subscribe" } }

        _ = try await backend.hooksInstall(agents: nil)
        _ = try await backend.hooksUninstall(agents: nil)

        let installCall = try XCTUnwrap(daemon.calls.first { $0.method == "hooks.install" })
        let uninstallCall = try XCTUnwrap(daemon.calls.first { $0.method == "hooks.uninstall" })
        XCTAssertEqual(installCall.params?["agents"] as? [String], AgentHookStatus.supportedAgents)
        XCTAssertEqual(uninstallCall.params?["agents"] as? [String], AgentHookStatus.supportedAgents)
        XCTAssertEqual(AgentHookStatus.supportedAgents, ["claude", "codex", "antigravity", "copilot"])
        XCTAssertFalse(AgentHookStatus.supportedAgents.contains("gemini"), "gemini is retired: never installed")
    }

    /// `hooks.status` as clothod 0.1.38 sends it (antigravity, which can be `conflict` or `invalid`) and
    /// as 0.1.37 did (gemini): what the apps list, and where they offer an install.
    func testHookStatusListsAcrossDaemonVersions() throws {
        func decode(_ json: String) throws -> [AgentHookStatus] {
            try JSONDecoder().decode([AgentHookStatus].self, from: Data(json.utf8))
        }
        func line(_ agent: String, _ status: String, installed: Bool = false, extra: String = "") -> String {
            #"{"agent": "\#(agent)", "status": "\#(status)", "chained": false, "installed": \#(installed), "#
                + #""up_to_date": \#(installed), "file": "/h/\#(agent).json", "exists": true, "dir_exists": true\#(extra)}"#
        }

        // 0.1.38: antigravity's file holds someone else's hooks.
        let new = try decode("[" + [
            line("claude", "installed", installed: true), line("codex", "not_installed"),
            line("antigravity", "conflict", extra: #", "error": "hooks.json has hooks Clotho didn't write""#),
            line("copilot", "outdated", installed: true),
        ].joined(separator: ",") + "]")
        XCTAssertEqual(new.map(\.agent), AgentKind.hookable)
        XCTAssertEqual(AgentHookStatus.listed(new), new, "nothing retired: every line stays, in order")
        let conflict = try XCTUnwrap(new.first { $0.agent == "antigravity" })
        XCTAssertEqual(conflict.status, .conflict)
        XCTAssertEqual(conflict.error, "hooks.json has hooks Clotho didn't write")
        XCTAssertFalse(conflict.isRetired)
        XCTAssertFalse(conflict.isThere)
        XCTAssertFalse(conflict.offersInstall)
        XCTAssertEqual(new.map(\.offersInstall), [false, true, false, true])
        XCTAssertEqual(new.map(\.isThere), [true, false, false, true])

        let invalid = try XCTUnwrap(try decode("[" + line("antigravity", "invalid", extra: #", "error": "not JSON""#) + "]").first)
        XCTAssertEqual(invalid.status, .invalid)
        XCTAssertFalse(invalid.isThere)
        XCTAssertFalse(invalid.offersInstall)

        // 0.1.37: gemini, not installed. The line goes: there is nothing to remove and no install to offer.
        let old = try decode("[" + [
            line("claude", "installed", installed: true), line("codex", "not_installed"),
            line("gemini", "not_installed"), line("copilot", "not_installed"),
        ].joined(separator: ",") + "]")
        XCTAssertEqual(AgentHookStatus.listed(old).map(\.agent), ["claude", "codex", "copilot"])

        // 0.1.37 with the gemini hook installed: the line stays so it can be removed, with no install.
        for status in ["installed", "outdated"] {
            let kept = try decode("[" + [
                line("claude", "installed", installed: true), line("codex", "not_installed"),
                line("gemini", status, installed: true), line("copilot", "not_installed"),
            ].joined(separator: ",") + "]")
            XCTAssertEqual(AgentHookStatus.listed(kept).map(\.agent), ["claude", "codex", "gemini", "copilot"], status)
            let gemini = try XCTUnwrap(AgentHookStatus.listed(kept).first { $0.agent == "gemini" })
            XCTAssertTrue(gemini.isRetired)
            XCTAssertTrue(gemini.isThere)
            XCTAssertFalse(gemini.offersInstall, status)
        }

        // A status this client doesn't know: the `installed` flag says whether the hook is there.
        let unknown = try decode("[" + line("gemini", "half", installed: true) + "," + line("gemini", "half") + "]")
        XCTAssertEqual(unknown.map(\.status), [.unknown, .unknown])
        XCTAssertEqual(unknown.map(\.isThere), [true, false])
        XCTAssertEqual(AgentHookStatus.listed(unknown).count, 1)
        XCTAssertFalse(AgentHookStatus(agent: "codex", status: .unknown, installed: false, upToDate: false, file: "").offersInstall)
    }

    @MainActor
    func testFakeBackendAndModelStoreV2EventsAndMethods() async throws {
        let backend = FakeBackend(extraFeatures: ["presence", "alerts.v2", "agent.rich", "hooks"])
        let store = ModelStore(backend: backend)
        var resolvedEvents: [(PaneID, UInt64?)] = []
        store.onAgentResolved = { pane, id in resolvedEvents.append((pane, id)) }
        var hooksEvents: [HooksMutationResult] = []
        store.onHooks = { hooksEvents.append($0) }

        try await store.start()
        defer { store.stop() }
        let ws = try await backend.createWorkspace(name: "Work")

        // Presence
        try await store.sendPresence(state: .focused, focusedPanes: [ws.pane], deviceID: "mac-1")
        XCTAssertEqual(backend.presenceCalls.last, .init(state: .focused, focusedPanes: [ws.pane], deviceID: "mac-1"))

        // Notify policy across scopes
        let panePolicy = try await store.setNotifyPolicy(scope: .pane, id: ws.pane, mode: .some(.actionOnly),
                                                         watchOnce: true, snoozeUntil: .some(9999))
        XCTAssertEqual(panePolicy.notifyMode, .actionOnly)
        XCTAssertTrue(panePolicy.watchOnce)
        XCTAssertEqual(panePolicy.snoozeUntil, 9999)

        let clearedPolicy = try await store.setNotifyPolicy(scope: .pane, id: ws.pane, mode: .some(nil),
                                                            watchOnce: false, snoozeUntil: .some(nil))
        XCTAssertNil(clearedPolicy.notifyMode)
        XCTAssertFalse(clearedPolicy.watchOnce)
        XCTAssertNil(clearedPolicy.snoozeUntil)

        // Settings min_turn_secs
        let updated = try await store.changeSettings(.init(minTurnSecs: 90))
        XCTAssertEqual(updated.minTurnSecs, 90)

        // Push log
        backend.setPushLog([
            PushDecisionEntry(at: 100, decision: "sent", pane: ws.pane, agent: "claude", state: "waiting",
                              tier: "action", label: "Work › zsh", devices: 1)
        ])
        let log = try await store.pushLog(limit: 10)
        XCTAssertEqual(log.entries.count, 1)

        // Hooks
        backend.setHooks([
            AgentHookStatus(agent: "claude", status: .notInstalled, installed: false, upToDate: false, file: "~/.claude/settings.json")
        ])
        let initialHooks = try await store.loadHooks()
        XCTAssertEqual(initialHooks.first?.installed, false)
        let installed = try await store.installHooks(agents: ["claude"])
        XCTAssertEqual(installed.agents.first?.installed, true)

        // Agent resolved on ack
        backend.setAgent(ws.pane, AgentInfo(kind: "claude", state: .waiting, attention: true, tier: .action))
        try await Task.sleep(nanoseconds: 50_000_000)
        try await backend.ackAgent(ws.pane)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(resolvedEvents.last?.0, ws.pane)
        XCTAssertNotNil(resolvedEvents.last?.1)
        XCTAssertEqual(hooksEvents.count, 1)
    }
}
