import ClothoKit
import XCTest
@testable import Clotho

/// The Overview's model: which agents get a card and in which lane, what a card says, the filter, the
/// grid and its arrow-key moves.
@MainActor
final class OverviewModelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 10_000)
    private let everything: Set<Hello.Feature> = [.git, .gitChanges, .peek]

    private func entry(_ pane: PaneID, _ state: AgentInfo.State, attention: Bool? = true, needsUser: Bool? = nil,
                       settling: Bool? = nil, muted: Bool? = nil, message: String? = nil, ago: Double? = 120,
                       took: Double? = nil, requests: [PermissionRequest]? = nil, kind: String = "claude",
                       machine: MachineKey = "local", machineName: String = "devbox", workspace: String? = "clotho",
                       tab: String? = "alerts", canMute: Bool = true) -> AgentEntry {
        let since = ago.map { now.timeIntervalSince1970 - $0 }
        var entry = AgentEntry(machine: machine, machineName: machineName, pane: pane,
                               workspace: workspace.map { Workspace(id: 1, name: $0, tabs: []) },
                               tab: Tab(id: TabID(pane + 100), activePane: pane, layout: .pane(pane)), paneTitle: "zsh", tabTitle: tab,
                               info: AgentInfo(kind: kind, state: state, source: "hook", message: message, since: since,
                                               attention: attention, muted: muted,
                                               turnStarted: since.flatMap { since in took.map { since - $0 } },
                                               requests: requests, needsUser: needsUser, settling: settling),
                               canReply: false)
        entry.canMute = canMute
        return entry
    }

    private func source(_ features: Set<Hello.Feature>? = nil, git: [PaneID: PaneGit] = [:], machine: MachineKey = "local") -> OverviewSource {
        OverviewSource(features: [machine: features ?? everything],
                       git: Dictionary(uniqueKeysWithValues: git.map { (PaneKey(machine: machine, pane: $0.key), $0.value) }))
    }

    private func card(_ entry: AgentEntry, _ source: OverviewSource = OverviewSource()) -> OverviewCard {
        OverviewCard(entry, source: source, now: now)!
    }

    private func cards(_ entries: [AgentEntry], _ source: OverviewSource = OverviewSource()) -> [OverviewCard] {
        OverviewModel.cards(OverviewModel.lanes(entries, source: source, now: now))
    }

    private let threeLanes: [AgentStatusGroup] = [.needsYou, .working, .done]

    /// Each lane's panes, lane by lane.
    private func panes(_ lanes: [(lane: AgentStatusGroup, cards: [OverviewCard])]) -> [[PaneID]] {
        lanes.map { $0.cards.map(\.key.pane) }
    }

    /// The three lanes are there, and none has a card.
    private func assertThreeLanesAndNoCards(_ lanes: [(lane: AgentStatusGroup, cards: [OverviewCard])], _ what: String = "",
                                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(lanes.map(\.lane), threeLanes, what, file: file, line: line)
        XCTAssertEqual(panes(lanes), [[], [], []], what, file: file, line: line)
    }

    // MARK: Lanes

    func testLanesHoldTheMarkedAgentsInScreenOrder() {
        let lanes = OverviewModel.lanes([
            entry(1, .running, attention: nil, ago: 300),
            entry(2, .waiting, ago: 60),
            entry(3, .done, needsUser: false, ago: 500),
            entry(4, .error, ago: 900),
            entry(5, .waiting, ago: 400),
            entry(6, .running, attention: nil, ago: 20),
            entry(7, .done, needsUser: true, ago: 200),
            entry(8, .done, needsUser: false, ago: 30),
        ], now: now)
        XCTAssertEqual(lanes.map(\.lane), [.needsYou, .working, .done])
        XCTAssertEqual(lanes[0].cards.map(\.key.pane), [4, 5, 7, 2], "the longest wait first, the failed one among them")
        XCTAssertEqual(lanes[0].cards.map(\.mark), [.error, .needsYou, .needsYou, .needsYou])
        XCTAssertEqual(lanes[1].cards.map(\.key.pane), [6, 1], "the most recent first")
        XCTAssertEqual(lanes[2].cards.map(\.key.pane), [8, 3])
        XCTAssertTrue(lanes.allSatisfy { lane in lane.cards.allSatisfy { $0.lane == lane.lane } })
    }

    func testAgentsWithNoMarkHaveNoCard() {
        let quiet = [
            entry(1, .waiting, attention: false),
            entry(2, .done, attention: false, needsUser: true),
            entry(3, .done, attention: false, settling: true),
            entry(4, .done, attention: true, needsUser: true, settling: true),
            entry(5, .waiting, muted: true),
            entry(6, .unknown, attention: nil),
        ]
        assertThreeLanesAndNoCards(OverviewModel.lanes(quiet, now: now), "the lanes stay, with no card")
        for entry in quiet { XCTAssertNil(OverviewCard(entry, now: now), "pane \(entry.pane)") }
    }

    /// `entry` with the daemon's newer flags (`idle`, `plain_text`) set on its agent.
    private func flagged(_ entry: AgentEntry, _ change: (inout AgentInfo) -> Void) -> AgentEntry {
        var info = entry.info
        change(&info)
        var copy = AgentEntry(machine: entry.machine, machineName: entry.machineName, pane: entry.pane, workspace: entry.workspace,
                              tab: entry.tab, paneTitle: entry.paneTitle, tabTitle: entry.tabTitle, info: info, canReply: entry.canReply)
        copy.canMute = entry.canMute
        return copy
    }

    /// An agent the daemon reports idle has no card, whatever its attention says, so there is nothing to
    /// resolve (a card's `canResolve` is the agent's `needsAttention`).
    func testAnIdleAgentHasNoCardAndNothingToResolve() {
        let idle = flagged(entry(1, .done, attention: false, kind: "antigravity")) { $0.idle = true }
        let raised = flagged(entry(2, .done, attention: true, needsUser: true, kind: "antigravity")) { $0.idle = true }
        for entry in [idle, raised] {
            XCTAssertNil(OverviewCard(entry, now: now), "pane \(entry.pane)")
            XCTAssertFalse(entry.info.needsAttention, "pane \(entry.pane)")
            XCTAssertNil(entry.info.activeStatusGroup, "pane \(entry.pane)")
        }
        assertThreeLanesAndNoCards(OverviewModel.lanes([idle, raised], now: now))
        // Beside others it changes nothing of theirs.
        let lanes = OverviewModel.lanes([idle, entry(3, .done, needsUser: false), raised], now: now)
        XCTAssertEqual(lanes.map(\.lane), threeLanes)
        XCTAssertEqual(panes(lanes), [[], [], [3]], "only Done has a card")
        XCTAssertEqual(lanes[2].cards.map(\.canResolve), [true])
        XCTAssertTrue(OverviewModel.filter(OverviewModel.cards(lanes), query: "idle").isEmpty, "\"idle\" is no state word here")
    }

    /// A waiting agent's plain-text message (the daemon's `plain_text`) is the card's message as typed.
    func testAPlainTextAskIsTheMessageAsTyped() {
        let typed = "Approve Bash: touch `x_y` *now*"
        let wait = flagged(entry(1, .waiting, message: typed, kind: "antigravity")) { $0.plainText = true }
        XCTAssertEqual(card(wait).message, typed)
        XCTAssertTrue(card(wait).canResolve)
    }

    func testTheThreeLanesAreAlwaysThere() {
        let lanes = OverviewModel.lanes([entry(1, .done, needsUser: false), entry(2, .waiting, attention: false)], now: now)
        XCTAssertEqual(lanes.map(\.lane), threeLanes)
        XCTAssertEqual(lanes.map(\.cards.count), [0, 0, 1], "only Done has a card")
        XCTAssertEqual(lanes[2].cards.map(\.key), [PaneKey(machine: "local", pane: 1)])
        assertThreeLanesAndNoCards(OverviewModel.lanes([], now: now), "no agents at all")
        XCTAssertEqual(OverviewModel.laneOrder, threeLanes)
        XCTAssertEqual(OverviewModel.laneOrder.map(\.title), ["Needs you", "Working", "Done"])
    }

    func testAllLanesPadsAnyLanesToTheThree() {
        assertThreeLanesAndNoCards(OverviewModel.allLanes([]))
        let done = card(entry(1, .done, needsUser: false)), asks = card(entry(2, .waiting))
        let one = OverviewModel.allLanes([(lane: AgentStatusGroup.done, cards: [done])])
        XCTAssertEqual(one.map(\.lane), threeLanes)
        XCTAssertEqual(panes(one), [[], [], [1]])
        // Out of order: in the screen's order.
        let two = OverviewModel.allLanes([(lane: AgentStatusGroup.done, cards: [done]), (lane: AgentStatusGroup.needsYou, cards: [asks])])
        XCTAssertEqual(two.map(\.lane), threeLanes)
        XCTAssertEqual(panes(two), [[2], [], [1]])
        // Already the three: as they are.
        let all = mixedLanes()
        XCTAssertEqual(OverviewModel.allLanes(all).map(\.lane), threeLanes)
        XCTAssertEqual(panes(OverviewModel.allLanes(all)), panes(all))
    }

    // MARK: Title

    func testTitleCountsAgentsAndTheirMachines() {
        let six = cards((1...4).map { entry($0, .waiting) } + (5...6).map { entry($0, .running, attention: nil, machine: "m2", machineName: "macbook") })
        XCTAssertEqual(OverviewModel.title(cards: six), "Overview · 6 agents on 2 machines")
        XCTAssertEqual(OverviewModel.title(cards: Array(six.prefix(2))), "Overview · 2 agents on 1 machine")
        XCTAssertEqual(OverviewModel.title(cards: Array(six.prefix(1))), "Overview · 1 agent on 1 machine")
        XCTAssertEqual(OverviewModel.title(cards: []), "Overview · no agents")
    }

    // MARK: A card's text

    func testAgeFollowsTheMarksBuckets() {
        XCTAssertEqual(card(entry(1, .waiting, ago: 150)).age, "2 min")
        XCTAssertEqual(card(entry(1, .error, ago: 150)).age, "2 min")
        XCTAssertEqual(card(entry(1, .running, attention: nil, ago: 30)).age, "<1 min")
        XCTAssertEqual(card(entry(1, .running, attention: nil, ago: 3 * 3600 + 5)).age, "3 h")
        XCTAssertEqual(card(entry(1, .waiting, ago: 2 * 86400 + 5)).age, "2 d")
        XCTAssertEqual(card(entry(1, .waiting, ago: nil)).age, "", "no time from the daemon")
        // The same buckets as the pane header's text.
        for seconds in [0.0, 59, 60, 3599, 3600, 86399, 86400, 400_000] {
            let since = now.timeIntervalSince1970 - seconds
            XCTAssertEqual(OverviewCard.elapsed(since: since, now: now), AgentMark.working.elapsedText(since: since, now: now), "\(seconds) s")
            XCTAssertEqual("waiting " + OverviewCard.elapsed(since: since, now: now)!, AgentMark.needsYou.elapsedText(since: since, now: now))
        }
    }

    func testDoneSaysHowLongAgoAndHowLongItTook() {
        let done = card(entry(1, .done, needsUser: false, ago: 23 * 60, took: 8 * 60))
        XCTAssertEqual(done.age, "23 min ago")
        XCTAssertEqual(done.sub, "devbox · Claude · took 8 min")
        XCTAssertEqual(card(entry(1, .done, needsUser: false, ago: 10)).age, "<1 min ago")
        XCTAssertEqual(card(entry(1, .done, needsUser: false, ago: 10)).sub, "devbox · Claude", "no turn start, no took")
        XCTAssertEqual(card(entry(1, .done, needsUser: false, ago: nil)).age, "")
        // A finished turn that asks is in Needs you: it waits, and says nothing of the turn's length.
        let asks = card(entry(1, .done, needsUser: true, ago: 23 * 60, took: 8 * 60))
        XCTAssertEqual(asks.age, "23 min")
        XCTAssertEqual(asks.sub, "devbox · Claude")
    }

    func testSubLineNamesTheMachineTheAgentAndMuted() {
        XCTAssertEqual(card(entry(1, .waiting)).sub, "devbox · Claude")
        XCTAssertEqual(card(entry(1, .running, attention: nil, kind: "codex", machineName: "macbook")).sub, "macbook · Codex")
        let muted = card(entry(1, .running, muted: true))
        XCTAssertEqual(muted.sub, "devbox · Claude · muted")
        XCTAssertTrue(muted.isMuted)
        XCTAssertEqual(muted.mark, .working)
    }

    func testPermissionAskIsTheMessage() {
        let ask = card(entry(1, .waiting, message: "Claude needs your permission to use Bash",
                             requests: [PermissionRequest(id: "r1", tool: "Bash", summary: "cargo test --workspace"),
                                        PermissionRequest(id: "r2", tool: "Edit", summary: "main.rs")]))
        XCTAssertEqual(ask.message, "Run: cargo test --workspace")
        XCTAssertEqual(card(entry(1, .done, needsUser: false, message: "All tests pass.")).message, "All tests pass.")
        XCTAssertNil(card(entry(1, .running, attention: nil)).message)
    }

    func testPlaceActionsAndTab() {
        let waiting = card(entry(7, .waiting))
        XCTAssertEqual(waiting.place, "clotho › alerts")
        XCTAssertEqual(waiting.key, PaneKey(machine: "local", pane: 7))
        XCTAssertEqual(waiting.tab, 107)
        XCTAssertTrue(waiting.canResolve)
        XCTAssertTrue(waiting.canMute)
        let working = card(entry(8, .running, attention: nil, canMute: false))
        XCTAssertFalse(working.canResolve, "nothing to resolve while it works")
        XCTAssertFalse(working.canMute)
        XCTAssertEqual(card(entry(9, .waiting, workspace: nil, tab: nil)).place, "zsh", "outside any tab: the pane's title")
    }

    func testGitAndPeekFollowTheMachinesFeatures() {
        let changes = PaneGit.Changes(uncommitted: .init(files: 6, added: 128, removed: 32))
        let git = PaneGit(repo: "clotho", branch: "mac/overview", changes: changes)
        let full = card(entry(1, .waiting), source(git: [1: git]))
        XCTAssertEqual(full.branch, "mac/overview")
        XCTAssertEqual(full.branchText, "mac/overview")
        XCTAssertEqual(full.changes, changes)
        XCTAssertTrue(full.hasPeek)

        let noCounts = card(entry(1, .waiting), source([.git], git: [1: git]))
        XCTAssertEqual(noCounts.branch, "mac/overview")
        XCTAssertNil(noCounts.changes, "only with git.changes")
        XCTAssertFalse(noCounts.hasPeek)

        let noGit = card(entry(1, .waiting), source([.gitChanges, .peek], git: [1: git]))
        XCTAssertNil(noGit.branch, "nothing of git without the feature")
        XCTAssertNil(noGit.changes)
        XCTAssertEqual(noGit.branchText, "no repo")

        XCTAssertEqual(card(entry(2, .waiting), source(git: [1: git])).branchText, "no repo", "a pane outside a repo")
        let detached = PaneGit(repo: "clotho", branch: nil, head: "da86700")
        XCTAssertEqual(card(entry(1, .waiting), source(git: [1: detached])).branchText, "@da86700")
        XCTAssertFalse(card(entry(1, .waiting)).hasPeek, "a machine the source doesn't know")
    }

    // MARK: Spoken

    func testSpokenLabelSaysTheWholeCard() {
        let git = PaneGit(repo: "clotho", branch: "main", changes: .init(uncommitted: .init(files: 6, added: 128, removed: 32)))
        let ask = card(entry(1, .waiting, ago: 150, requests: [PermissionRequest(id: "r", tool: "Bash", summary: "cargo test")]),
                       source(git: [1: git]))
        XCTAssertEqual(ask.spoken, "Needs you: clotho › alerts. Run: cargo test. devbox, Claude. Waiting 2 min. Branch main. "
            + "128 lines added, 32 removed, in 6 files.")

        let done = card(entry(2, .done, needsUser: false, message: "All tests pass.", ago: 23 * 60, took: 8 * 60), source())
        XCTAssertEqual(done.spoken, "Done: clotho › alerts. All tests pass. devbox, Claude. Finished 23 min ago, took 8 min. No repo.")

        let failed = card(entry(3, .error, message: "API error", ago: 30))
        XCTAssertEqual(failed.spoken, "Error: clotho › alerts. API error. devbox, Claude. Waiting <1 min. No repo.")

        let working = card(entry(4, .running, muted: true, ago: nil, kind: "codex"))
        XCTAssertEqual(working.spoken, "Working: clotho › alerts. devbox, Codex, muted. No repo.")
    }

    // MARK: Filter

    private func mixed() -> [OverviewCard] {
        let git: [PaneID: PaneGit] = [1: PaneGit(repo: "clotho", branch: "fix/Relay-retry"), 3: PaneGit(repo: "site", branch: "main")]
        let local = cards([
            entry(1, .waiting, workspace: "Platform", tab: "cargo test"),
            entry(2, .error, ago: 300, workspace: "Platform", tab: "deploy"),
            entry(3, .running, attention: nil, kind: "codex", workspace: "Website", tab: "landing"),
        ], source(git: git))
        let remote = cards([
            entry(4, .done, needsUser: false, machine: "m2", machineName: "MacBook", workspace: "Docs", tab: "protocol"),
        ])
        return local + remote
    }

    func testFilterMatchesEveryField() {
        let all = mixed()
        func panes(_ query: String) -> [PaneID] { OverviewModel.filter(all, query: query).map(\.key.pane) }
        XCTAssertEqual(panes(""), [2, 1, 3, 4])
        XCTAssertEqual(panes("   "), [2, 1, 3, 4])
        XCTAssertEqual(panes("macbook"), [4], "the machine")
        XCTAssertEqual(panes("PLAT"), [2, 1], "the workspace, in any case")
        XCTAssertEqual(panes("landing"), [3], "the tab")
        XCTAssertEqual(panes("relay"), [1], "the branch")
        XCTAssertEqual(panes("codex"), [3], "the agent")
        XCTAssertEqual(panes("claude code"), [2, 1, 4], "the agent's full name")
        XCTAssertEqual(panes("devbox plat test"), [1], "every word, each in any field")
        XCTAssertEqual(panes("devbox docs"), [])
        XCTAssertEqual(panes("repo"), [], "\"no repo\" isn't a branch")
    }

    func testFilterByStateWords() {
        let all = mixed()
        func panes(_ query: String) -> [PaneID] { OverviewModel.filter(all, query: query).map(\.key.pane) }
        XCTAssertEqual(panes("needs"), [2, 1], "the failed one too")
        XCTAssertEqual(panes("needs you"), [2, 1])
        XCTAssertEqual(panes("Needs You deploy"), [2])
        XCTAssertEqual(panes("working"), [3])
        XCTAssertEqual(panes("done"), [4])
        XCTAssertEqual(panes("done working"), [3, 4])
        XCTAssertEqual(panes("done devbox"), [])
        XCTAssertEqual(panes("you"), [], "\"you\" alone is a word like any other")
    }

    func testFilteringLanesKeepsTheEmptiedOnes() {
        let lanes = OverviewModel.lanes([
            entry(1, .waiting, workspace: "Platform"), entry(2, .running, attention: nil, workspace: "Website"),
            entry(3, .done, needsUser: false, workspace: "Platform"),
        ], now: now)
        let left = OverviewModel.filter(lanes, query: "platform")
        XCTAssertEqual(left.map(\.lane), threeLanes)
        XCTAssertEqual(panes(left), [[1], [], [3]])
        XCTAssertEqual(OverviewModel.filter(lanes, query: "").map(\.lane), threeLanes)
        XCTAssertEqual(panes(OverviewModel.filter(lanes, query: "")), [[1], [2], [3]])
        assertThreeLanesAndNoCards(OverviewModel.filter(lanes, query: "zzz"))
    }

    // MARK: The lanes on screen

    /// `mixed()` in its lanes: Needs you 2 (failed) and 1, Working 3 (Codex), Done 4 (on the MacBook).
    private func mixedLanes() -> [(lane: AgentStatusGroup, cards: [OverviewCard])] {
        let all = mixed()
        return threeLanes.map { lane -> (lane: AgentStatusGroup, cards: [OverviewCard]) in
            (lane, all.filter { $0.lane == lane })
        }
    }

    func testShownForEachLanePill() {
        let lanes = mixedLanes()
        func shown(_ lane: AgentStatusGroup?, _ query: String = "") -> [(lane: AgentStatusGroup, cards: [OverviewCard])] {
            OverviewModel.shown(lanes, lane: lane, machine: nil, query: query)
        }
        XCTAssertEqual(shown(nil).map(\.lane), threeLanes, "All: the three lanes")
        XCTAssertEqual(panes(shown(nil)), [[2, 1], [3], [4]])
        XCTAssertEqual(shown(.needsYou).map(\.lane), [.needsYou])
        XCTAssertEqual(panes(shown(.needsYou)), [[2, 1]])
        XCTAssertEqual(shown(.working).map(\.lane), [.working])
        XCTAssertEqual(panes(shown(.working)), [[3]])
        XCTAssertEqual(shown(.done).map(\.lane), [.done])
        XCTAssertEqual(panes(shown(.done)), [[4]])

        // A pill on a lane with no card: that lane alone, empty. Also from lanes that leave it out.
        for lane in threeLanes {
            let alone = OverviewModel.shown([], lane: lane)
            XCTAssertEqual(alone.map(\.lane), [lane])
            XCTAssertEqual(panes(alone), [[]])
        }
        let noDone = OverviewModel.shown(Array(lanes.prefix(2)), lane: .done)
        XCTAssertEqual(noDone.map(\.lane), [.done])
        XCTAssertEqual(panes(noDone), [[]])

        // With words: the pill's lane stays, with the cards the words leave it.
        XCTAssertEqual(panes(shown(.needsYou, "deploy")), [[2]])
        XCTAssertEqual(shown(.working, "platform").map(\.lane), [.working])
        XCTAssertEqual(panes(shown(.working, "platform")), [[]])
        // The pill picks the lane, whatever state word the query has.
        XCTAssertEqual(shown(.done, "needs").map(\.lane), [.done])
        XCTAssertEqual(panes(shown(.done, "needs")), [[]])
        XCTAssertEqual(panes(shown(.done, "done")), [[4]])
    }

    func testShownForAStateWordAloneAndWithAName() {
        let lanes = mixedLanes()
        func shown(_ query: String) -> [(lane: AgentStatusGroup, cards: [OverviewCard])] { OverviewModel.shown(lanes, query: query) }
        // A state word alone: only the lanes it names, as a pill would.
        XCTAssertEqual(shown("needs").map(\.lane), [.needsYou])
        XCTAssertEqual(panes(shown("needs")), [[2, 1]], "the failed one too")
        XCTAssertEqual(shown("Needs You").map(\.lane), [.needsYou])
        XCTAssertEqual(panes(shown("Needs You")), [[2, 1]])
        XCTAssertEqual(shown("working").map(\.lane), [.working])
        XCTAssertEqual(panes(shown("working")), [[3]])
        XCTAssertEqual(shown("done").map(\.lane), [.done])
        XCTAssertEqual(panes(shown("done")), [[4]])
        XCTAssertEqual(shown("done working").map(\.lane), [.working, .done], "two words, in the screen's order")
        XCTAssertEqual(panes(shown("done working")), [[3], [4]])
        XCTAssertEqual(OverviewModel.stateLanes("done working needs"), threeLanes)
        XCTAssertEqual(OverviewModel.stateLanes("devbox"), [])
        XCTAssertEqual(OverviewModel.stateLanes(""), [])

        // With a name: the named lane, with the cards the name leaves it, also when that is none.
        XCTAssertEqual(shown("needs deploy").map(\.lane), [.needsYou])
        XCTAssertEqual(panes(shown("needs deploy")), [[2]])
        XCTAssertEqual(shown("done devbox").map(\.lane), [.done])
        XCTAssertEqual(panes(shown("done devbox")), [[]])

        // No state word: the three lanes, each with what the words leave it.
        XCTAssertEqual(shown("").map(\.lane), threeLanes)
        XCTAssertEqual(panes(shown("")), [[2, 1], [3], [4]])
        XCTAssertEqual(panes(shown("   ")), [[2, 1], [3], [4]])
        XCTAssertEqual(shown("platform").map(\.lane), threeLanes)
        XCTAssertEqual(panes(shown("platform")), [[2, 1], [], []])
        assertThreeLanesAndNoCards(shown("zzz"))
        assertThreeLanesAndNoCards(shown("you"), "\"you\" alone is a word like any other")
    }

    func testShownForTheMachineFilter() {
        let lanes = mixedLanes()
        func shown(_ machine: MachineKey?, lane: AgentStatusGroup? = nil, _ query: String = "") -> [(lane: AgentStatusGroup, cards: [OverviewCard])] {
            OverviewModel.shown(lanes, lane: lane, machine: machine, query: query)
        }
        XCTAssertEqual(shown("m2").map(\.lane), threeLanes, "a machine pill keeps the three lanes")
        XCTAssertEqual(panes(shown("m2")), [[], [], [4]])
        XCTAssertEqual(panes(shown("local")), [[2, 1], [3], []])
        XCTAssertEqual(panes(shown(nil)), [[2, 1], [3], [4]])
        assertThreeLanesAndNoCards(shown("elsewhere"))
        // With the query's words, a state word and a lane pill.
        XCTAssertEqual(panes(shown("local", "codex")), [[], [3], []])
        XCTAssertEqual(shown("m2", "working").map(\.lane), [.working])
        XCTAssertEqual(panes(shown("m2", "working")), [[]])
        XCTAssertEqual(shown("local", lane: .done).map(\.lane), [.done])
        XCTAssertEqual(panes(shown("local", lane: .done)), [[]])
        XCTAssertEqual(panes(shown("m2", lane: .done)), [[4]])
    }

    func testEmptyTextSaysWhyALaneShowsNoCard() {
        // No card before the filters: the lane's own words.
        XCTAssertEqual(OverviewModel.emptyText(lane: .needsYou, total: 0), "Nothing needs you")
        XCTAssertEqual(OverviewModel.emptyText(lane: .working, total: 0), "No agents working")
        XCTAssertEqual(OverviewModel.emptyText(lane: .done, total: 0), "Nothing finished")
        // Cards the filters hide.
        for lane in threeLanes {
            for total in [1, 7] {
                XCTAssertEqual(OverviewModel.emptyText(lane: lane, total: total), "None match the filter", "\(lane.title), \(total)")
            }
        }
        XCTAssertEqual(OverviewModel.noneMatch, "None match the filter")
    }

    // MARK: Layout

    func testColumnsForAWidth() {
        let layout = OverviewLayout()
        XCTAssertEqual(layout.columns(width: 1140), 4)
        XCTAssertEqual(layout.columns(width: 760), 2)
        XCTAssertEqual(layout.columns(width: 300), 1)
        XCTAssertEqual(layout.columns(width: 100), 1)
        XCTAssertEqual(layout.columns(width: 0), 1)
        XCTAssertEqual(layout.columns(width: -50), 1)
        XCTAssertEqual(layout.columns(width: .nan), 1)
        XCTAssertEqual(layout.columns(width: 36 + 250 * 2 + 10), 2, "exactly two cards and a gap")
        XCTAssertEqual(layout.columns(width: 36 + 250 * 2 + 9), 1)
    }

    func testFramesForLanes() {
        let layout = OverviewLayout()
        let frames = layout.frames(lanes: [5, 2], width: 1140)
        XCTAssertEqual(layout.cardWidth(width: 1140), 268)
        XCTAssertEqual(frames.headers, [CGRect(x: 18, y: 0, width: 1104, height: 28), CGRect(x: 18, y: 316, width: 1104, height: 28)])
        XCTAssertEqual(frames.cards.map(\.count), [5, 2])
        XCTAssertEqual(frames.cards[0][0], CGRect(x: 18, y: 28, width: 268, height: 132))
        XCTAssertEqual(frames.cards[0][3], CGRect(x: 18 + 3 * 278, y: 28, width: 268, height: 132))
        XCTAssertEqual(frames.cards[0][4], CGRect(x: 18, y: 170, width: 268, height: 132), "the second row")
        XCTAssertEqual(frames.cards[1][1], CGRect(x: 296, y: 344, width: 268, height: 132))
        XCTAssertEqual(frames.height, 476)
        XCTAssertLessThanOrEqual(frames.cards[0][3].maxX, 1140 - 18)

        let narrow = layout.frames(lanes: [2], width: 300)
        XCTAssertEqual(narrow.cards[0].map(\.minY), [28, 170], "one column")
        XCTAssertEqual(narrow.cards[0][0].width, 264)
        XCTAssertEqual(layout.frames(lanes: [], width: 1140), OverviewLayout.Frames(headers: [], cards: [], height: 0))
    }

    func testArrowMoves() {
        // Four columns; rows: [0 1 2 3] [4] | [5 6] | [7 8 9].
        let lanes = [5, 2, 3]
        func move(_ index: Int, _ direction: OverviewLayout.Direction) -> Int {
            OverviewLayout.move(from: index, direction: direction, in: lanes, columns: 4)
        }
        XCTAssertEqual(OverviewLayout.rows(lanes: lanes, columns: 4), [0..<4, 4..<5, 5..<7, 7..<10])
        XCTAssertEqual(move(1, .right), 2)
        XCTAssertEqual(move(3, .right), 4, "on to the next row")
        XCTAssertEqual(move(4, .right), 5, "on to the next lane")
        XCTAssertEqual(move(5, .left), 4)
        XCTAssertEqual(move(0, .left), 0)
        XCTAssertEqual(move(9, .right), 9)
        XCTAssertEqual(move(0, .down), 4)
        XCTAssertEqual(move(2, .down), 4, "a short row: its last card")
        XCTAssertEqual(move(4, .down), 5, "into the next lane")
        XCTAssertEqual(move(6, .down), 8, "the same column across lanes")
        XCTAssertEqual(move(8, .down), 8, "the last row")
        XCTAssertEqual(move(9, .up), 6, "clamped to the row above")
        XCTAssertEqual(move(6, .up), 4)
        XCTAssertEqual(move(4, .up), 0)
        XCTAssertEqual(move(3, .up), 3, "the first row")
        XCTAssertEqual(move(42, .left), 8, "an index past the end counts as the last")
        XCTAssertEqual(OverviewLayout.move(from: 0, direction: .down, in: [], columns: 4), 0)
        XCTAssertEqual(OverviewLayout.move(from: 0, direction: .down, in: [0, 2], columns: 0), 1, "never fewer than one column")
        XCTAssertEqual(OverviewLayout.move(from: 1, direction: .up, in: [3], columns: 1), 0)
    }

    /// A lane on screen with no card has no row: the arrows go over it.
    func testArrowMovesSkipAnEmptyLane() {
        // Four columns; rows: [0 1] | (Working: none) | [2 3 4].
        let lanes = [2, 0, 3]
        func move(_ index: Int, _ direction: OverviewLayout.Direction, columns: Int = 4) -> Int {
            OverviewLayout.move(from: index, direction: direction, in: lanes, columns: columns)
        }
        XCTAssertEqual(OverviewLayout.rows(lanes: lanes, columns: 4), [0..<2, 2..<5])
        XCTAssertEqual(move(0, .down), 2, "from Needs you into Done")
        XCTAssertEqual(move(1, .down), 3, "the same column")
        XCTAssertEqual(move(2, .up), 0)
        XCTAssertEqual(move(3, .up), 1)
        XCTAssertEqual(move(4, .up), 1, "clamped to the shorter row above")
        XCTAssertEqual(move(1, .right), 2)
        XCTAssertEqual(move(2, .left), 1)
        XCTAssertEqual(move(4, .down), 4, "the last row")
        XCTAssertEqual(move(0, .up), 0)
        // One column: [0] [1] | | [2] [3] [4].
        XCTAssertEqual(OverviewLayout.rows(lanes: lanes, columns: 1), [0..<1, 1..<2, 2..<3, 3..<4, 4..<5])
        XCTAssertEqual(move(1, .down, columns: 1), 2)
        XCTAssertEqual(move(2, .up, columns: 1), 1)
        // The first and the last lane empty, and all of them.
        XCTAssertEqual(OverviewLayout.rows(lanes: [0, 3, 0], columns: 4), [0..<3])
        XCTAssertEqual(OverviewLayout.move(from: 1, direction: .down, in: [0, 3, 0], columns: 4), 1)
        XCTAssertEqual(OverviewLayout.rows(lanes: [0, 0, 0], columns: 4), [])
        for direction in [OverviewLayout.Direction.left, .right, .up, .down] {
            XCTAssertEqual(OverviewLayout.move(from: 0, direction: direction, in: [0, 0, 0], columns: 4), 0)
        }
        XCTAssertNil(OverviewLayout.selectionAfter(change: [PaneKey](), selected: nil, at: nil))
        // The layout gives an empty lane its header and no card.
        let frames = OverviewLayout().frames(lanes: lanes, width: 1140)
        XCTAssertEqual(frames.headers.count, 3)
        XCTAssertEqual(frames.cards.map(\.count), [2, 0, 3])
    }

    func testSelectionStaysOnItsPaneAcrossAReSort() {
        func key(_ pane: PaneID, _ machine: MachineKey = "local") -> PaneKey { PaneKey(machine: machine, pane: pane) }
        let before = cards([entry(1, .waiting, ago: 300), entry(2, .waiting, ago: 200), entry(3, .running, attention: nil)]).map(\.key)
        XCTAssertEqual(before, [key(1), key(2), key(3)])
        // Pane 1 goes back to work: it moves from the head of Needs you into Working.
        let after = cards([entry(1, .running, attention: nil, ago: 1), entry(2, .waiting, ago: 200), entry(3, .running, attention: nil)]).map(\.key)
        XCTAssertEqual(after, [key(2), key(1), key(3)])
        XCTAssertEqual(OverviewLayout.selectionAfter(change: after, selected: key(1), at: 0), 1, "the same pane")
        XCTAssertEqual(OverviewLayout.selectionAfter(change: after, selected: key(1, "m2"), at: 0), 0, "the same id on another machine is another pane")
        // The selected card left: the one now nearest its place.
        XCTAssertEqual(OverviewLayout.selectionAfter(change: [key(2), key(3)], selected: key(1), at: 0), 0)
        XCTAssertEqual(OverviewLayout.selectionAfter(change: [key(1), key(2)], selected: key(3), at: 2), 1)
        XCTAssertEqual(OverviewLayout.selectionAfter(change: [key(1), key(2)], selected: nil, at: nil), 0, "nothing selected yet: the first")
        XCTAssertNil(OverviewLayout.selectionAfter(change: [], selected: key(1), at: 0))
    }

    // MARK: Peek

    func testPeekWantedSkipsMachinesWithoutPeek() {
        var source = OverviewSource()
        source.features = ["local": [.peek, .git], "old": [.git], "m2": [.peek]]
        let all = cards([
            entry(9, .waiting), entry(3, .running, attention: nil), entry(5, .done, needsUser: false),
            entry(4, .waiting, machine: "old", machineName: "old box"),
            entry(2, .waiting, machine: "m2", machineName: "macbook"),
            entry(7, .waiting, attention: false, machine: "m2", machineName: "macbook"),
        ], source)
        XCTAssertEqual(OverviewModel.peekWanted(cards: all), ["local": [3, 5, 9], "m2": [2]])
        XCTAssertEqual(OverviewModel.peekWanted(cards: []), [:])
    }
}
