import ClothoKit
import SwiftUI
import XCTest
@testable import Clotho

/// clothod 0.1.39's `idle` and `plain_text` as the phone words and draws them: an agent that rests and asks
/// nothing reads "Idle" (never "Done" or "Waiting") in its row, its caption, to VoiceOver and in the pane's
/// header, and text the daemon flags as plain shows as typed, whatever the agent's source.
@MainActor
final class IdleAgentTests: XCTestCase {
    private let machine = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let now = Date(timeIntervalSince1970: 10_000)
    private let typed = "Approve **Bash**:  touch `x_y`\n*now*"
    private let shown = "Approve **Bash**: touch `x_y` *now*"

    /// A fresh Antigravity at its prompt, as the daemon sends it: done, idle, nothing else.
    private var idle: AgentInfo {
        AgentInfo(kind: "antigravity", state: .done, source: "hook", since: 10_000 - 240, needsUser: false, idle: true)
    }

    private func row(_ info: AgentInfo, changes: PaneGit.Changes? = nil) -> AgentRow {
        AgentRow(machineID: machine, machineName: "devbox", pane: 1, tab: 1, workspace: "Platform", title: "api-server",
                 info: info, changes: changes)
    }

    func testStateLabelAndColour() {
        XCTAssertTrue(idle.readsAsIdle)
        XCTAssertEqual(idle.stateLabel, "Idle")
        XCTAssertEqual(idle.stateLabel, AgentStatusGroup.idleTitle)
        XCTAssertEqual(idle.stateColor, Color.secondary, "neutral, not Done's green")
        XCTAssertNotEqual(idle.state.label, idle.stateLabel, "the raw state still says Done: nothing shows it")

        // A detected agent gone quiet (waiting, no attention) and a muted wait read the same.
        let quiet = AgentInfo(kind: "claude", state: .waiting, since: 1)
        XCTAssertEqual(quiet.stateLabel, "Idle")
        XCTAssertEqual(quiet.stateColor, Color.secondary)
        let muted = AgentInfo(kind: "claude", state: .waiting, source: "hook", since: 1, attention: true, muted: true)
        XCTAssertEqual(muted.stateLabel, "Idle")

        // Everything else is its state, as before.
        let asking = AgentInfo(kind: "claude", state: .waiting, source: "hook", since: 1, attention: true)
        XCTAssertEqual(asking.stateLabel, "Waiting")
        XCTAssertEqual(asking.stateColor, Color.orange)
        let running = AgentInfo(kind: "claude", state: .running, source: "hook", since: 1)
        XCTAssertEqual(running.stateLabel, "Running")
        XCTAssertEqual(running.stateColor, Color.blue)
        for attention in [true, false, nil] as [Bool?] {
            let done = AgentInfo(kind: "claude", state: .done, source: "hook", since: 1, attention: attention)
            XCTAssertEqual(done.stateLabel, "Done", "a finished turn, seen or not, is Done")
            XCTAssertEqual(done.stateColor, Color.green)
        }
        let failed = AgentInfo(kind: "claude", state: .error, source: "hook", since: 1, attention: false)
        XCTAssertEqual(failed.stateLabel, "Error")
        XCTAssertEqual(failed.stateColor, Color.red)
        for state in AgentInfo.State.allCases where state != .waiting {
            let info = AgentInfo(kind: "claude", state: state, source: "hook", since: 1)
            XCTAssertEqual(info.stateLabel, state.label, "\(state)")
            XCTAssertEqual(info.stateColor, state.color, "\(state)")
        }
    }

