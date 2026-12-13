import XCTest
import ClothoFake
@testable import ClothoKit

/// The agent's `idle` and `plain_text` flags: decoding, the rules that follow from them (no attention,
/// no Done wording, no Markdown), and the fake's events when a wait goes idle.
final class IdleAndPlainTextTests: XCTestCase {
    private static let markdownish = "Approve Bash: touch `x_y` *now* [a](http://example.invalid)"

    private func decode(_ json: String) throws -> AgentInfo {
        try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    // MARK: Decoding

    /// The daemon's two idle shapes: an osc agent (with `plain_text`) and a hooked one (without).
    func testDecodesTheTwoWireShapes() throws {
        let osc = try decode("""
        {"kind":"antigravity","state":"done","source":"osc","message":null,"since":1765500000.5,\
        "attention":false,"idle":true,"plain_text":true}
        """)
        XCTAssertEqual(osc.idle, true)
        XCTAssertEqual(osc.plainText, true)
        XCTAssertTrue(osc.isIdle)
        XCTAssertTrue(osc.drawsPlainText)

        let hooked = try decode("""
        {"kind":"antigravity","state":"done","source":"hook","since":1765500000.5,"attention":false,\
        "session":"s1","idle":true}
        """)
        XCTAssertEqual(hooked.idle, true)
        XCTAssertNil(hooked.plainText)
        XCTAssertTrue(hooked.isIdle)
        XCTAssertFalse(hooked.drawsPlainText)
    }

    func testAbsentKeysMeanFalse() throws {
        let plain = try decode(#"{"kind":"claude","state":"done","source":"hook","attention":true}"#)
        XCTAssertNil(plain.idle)
        XCTAssertNil(plain.plainText)
        XCTAssertFalse(plain.isIdle)
        XCTAssertFalse(plain.drawsPlainText)
        XCTAssertFalse(plain.readsAsIdle)
        XCTAssertTrue(plain.needsAttention)
        let explicit = try decode(#"{"kind":"claude","state":"done","idle":false,"plain_text":false}"#)
        XCTAssertFalse(explicit.isIdle)
        XCTAssertFalse(explicit.drawsPlainText)
    }

    func testRoundTrip() throws {
        let info = AgentInfo(kind: "antigravity", state: .done, source: "hook", attention: false, idle: true, plainText: true)
        let data = try JSONEncoder().encode(info)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["idle"] as? Bool, true)
        XCTAssertEqual(object["plain_text"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(AgentInfo.self, from: data), info)

        let without = try JSONEncoder().encode(AgentInfo(kind: "claude", state: .done))
        let bare = try XCTUnwrap(JSONSerialization.jsonObject(with: without) as? [String: Any])
        XCTAssertNil(bare["idle"])
        XCTAssertNil(bare["plain_text"])
    }

    // MARK: An idle agent

    func testAnIdleAgentRests() {
        let waiting = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", attention: true, needsUser: true)
        // Defence only: the daemon never sends idle with attention, and even then it doesn't count.
        for attention in [true, false, nil] as [Bool?] {
            let idle = AgentInfo(kind: "antigravity", state: .done, source: "hook", message: nil, since: 200,
                                 attention: attention, turnStarted: 100, idle: true)
            let name = "attention \(String(describing: attention))"
            XCTAssertTrue(idle.isIdle, name)
            XCTAssertFalse(idle.needsAttention, name)
            XCTAssertNil(idle.attentionGroup, name)
            XCTAssertEqual(idle.statusGroup, .working, name)
            XCTAssertNil(idle.activeStatusGroup, name)
            XCTAssertFalse(idle.notifiesRise(from: waiting), name)
            XCTAssertFalse(idle.notifiesRise(from: nil), name)
            XCTAssertEqual(idle.effectiveTier, .passive, name)
            XCTAssertNil(idle.headline, name)
            XCTAssertNil(idle.turnDuration, "no stale turn: \(name)")
            XCTAssertTrue(idle.readsAsIdle, name)
            XCTAssertFalse(idle.isQuiet, name)
        }
        // The same done without the flag is a finished turn.
        let done = AgentInfo(kind: "antigravity", state: .done, source: "hook", since: 200, attention: true, turnStarted: 100)
        XCTAssertEqual(done.attentionGroup, .done)
        XCTAssertEqual(done.turnDuration, 100)
        XCTAssertFalse(done.readsAsIdle)
        XCTAssertTrue(done.notifiesRise(from: waiting.with(attention: false)))
    }

    func testReadsAsIdle() {
        XCTAssertEqual(AgentStatusGroup.idleTitle, "Idle")
        XCTAssertTrue(AgentInfo(kind: "claude", state: .done, idle: true).readsAsIdle)
        XCTAssertTrue(AgentInfo(kind: "claude", state: .waiting).readsAsIdle, "detected as quiet")
        XCTAssertTrue(AgentInfo(kind: "claude", state: .waiting, attention: false).readsAsIdle)
        XCTAssertFalse(AgentInfo(kind: "claude", state: .waiting, attention: true).readsAsIdle)
        XCTAssertFalse(AgentInfo(kind: "claude", state: .done, attention: false).readsAsIdle, "a resolved done")
        XCTAssertFalse(AgentInfo(kind: "claude", state: .running).readsAsIdle)
    }

    func testAnIdleNoticeNeverSaysDone() {
        for needsUser in [true, false, nil] as [Bool?] {
            for tab in ["agy", nil] as [String?] {
                for workspace in ["Platform", nil] as [String?] {
                    let idle = AgentInfo(kind: "antigravity", state: .done, source: "hook", since: 200, attention: false,
                                         turnStarted: 100, needsUser: needsUser, idle: true)
                    let notice = AgentNotice(info: idle, machine: "devbox", workspace: workspace, cwd: "/src/api-server", tab: tab)
                    let text = [notice.title, notice.subtitle, notice.body].joined(separator: "\n")
                    XCTAssertFalse(text.contains("is done"), text)
                    XCTAssertFalse(text.contains("Done"), text)
                    XCTAssertFalse(text.contains("finished"), text)
                    XCTAssertTrue(notice.title.contains("is idle"), notice.title)
                }
            }
        }
        // The plain init's flag does the same; without it, the title as before.
        func plain(idle: Bool) -> AgentNotice {
            AgentNotice(kind: "claude", state: "done", machine: "devbox", workspace: "Platform", project: nil, duration: nil,
                        result: nil, tool: nil, toolInput: nil, needsUser: false, tab: "cargo test", idle: idle)
        }
        XCTAssertEqual(plain(idle: true).title, "Platform · Claude is idle")
        XCTAssertEqual(plain(idle: false).title, "Done · Platform › cargo test")
    }

    // MARK: Plain text

    private func waiting(source: String, plainText: Bool?) -> AgentInfo {
        AgentInfo(kind: "antigravity", state: .waiting, source: source, message: Self.markdownish, attention: true,
                  tool: "run_command", toolInput: "touch x", needsUser: true, plainText: plainText)
    }

    func testAFlaggedHookAgentStaysPlain() {
        let agent = waiting(source: "hook", plainText: true)
        XCTAssertTrue(agent.drawsPlainText)
        XCTAssertFalse(agent.isOscSourced)
        XCTAssertEqual(agent.headline, Self.markdownish)
        XCTAssertEqual(agent.result, Self.markdownish)
        XCTAssertEqual(AgentNotice(info: agent, machine: "devbox").body, Self.markdownish)
        // Who can answer stays on the source.
        XCTAssertTrue(agent.isHookSourced)
        // The summary is plain too, behind the message.
        var summarised = agent
        summarised.message = nil
        summarised.summary = "wants `x_y`"
        XCTAssertEqual(summarised.headline, "wants `x_y`")
    }

    func testWithoutTheFlagAHookAgentIsCleanedAsBefore() {
        for flag in [nil, false] as [Bool?] {
            let agent = waiting(source: "hook", plainText: flag)
            XCTAssertFalse(agent.drawsPlainText)
            for text in [agent.headline, agent.result, AgentNotice(info: agent, machine: "devbox").body] {
                let text = try? XCTUnwrap(text)
                XCTAssertNotEqual(text, Self.markdownish)
                XCTAssertEqual(text?.contains("]("), false, text ?? "nil")
                XCTAssertEqual(text?.contains("`"), false, text ?? "nil")
            }
        }
    }

    func testAnOscAgentIsPlainWithoutTheFlag() {
        let agent = waiting(source: "osc", plainText: nil)
        XCTAssertTrue(agent.drawsPlainText)
        XCTAssertEqual(agent.headline, Self.markdownish)
        XCTAssertEqual(agent.result, Self.markdownish)
        XCTAssertEqual(AgentNotice(info: agent, machine: "devbox").body, Self.markdownish)
    }

    // MARK: Push

    private func push(_ extra: String) throws -> PushAlertPayload {
        let message = Self.markdownish.replacingOccurrences(of: "\"", with: "\\\"")
        let json = """
        {"v":2,"m":"devbox","p":7,"k":"antigravity","s":"waiting","msg":"\(message)","t":1765500000,\
        "w":"Platform","tool":"run_command","cmd":"touch x","nu":true\(extra)}
        """
        return try JSONDecoder().decode(PushAlertPayload.self, from: Data(json.utf8))
    }

    func testPushPlainTextFlag() throws {
        let flagged = try push(#","src":"hook","pt":true"#)
        XCTAssertEqual(flagged.plainText, true)
        XCTAssertTrue(flagged.drawsPlainText)
        XCTAssertEqual(flagged.notice().body, Self.markdownish)

        let unflagged = try push(#","src":"hook""#)
        XCTAssertNil(unflagged.plainText)
        XCTAssertFalse(unflagged.drawsPlainText)
        XCTAssertNotEqual(unflagged.notice().body, Self.markdownish)
        XCTAssertFalse(unflagged.notice().body.contains("]("))

        let osc = try push(#","src":"osc""#)
        XCTAssertTrue(osc.drawsPlainText)
        XCTAssertEqual(osc.notice().body, Self.markdownish)

        // Who can answer doesn't follow the flag.
        XCTAssertEqual(flagged.canReply, unflagged.canReply)
        XCTAssertFalse(osc.canReply)
        XCTAssertEqual(flagged.category, unflagged.category)
        let told = try push(#","src":"hook","pt":true,"replyable":false"#)
        XCTAssertFalse(told.canReply)
        // Only the body differs.
        XCTAssertEqual(flagged.notice().title, unflagged.notice().title)
        XCTAssertEqual(flagged.notice().subtitle, unflagged.notice().subtitle)

        // Round trip.
        let data = try JSONEncoder().encode(flagged)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["pt"] as? Bool, true)
        XCTAssertEqual(try JSONDecoder().decode(PushAlertPayload.self, from: data), flagged)
        let bare = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(unflagged)) as? [String: Any])
        XCTAssertNil(bare["pt"])
    }

    // MARK: History

    private func entry(_ json: String) throws -> AgentHistoryEntry {
        try JSONDecoder().decode(AgentHistoryEntry.self, from: Data(json.utf8))
    }

    func testHistoryPlainText() throws {
        let flagged = try entry(#"{"at":100,"event":"state","kind":"antigravity","state":"waiting","from":"running","message":"touch `x_y` *now*","source":"hook","plain_text":true}"#)
        XCTAssertEqual(flagged.plainText, true)
        XCTAssertTrue(flagged.drawsPlainText)
        let shown = AgentHistoryStore.describe(flagged)
        XCTAssertEqual(shown.detail, "touch `x_y` *now* (from hook)", "the origin stays the source's")
        XCTAssertEqual(shown.what, "Working → Needs you")

        // Without the key: cleaned, as before.
        let unflagged = try entry(#"{"at":100,"event":"state","kind":"antigravity","state":"waiting","from":"running","message":"touch `x_y` *now*","source":"hook"}"#)
        XCTAssertNil(unflagged.plainText)
        XCTAssertNil(unflagged.idle)
        XCTAssertFalse(unflagged.drawsPlainText)
        XCTAssertEqual(AgentHistoryStore.describe(unflagged).detail, "touch x_y now (from hook)")

        // Osc: plain without the key, and its own origin phrase.
        let osc = try entry(#"{"at":100,"event":"update","kind":"other","state":"running","message":"a *b*","source":"osc"}"#)
        XCTAssertTrue(osc.drawsPlainText)
        XCTAssertEqual(AgentHistoryStore.describe(osc).detail, "a *b* (from a terminal notification)")
    }

    func testHistoryIdle() throws {
        let dropped = try entry(#"{"at":100,"event":"state","kind":"antigravity","state":"done","from":"waiting","source":"hook","idle":true}"#)
        XCTAssertEqual(dropped.idle, true)
        let shown = AgentHistoryStore.describe(dropped)
        XCTAssertEqual(shown.what, "Needs you → Idle")
        XCTAssertEqual(shown.tone, .secondary)
        XCTAssertNotEqual(shown.symbol, "checkmark.circle.fill")
        XCTAssertFalse(shown.what.contains("Done"))

        let first = AgentHistoryStore.describe(try entry(#"{"at":100,"event":"state","kind":"antigravity","state":"done","idle":true}"#))
        XCTAssertEqual(first.what, "Idle")
        XCTAssertEqual(first.tone, .secondary)

        // Without the key: Done, as before, even from a wait.
        let done = AgentHistoryStore.describe(try entry(#"{"at":100,"event":"state","kind":"antigravity","state":"done","from":"waiting","source":"hook"}"#))
        XCTAssertEqual(done.what, "Needs you → Done")
        XCTAssertEqual(done.symbol, "checkmark.circle.fill")
        XCTAssertEqual(done.tone, .success)

        // Two entries that differ only in the flags are both kept.
        var store = AgentHistoryStore()
        let a = AgentHistoryEntry(at: 100, event: "state", kind: "antigravity", state: "done")
        let b = AgentHistoryEntry(at: 100, event: "state", kind: "antigravity", state: "done", idle: true)
        XCTAssertEqual(store.append([a, b]), 2)
        XCTAssertEqual(store.append([a, b]), 0)
    }

    // MARK: The fake

    private func agentEvents(_ collector: FakeBackendTests.Collector) -> [SessionEvent] {
        collector.all.filter {
            switch $0 {
            case .agent, .agentResolved: return true
            default: return false
            }
        }
    }

    private func waitForAgentEvents(_ count: Int, _ collector: FakeBackendTests.Collector) async throws {
        for _ in 0..<500 where agentEvents(collector).count < count {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(agentEvents(collector).count, count)
    }

    /// A wait that goes idle: the idle `agent` event first, then `agent.resolved` with the wait's id,
    /// the daemon's order. No `running` in between.
    func testFakeWaitThenIdle() async throws {
        let fake = FakeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in fake.events { collector.add(event) } }
        defer { fake.stop(); reader.cancel() }
        try await fake.start()
        let pane = try await fake.createWorkspace(name: nil, spawn: SpawnOptions(command: ["/bin/sh"])).pane

        fake.setAgent(pane, AgentInfo(kind: "antigravity", state: .waiting, source: "hook", needsUser: true))
        var now = try await fake.getState().pane(pane)?.agent
        XCTAssertEqual(now?.attention, true)
        let id = try XCTUnwrap(now?.attentionId)

        fake.setAgent(pane, AgentInfo(kind: "antigravity", state: .done, source: "hook", idle: true))
        now = try await fake.getState().pane(pane)?.agent
        XCTAssertEqual(now?.isIdle, true)
        XCTAssertNil(now?.attention, "not forced up for an idle agent")
        XCTAssertEqual(now?.needsAttention, false)

        try await waitForAgentEvents(3, collector)
        let events = agentEvents(collector)
        guard events.count == 3 else { return }
        guard case let .agent(p1, idle) = events[1] else { return XCTFail("\(events[1])") }
        XCTAssertEqual(p1, pane)
        XCTAssertEqual(idle?.isIdle, true)
        XCTAssertEqual(idle?.state, .done)
        XCTAssertNotEqual(idle?.attention, true)
        guard case let .agentResolved(p2, attentionId) = events[2] else { return XCTFail("\(events[2])") }
        XCTAssertEqual(p2, pane)
        XCTAssertEqual(attentionId, id)
    }

    func testFakeIdleOnAnEmptyPaneRaisesNothing() async throws {
        let fake = FakeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in fake.events { collector.add(event) } }
        defer { fake.stop(); reader.cancel() }
        try await fake.start()
        let pane = try await fake.createWorkspace(name: nil, spawn: SpawnOptions(command: ["/bin/sh"])).pane

        fake.setAgent(pane, AgentInfo(kind: "antigravity", state: .done, source: "osc", idle: true, plainText: true))
        let now = try await fake.getState().pane(pane)?.agent
        XCTAssertNil(now?.attention)
        XCTAssertNil(now?.attentionId)
        XCTAssertEqual(now?.needsAttention, false)
        // A plain done still starts out needing attention.
        fake.setAgent(pane, AgentInfo(kind: "antigravity", state: .done, source: "osc"))
        let done = try await fake.getState().pane(pane)?.agent
        XCTAssertEqual(done?.attention, true)
        XCTAssertNotNil(done?.attentionId)

        try await waitForAgentEvents(2, collector)
        XCTAssertFalse(agentEvents(collector).contains { if case .agentResolved = $0 { return true } else { return false } })
    }
}

private extension AgentInfo {
    func with(attention: Bool?) -> AgentInfo {
        var copy = self
        copy.attention = attention
        return copy
    }
}