    func testTheRowSaysIdle() {
        let row = row(idle)
        XCTAssertEqual(row.group, .working)
        XCTAssertEqual(row.status, "Idle")
        XCTAssertEqual(row.statusColor, Color.secondary)
        XCTAssertNil(row.summary, "nothing finished: nothing to say")
        XCTAssertFalse(row.wantsAttention)
        XCTAssertEqual(AgentRowView.captionTail(row, now: now), "Antigravity · Idle · 4m")
        XCTAssertEqual(AgentRowView.caption(row, now: now), "devbox · Antigravity · Idle · 4m", "the word is visible, not only spoken")
        let changes = PaneGit.Changes(uncommitted: .init(files: 6, added: 128, removed: 32))
        XCTAssertEqual(AgentRowView.caption(self.row(idle, changes: changes), now: now),
                       "devbox · Antigravity · Idle · 4m · +128 \u{2212}32 · 6 files")
        XCTAssertEqual(AgentRowView.captionTail(self.row(idle, changes: changes), now: now, includeChanges: false), "Antigravity · Idle · 4m")
        var timeless = idle
        timeless.since = nil
        XCTAssertEqual(AgentRowView.captionTail(self.row(timeless), now: now), "Antigravity · Idle")

        let spoken = AgentRowView.accessibilityText(row)
        XCTAssertEqual(spoken, "Platform › api-server, devbox · Antigravity · Idle")
        XCTAssertTrue(spoken.contains("· Idle"), spoken)
        XCTAssertFalse(spoken.contains("Done"), spoken)
        XCTAssertFalse(spoken.contains("Waiting"), spoken)

        // An agent at work, or one that asks, has no "Idle" in its caption.
        let running = self.row(AgentInfo(kind: "antigravity", state: .running, source: "hook", since: 10_000 - 240))
        XCTAssertEqual(AgentRowView.caption(running, now: now), "devbox · Antigravity · 4m")
        XCTAssertEqual(running.statusColor, Color.blue)
        let asking = self.row(AgentInfo(kind: "antigravity", state: .waiting, source: "hook", since: 10_000 - 240, attention: true, needsUser: true))
        XCTAssertEqual(AgentRowView.caption(asking, now: now), "devbox · Antigravity · 4m")
        XCTAssertEqual(asking.statusColor, Color.orange)
        // A finished turn the user resolved is still Done, in words and colour.
        let resolved = self.row(AgentInfo(kind: "antigravity", state: .done, source: "hook", since: 10_000 - 240, attention: false))
        XCTAssertEqual(resolved.status, "Done")
        XCTAssertEqual(resolved.statusColor, Color.green)
        XCTAssertEqual(AgentRowView.caption(resolved, now: now), "devbox · Antigravity · 4m")
    }

    /// The pane's briefing draws no card for an idle agent with nothing to show: no "Done" turn made up from
    /// its state.
    func testNoFallbackCardForAnIdleAgent() {
        XCTAssertNil(idle.message)
        XCTAssertNil(idle.prompt)
        XCTAssertNil(idle.tool)
        XCTAssertTrue(PaneBriefingView.fallbackCards(for: idle, plainTextOnly: false).isEmpty)
        XCTAssertTrue(PaneBriefingView.fallbackCards(for: idle, plainTextOnly: true).isEmpty)
        XCTAssertTrue(PaneBriefingView.fallbackCards(for: nil, plainTextOnly: false).isEmpty)
        // A finished turn with a message still gets its card.
        let done = AgentInfo(kind: "antigravity", state: .done, source: "hook", message: "All set", since: 1, attention: true)
        XCTAssertEqual(PaneBriefingView.fallbackCards(for: done, plainTextOnly: false).count, 1)
    }

    /// The daemon's `plain_text` covers the agent's current message and summary, not its turns: a hook-reported
    /// agent waiting on what its program printed (flagged) still has its earlier turns' replies drawn as
    /// Markdown. Only the fallback card, made from that message, is drawn as typed.
    func testAFlaggedAgentsTurnsStayMarkdown() {
        let flagged = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: typed, since: 1,
                                attention: true, needsUser: true, plainText: true)
        XCTAssertTrue(flagged.drawsPlainText)
        XCTAssertFalse(flagged.isOscSourced)
        let markdown = "Fixed **two** bugs in `parser.rs`."
        var store = AgentBriefingStore(pane: 1)
        store.merge(AgentTurnsResult(pane: 1, turns: [
            AgentTurn(turnId: 1, prompt: "Fix it", startedAt: 100, endedAt: 151, state: "done", fullReply: markdown),
        ]))
        let cards = PaneBriefingView.displayCards(briefing: store, agent: flagged)
        XCTAssertEqual(cards.map(\.id), [1])
        XCTAssertEqual(cards[0].replyBlocks, SafeMarkdown.parse(markdown))
        XCTAssertNotEqual(cards[0].replyBlocks, SafeMarkdown.plainTextBlocks(markdown), "the turn's reply was drawn as typed")
        // An osc-sourced agent's turns are as typed, as before.
        let osc = AgentInfo(kind: "mytool", state: .done, source: "osc", since: 1)
        XCTAssertEqual(PaneBriefingView.displayCards(briefing: store, agent: osc)[0].replyBlocks, SafeMarkdown.plainTextBlocks(markdown))

        // No turns at all: the fallback card, from the flagged message, as typed.
        let fallback = PaneBriefingView.displayCards(briefing: AgentBriefingStore(pane: 1), agent: flagged)
        XCTAssertEqual(fallback.map(\.id), [0])
        XCTAssertEqual(fallback[0].replyBlocks, SafeMarkdown.plainTextBlocks(typed))
        XCTAssertNotEqual(fallback[0].replyBlocks, SafeMarkdown.parse(typed))
    }

    /// When every real turn is left out as empty, the fallback card does not come back: an idle agent that
    /// keeps a message gets no made-up "Turn 0" card. With no turns at all it does (an older daemon).
    func testNoFallbackCardWhenTheTurnsAreAllEmpty() {
        let resting = AgentInfo(kind: "antigravity", state: .done, source: "hook", message: "Allow it?", since: 1,
                                needsUser: false, idle: true)
        var store = AgentBriefingStore(pane: 1)
        store.merge(AgentTurnsResult(pane: 1, turns: [AgentTurn(turnId: 1, startedAt: 100, endedAt: 151, state: "done")]))
        XCTAssertTrue(PaneBriefingView.displayCards(briefing: store, agent: resting).isEmpty)
        XCTAssertEqual(PaneBriefingView.displayCards(briefing: AgentBriefingStore(pane: 1), agent: resting).map(\.id), [0])
    }

    /// During a flagged wait the turn in progress shows the agent's current summary (the daemon fills it in),
    /// which `plain_text` covers: that card is as typed, stars and backticks kept, as the agent's row shows the
    /// same words. A finished turn beside it is still Markdown. Copy Summary on the card copies it as typed.
    func testTheTurnInProgressOfAFlaggedAgentIsAsTyped() {
        let flagged = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: typed, since: 1,
                                attention: true, needsUser: true, plainText: true)
        let markdown = "Fixed **two** bugs in `parser.rs`."
        var store = AgentBriefingStore(pane: 1)
        store.merge(AgentTurnsResult(pane: 1, turns: [
            AgentTurn(turnId: 1, prompt: "Fix it", startedAt: 100, endedAt: 151, state: "done", fullReply: markdown),
        ], active: AgentTurn(turnId: 2, startedAt: 160, state: "waiting", summary: typed)))
        let cards = PaneBriefingView.displayCards(briefing: store, agent: flagged)
        XCTAssertEqual(cards.map(\.id), [2, 1], "newest first")
        XCTAssertTrue(cards[0].isActive)
        XCTAssertEqual(cards[0].replyBlocks, SafeMarkdown.plainTextBlocks(typed))
        XCTAssertNotEqual(cards[0].replyBlocks, SafeMarkdown.parse(typed), "the wait's text was drawn as Markdown")
        XCTAssertEqual(cards[1].replyBlocks, SafeMarkdown.parse(markdown), "a finished turn's reply is Markdown")
        XCTAssertEqual(AgentBriefingStore.copyableSummary(for: cards[0].turn), typed, "Copy Summary keeps it as typed")
        // Unflagged, the turn in progress is Markdown as before.
        let plainHook = AgentInfo(kind: "claude", state: .running, source: "hook", message: typed, since: 1)
        XCTAssertEqual(PaneBriefingView.displayCards(briefing: store, agent: plainHook)[0].replyBlocks, SafeMarkdown.parse(typed))
    }

    /// A wait that starts no turn, beside turns that are all empty: the card made from the waiting message
    /// shows what the agent waits for, as typed when flagged. Not for an agent that is done or idle.
    func testAWaitingAgentsMessageShowsWhenTheTurnsAreAllEmpty() {
        var store = AgentBriefingStore(pane: 1)
        store.merge(AgentTurnsResult(pane: 1, turns: [AgentTurn(turnId: 1, startedAt: 100, endedAt: 151, state: "done")]))
        let waiting = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: typed, since: 1,
                                attention: true, needsUser: true, plainText: true)
        let cards = PaneBriefingView.displayCards(briefing: store, agent: waiting)
        XCTAssertEqual(cards.map(\.id), [0])
        XCTAssertEqual(cards.first?.replyBlocks, SafeMarkdown.plainTextBlocks(typed))
        let done = AgentInfo(kind: "antigravity", state: .done, source: "hook", message: "All set", since: 1, attention: true)
        XCTAssertTrue(PaneBriefingView.displayCards(briefing: store, agent: done).isEmpty)
        let silent = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", since: 1, attention: true)
        XCTAssertTrue(PaneBriefingView.displayCards(briefing: store, agent: silent).isEmpty, "nothing to show")
    }

    /// Copy Text's Last Reply takes a turn's full reply when it has one, else its summary (an empty full reply
    /// is none); and the turn in progress, whose summary is the agent's current one, is as typed when flagged.
    func testCopyTextLastReplyPrefersANonEmptyReply() {
        let hook = AgentInfo(kind: "claude", state: .done, source: "hook", since: 1)
        let turns = AgentTurnsResult(pane: 1, turns: [
            AgentTurn(turnId: 1, startedAt: 100, endedAt: 151, state: "done", summary: "Fixed the parser", fullReply: ""),
        ])
        XCTAssertEqual(CopyTextSheet.lastReply(turns: turns, agent: hook).text, "Fixed the parser")
        let flagged = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: typed, since: 1,
                                attention: true, needsUser: true, plainText: true)
        let waitingNow = AgentTurnsResult(pane: 1, turns: [], active: AgentTurn(turnId: 2, startedAt: 160, state: "waiting", summary: typed))
        let now = CopyTextSheet.lastReply(turns: waitingNow, agent: flagged)
        XCTAssertEqual(now.text, typed)
        XCTAssertTrue(now.plain, "the turn in progress carries the agent's flagged summary")
        XCTAssertFalse(CopyTextSheet.lastReply(turns: waitingNow, agent: hook).plain)
    }

    /// Copy Text's Last Reply: a turn's reply is cleaned as usual though the agent is flagged; the flagged
    /// message (no turn has a reply) is copied as typed.
    func testCopyTextLastReplyIsPlainOnlyFromTheFlaggedMessage() {
        let flagged = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: typed, since: 1,
                                attention: true, needsUser: true, plainText: true)
        let reply = "Done.   \nSee `x`.  "
        let turns = AgentTurnsResult(pane: 1, turns: [
            AgentTurn(turnId: 1, startedAt: 100, endedAt: 151, state: "done", fullReply: reply),
            AgentTurn(turnId: 2, startedAt: 160, endedAt: 170, state: "done"),
        ])
        let fromTurn = CopyTextSheet.lastReply(turns: turns, agent: flagged)
        XCTAssertEqual(fromTurn.text, reply)
        XCTAssertFalse(fromTurn.plain, "a turn's reply is not covered by plain_text")
        XCTAssertEqual(CopyTextSheet.cleanLastReply(reply, plain: fromTurn.plain), TerminalCopy.smartClean(reply))
        XCTAssertNotEqual(TerminalCopy.smartClean(reply), CopyTextSheet.cleanLastReply(reply, plain: true), "the two ways must differ for this text")
        XCTAssertTrue(CopyTextSheet.lastReply(turns: turns, agent: AgentInfo(kind: "mytool", state: .done, source: "osc", since: 1)).plain)

        for none in [nil, AgentTurnsResult(pane: 1, turns: [AgentTurn(turnId: 2, startedAt: 160, endedAt: 170, state: "done")])] {
            let fromMessage = CopyTextSheet.lastReply(turns: none, agent: flagged)
            XCTAssertEqual(fromMessage.text, typed)
            XCTAssertTrue(fromMessage.plain)
            XCTAssertEqual(CopyTextSheet.cleanLastReply(typed, plain: true), typed)
        }
        let unflagged = AgentInfo(kind: "antigravity", state: .done, source: "hook", message: "All set", since: 1)
        XCTAssertFalse(CopyTextSheet.lastReply(turns: nil, agent: unflagged).plain)
    }

    /// A history entry the daemon flags `plain_text` is drawn as typed, whatever its source; an unflagged one
    /// from the same agent is Markdown, made plain.
    func testAFlaggedHistoryEntryIsPlainText() {
        func entry(source: String? = "hook", plainText: Bool?) -> AgentHistoryEntry {
            AgentHistoryEntry(at: 1, event: "state", kind: "antigravity", state: "waiting", from: "running", message: typed,
                              source: source, plainText: plainText)
        }
        XCTAssertTrue(entry(plainText: true).drawsPlainText)
        XCTAssertEqual(AgentHistoryRow.message(entry(plainText: true)), shown)
        XCTAssertEqual(AgentHistoryRow.message(entry(source: "osc", plainText: nil)), shown, "osc is plain as before")
        for plainText in [false, nil] as [Bool?] {
            let text = AgentHistoryRow.message(entry(plainText: plainText))
            XCTAssertEqual(text, PlainText.fromMarkdown(typed))
            XCTAssertFalse(text?.contains("**") ?? true)
        }
    }

    /// The pane's briefing leaves out a finished turn that has nothing to show (a wait that ended in idle: no
    /// prompt, no reply, no tools, no changes), which was a card reading only "Turn 1" and its duration.
    func testBriefingLeavesOutATurnWithNothingToShow() {
        func card(_ id: UInt64, prompt: String? = nil, summary: String? = nil, reply: String? = nil,
                  tools: [AgentTurnTool] = [], active: Bool = false) -> BriefingTurnCard {
            BriefingTurnCard(turn: AgentTurn(turnId: id, prompt: prompt, startedAt: 100, endedAt: active ? nil : 151,
                                             state: active ? "running" : "done", summary: summary, fullReply: reply,
                                             tools: tools), isActive: active)
        }
        let empty = card(1)
        XCTAssertNotNil(empty.durationText, "the empty turn still has a duration: that alone is no content")
        let cards = [empty, card(2, prompt: "  "), card(3, prompt: "Fix it"), card(4, summary: "Fixed"), card(5, reply: "Done."),
                     card(6, tools: [AgentTurnTool(name: "Bash", ok: true)]), card(7, active: true)]
        XCTAssertEqual(PaneBriefingView.cardsWithContent(cards).map(\.id), [3, 4, 5, 6, 7])
        XCTAssertTrue(PaneBriefingView.cardsWithContent([empty]).isEmpty)
    }

    /// Opened from the widget or a link, an idle agent's preview carries no state, so the staging sheet offers no
    /// Resolve; a finished turn's keeps "done", and a quiet wait's "waiting".
    func testCachedPreviewOfAnIdleAgentHasNoState() throws {
        let host = Machine(name: "devbox", host: "devbox", user: "user")
        let connection = MachineConnection(machine: host, transport: SSHTransport(machine: host))
        let done = AgentInfo(kind: "antigravity", state: .done, source: "hook", message: "All set", since: 1, attention: true)
        let quiet = AgentInfo(kind: "claude", state: .waiting, source: "hook", since: 1, attention: true, muted: true)
        XCTAssertTrue(quiet.readsAsIdle)
        var state = ModelState()
        state.workspaces = [Workspace(id: 1, name: "Platform", tabs: [
            ClothoKit.Tab(id: 10, activePane: 100,
                          layout: .split(id: 1, axis: .horizontal, ratio: 0.5, a: .pane(100),
                                         b: .split(id: 2, axis: .horizontal, ratio: 0.5, a: .pane(101), b: .pane(102)))),
        ])]
        state.panes = [Pane(id: 100, cols: 80, rows: 24, agent: idle), Pane(id: 101, cols: 80, rows: 24, agent: done),
                       Pane(id: 102, cols: 80, rows: 24, agent: quiet), Pane(id: 103, cols: 80, rows: 24)]
        connection.store.restore(CachedMachineState(state: state, lastSeen: now, daemonVersion: "0.1.39", instance: "abc",
                                                    featureNames: []))

        let resting = try XCTUnwrap(RootView.cachedPreview(machine: host.id, pane: 100, connection: connection))
        XCTAssertNil(resting.state, "nothing to resolve")
        XCTAssertEqual(resting.kind, "antigravity")
        XCTAssertEqual(resting.body, "")
        XCTAssertTrue(resting.title.hasPrefix("Platform"), resting.title)
        let finished = try XCTUnwrap(RootView.cachedPreview(machine: host.id, pane: 101, connection: connection))
        XCTAssertEqual(finished.state, "done")
        XCTAssertEqual(finished.body, "All set")
        // A wait that is quiet (detected, muted or resolved) reads Idle in its row, but its prompt may still be
        // there: it keeps its state, and with it the sheet's Resolve.
        XCTAssertEqual(try XCTUnwrap(RootView.cachedPreview(machine: host.id, pane: 102, connection: connection)).state, "waiting")
    }

    #if LIVE_ACTIVITIES
    /// An idle agent (the daemon's `idle`) has no turn to follow: Pane actions offers no "Follow on Lock Screen"
    /// for it and `follow` starts nothing (both ask `offersFollow`). Every other agent can be followed.
    func testAnIdleAgentIsNotOfferedFollow() {
        XCTAssertFalse(MachineConnection.offersFollow(idle))
        XCTAssertFalse(MachineConnection.offersFollow(AgentInfo(kind: "mytool", state: .done, source: "osc", idle: true)))
        // A quiet wait reads "Idle" too (`readsAsIdle`), but it may sit on a real permission prompt: it can be followed.
        let muted = AgentInfo(kind: "claude", state: .waiting, source: "hook", since: 1, attention: true, muted: true)
        XCTAssertTrue(muted.readsAsIdle)
        XCTAssertTrue(MachineConnection.offersFollow(muted), "a muted wait")
        XCTAssertTrue(MachineConnection.offersFollow(AgentInfo(kind: "claude", state: .waiting, since: 1)), "a wait, resolved or detected")
        XCTAssertTrue(MachineConnection.offersFollow(AgentInfo(kind: "antigravity", state: .running, source: "hook", since: 1)))
        XCTAssertTrue(MachineConnection.offersFollow(AgentInfo(kind: "antigravity", state: .waiting, source: "hook", since: 1,
                                                               attention: true, needsUser: true)))
        XCTAssertTrue(MachineConnection.offersFollow(AgentInfo(kind: "antigravity", state: .done, source: "hook", since: 1,
                                                               attention: false)), "a finished turn, resolved")
    }

    /// The Live Activity's first content for a hook-reported agent whose text is flagged `plain_text`: `pt` goes
    /// with it, so the activity's message line keeps the stars and backticks (a hook's `src` alone would read
    /// it as Markdown). Who can reply stays on the source.
    func testFirstContentKeepsFlaggedTextAsTyped() throws {
        let flagged = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: typed, since: 300, attention: true,
                                summary: "Approve Bash: touch x_y now", needsUser: true, plainText: true)
        let state = MachineConnection.activityState(flagged)
        XCTAssertEqual(state.pt, true)
        XCTAssertEqual(state.src, "hook")
        XCTAssertEqual(state.replyable, true)
        XCTAssertEqual(state.msg, shown, "the message as typed, before the summary")
        XCTAssertEqual(state.messageLine, shown, "and the activity doesn't read it as Markdown")

        // Without the flag: a coding agent's Markdown, no `pt` key at all.
        var unflagged = flagged
        unflagged.plainText = nil
        unflagged.summary = nil
        let plain = MachineConnection.activityState(unflagged)
        XCTAssertNil(plain.pt)
        XCTAssertFalse(plain.messageLine?.contains("**") ?? true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("\"pt\""))
        unflagged.plainText = false
        XCTAssertNil(MachineConnection.activityState(unflagged).pt, "false is not sent either")
        // An osc agent is plain by its source, as before, with no `pt`.
        let osc = AgentInfo(kind: "other", state: .waiting, source: "osc", message: typed, since: 300, attention: true)
        XCTAssertNil(MachineConnection.activityState(osc).pt)
        XCTAssertEqual(MachineConnection.activityState(osc).messageLine, shown)

        // The content state by its keys, as an update would carry it: `pt` wins over a hook's `src`; without it
        // (every machine today) the `src` rule stands, and an older activity's state still decodes.
        func decoded(_ json: String) throws -> AgentActivityAttributes.ContentState {
            try JSONDecoder().decode(AgentActivityAttributes.ContentState.self, from: Data(json.utf8))
        }
        let base = #""state":"waiting","kind":"antigravity","since":2,"started":1,"msg":"**stars** and `ticks`""#
        XCTAssertEqual(try decoded("{\(base),\"src\":\"hook\",\"pt\":true}").messageLine, "**stars** and `ticks`")
        XCTAssertEqual(try decoded("{\(base),\"src\":\"hook\",\"pt\":false}").messageLine, "stars and ticks")
        XCTAssertEqual(try decoded("{\(base),\"src\":\"hook\"}").messageLine, "stars and ticks")
        XCTAssertEqual(try decoded("{\(base),\"src\":\"osc\"}").messageLine, "**stars** and `ticks`")
        XCTAssertNil(try decoded("{\(base)}").pt)
        XCTAssertEqual(try JSONDecoder().decode(AgentActivityAttributes.ContentState.self, from: JSONEncoder().encode(state)), state)
    }
    #endif
}
