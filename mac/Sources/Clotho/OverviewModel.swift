import ClothoKit
import Foundation

// The Overview's model: one card per agent with a mark, on every machine, in three lanes (Needs you,
// Working, Done) that are always there, with the filter and the grid's arrow-key moves. Nothing here
// draws: the view lays the cards out with `OverviewLayout` and fills them from `OverviewCard`.

/// What the Overview knows beyond the agents themselves: each machine's features, and each pane's git.
struct OverviewSource {
    var features: [MachineKey: Set<Hello.Feature>] = [:]
    /// The panes' git as their daemons report it. A card only shows what its machine's features allow.
    var git: [PaneKey: PaneGit] = [:]
}

/// One agent's card.
struct OverviewCard: Equatable {
    let key: PaneKey
    let lane: AgentStatusGroup
    /// Needs you holds `.needsYou` and `.error`.
    let mark: AgentMark
    /// "workspace › tab"; the pane's title, or the agent's name, for an agent outside any tab.
    let place: String
    /// "2 min" in Needs you and Working, "23 min ago" in Done; empty when the daemon gave no time.
    let age: String
    /// What the agent asks or last said. A permission ask names the tool and its input ("Allow Bash: npm test").
    let message: String?
    /// "devbox · Claude", then " · took 8 min" on a finished turn and " · muted".
    let sub: String
    /// The machine sends the last lines of the pane's screen (feature `peek`).
    let hasPeek: Bool
    /// The branch (or "@commit" when detached); nil outside a repo, or when the machine has no `git`.
    let branch: String?
    /// How much changed in the work tree, only from a machine with `git.changes`. The counts alone
    /// (`PaneGit.Changes.counts`): an edit that only moves the change token redraws nothing.
    let changes: PaneGit.Changes?
    let canMute: Bool
    /// The agent's attention is raised, so Resolve has something to clear.
    let canResolve: Bool
    let isMuted: Bool
    let tab: TabID?

    let machineName: String
    let workspace: String?
    let tabTitle: String?
    /// "Claude", "Codex".
    let agent: String
    /// "Claude Code": the filter matches it too.
    let agentFullName: String
    /// The kind's SF Symbol, one of ClothoKit's `AgentKind` literals: drawn before the sub line.
    let agentSymbol: String
    /// How long the finished turn took, as the sub line says it ("8 min"); nil when not known.
    let took: String?

    static let noRepo = "no repo"

    /// The branch as the card shows it.
    var branchText: String { branch ?? Self.noRepo }

    /// Nil for an agent with no mark (idle, resolved, settling, or muted and not running): it has no card.
    init?(_ entry: AgentEntry, source: OverviewSource = OverviewSource(), now: Date = Date()) {
        let info = entry.info
        guard let mark = info.mark, let lane = info.activeStatusGroup else { return nil }
        let key = PaneKey(machine: entry.machine, pane: entry.pane)
        let features = source.features[entry.machine] ?? []
        // The rule of `AppDelegate.git(_:in:)`: nothing of git shows against a daemon without the feature.
        let git = features.contains(.git) ? source.git[key] : nil
        self.key = key
        self.lane = lane
        self.mark = mark
        place = entry.place.isEmpty ? (entry.paneTitle ?? info.kindName) : entry.place
        let elapsed = Self.elapsed(since: info.since, now: now)
        age = lane == .done ? elapsed.map { "\($0) ago" } ?? "" : elapsed ?? ""
        let said = info.inboxText
        message = said?.isEmpty == false ? said : nil
        agent = info.shortKindName
        agentFullName = info.kindName
        agentSymbol = info.kindSymbolName
        took = lane == .done ? info.turnDuration.flatMap { Self.time(seconds: Int($0.rounded())) } : nil
        isMuted = info.isMuted
        sub = [entry.machineName, agent, took.map { "took \($0)" }, isMuted ? "muted" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        hasPeek = features.contains(.peek)
        branch = git?.place
        changes = features.contains(.gitChanges) ? git?.changes?.counts : nil
        canMute = entry.canMute
        canResolve = info.needsAttention
        tab = entry.tab?.id
        machineName = entry.machineName
        workspace = entry.workspace?.name
        tabTitle = entry.tabTitle
    }

    /// The buckets of `AgentMark.elapsedText`: "<1 min", "2 min", "3 h", "2 d".
    static func time(seconds: Int) -> String {
        switch max(0, seconds) {
        case ..<60: return "<1 min"
        case ..<3600: return "\(seconds / 60) min"
        case ..<86400: return "\(seconds / 3600) h"
        default: return "\(seconds / 86400) d"
        }
    }

    /// How long ago `since` was; nil when the daemon gave no time.
    static func elapsed(since: Double?, now: Date) -> String? {
        since.map { time(seconds: Int(max(0, now.timeIntervalSince1970 - $0))) }
    }

    /// The whole card for VoiceOver, without the peek: "Needs you: clotho › alerts. Allow Bash: cargo test.
    /// devbox, Claude. Waiting 2 min. Branch main. 128 lines added, 32 removed, in 6 files."
    var spoken: String {
        var parts = ["\(mark.label): \(place)"]
        if let message { parts.append(message) }
        parts.append([machineName, agent].joined(separator: ", ") + (isMuted ? ", muted" : ""))
        if !age.isEmpty {
            switch lane {
            case .needsYou: parts.append("Waiting \(age)")
            case .working: parts.append("Working \(age)")
            case .done: parts.append(["Finished \(age)", took.map { "took \($0)" }].compactMap { $0 }.joined(separator: ", "))
            }
        }
        parts.append(branch.map { "Branch \($0)" } ?? "No repo")
        if let counts = ChangeCountText.spoken(changes) { parts.append(counts) }
        return parts.map(Self.sentence).joined(separator: " ")
    }

    /// Ends with one full stop, unless the text already ends a sentence.
    private static func sentence(_ text: String) -> String {
        guard let last = text.last else { return text }
        return ".!?".contains(last) ? text : text + "."
    }
}

enum OverviewModel {
    /// The lanes in the order they are on screen.
    static let laneOrder: [AgentStatusGroup] = [.needsYou, .working, .done]

    /// The lanes with their cards, by `AgentInbox.sections`: Needs you (failed agents with it, the longest
    /// wait first), then Working and Done (the most recent first). Always all three, in `laneOrder`: a lane
    /// with no card has an empty list. An agent with no mark has no card.
    static func lanes(_ entries: [AgentEntry], source: OverviewSource = OverviewSource(),
                      now: Date = Date()) -> [(lane: AgentStatusGroup, cards: [OverviewCard])] {
        let sections = AgentInbox.sections(entries)
        return laneOrder.map { lane -> (lane: AgentStatusGroup, cards: [OverviewCard]) in
            let members: [AgentEntry]
            switch lane {
            case .needsYou: members = sections.needsYou
            case .working: members = sections.working
            case .done: members = sections.done
            }
            return (lane, members.compactMap { OverviewCard($0, source: source, now: now) })
        }
    }

    /// Any lanes as the three in `laneOrder`: one that is missing comes back with no card.
    static func allLanes(_ lanes: [(lane: AgentStatusGroup, cards: [OverviewCard])]) -> [(lane: AgentStatusGroup, cards: [OverviewCard])] {
        laneOrder.map { lane -> (lane: AgentStatusGroup, cards: [OverviewCard]) in
            (lane, lanes.filter { $0.lane == lane }.flatMap(\.cards))
        }
    }

    /// Every lane's cards in reading order.
    static func cards(_ lanes: [(lane: AgentStatusGroup, cards: [OverviewCard])]) -> [OverviewCard] {
        lanes.flatMap(\.cards)
    }

    /// "Overview · 6 agents on 2 machines": every card (before the filter) and the machines they are on.
    static func title(cards: [OverviewCard]) -> String {
        guard !cards.isEmpty else { return "Overview · no agents" }
        let machines = Set(cards.map(\.key.machine)).count
        return "Overview · \(cards.count) \(cards.count == 1 ? "agent" : "agents") on \(machines) \(machines == 1 ? "machine" : "machines")"
    }

    /// The cards a query leaves. Its state words (`CommandBar.stateFilter`: "needs", "needs you", "working",
    /// "done") pick marks; every other word must be in the machine's, workspace's or tab's name, the branch
    /// or the agent's name, in any case. An empty query leaves every card.
    static func filter(_ cards: [OverviewCard], query: String) -> [OverviewCard] {
        let state = CommandBar.stateFilter(query)
        let words = state.rest.split(whereSeparator: \.isWhitespace)
        guard !state.marks.isEmpty || !words.isEmpty else { return cards }
        return cards.filter { card in
            guard state.marks.isEmpty || state.marks.contains(card.mark) else { return false }
            let fields = [card.machineName, card.workspace, card.tabTitle, card.branch, card.agent, card.agentFullName].compactMap { $0 }
            return words.allSatisfy { word in fields.contains { $0.range(of: word, options: .caseInsensitive) != nil } }
        }
    }

    /// The filter over lanes. Every lane stays, the ones it empties too.
    static func filter(_ lanes: [(lane: AgentStatusGroup, cards: [OverviewCard])],
                       query: String) -> [(lane: AgentStatusGroup, cards: [OverviewCard])] {
        lanes.map { lane -> (lane: AgentStatusGroup, cards: [OverviewCard]) in
            (lane.lane, filter(lane.cards, query: query))
        }
    }

    /// The lanes a query's state words name, in `laneOrder`: "needs" is Needs you (its failed agents are in
    /// it). Empty for a query with no state word.
    static func stateLanes(_ query: String) -> [AgentStatusGroup] {
        let marks = CommandBar.stateFilter(query).marks
        return laneOrder.filter { lane in
            switch lane {
            case .needsYou: return marks.contains(.needsYou) || marks.contains(.error)
            case .working: return marks.contains(.working)
            case .done: return marks.contains(.done)
            }
        }
    }

    /// The lanes on screen. A lane pill (`lane`) leaves only that lane, also when it has no card. Without
    /// one, a state word in the query ("needs", "working", "done") leaves only the lanes it names, and
    /// any other query leaves all three. The cards are the ones on `machine` (nil: every machine) that the
    /// query's words leave. `lanes` may be any lanes: missing ones count as empty (`allLanes`).
    static func shown(_ lanes: [(lane: AgentStatusGroup, cards: [OverviewCard])], lane: AgentStatusGroup? = nil,
                      machine: MachineKey? = nil, query: String = "") -> [(lane: AgentStatusGroup, cards: [OverviewCard])] {
        let named: [AgentStatusGroup]
        if let lane { named = [lane] } else { named = stateLanes(query) }
        return allLanes(lanes).compactMap { group -> (lane: AgentStatusGroup, cards: [OverviewCard])? in
            guard named.isEmpty || named.contains(group.lane) else { return nil }
            let onMachine = group.cards.filter { card in machine == nil || card.key.machine == machine }
            return (group.lane, filter(onMachine, query: query))
        }
    }

    static let noneMatch = "None match the filter"

    /// The line under the header of a lane that shows no card. `total` is how many cards the lane has
    /// before the filters: with none the lane says so in its own words, otherwise the filters hide them.
    static func emptyText(lane: AgentStatusGroup, total: Int) -> String {
        guard total <= 0 else { return noneMatch }
        switch lane {
        case .needsYou: return "Nothing needs you"
        case .working: return "No agents working"
        case .done: return "Nothing finished"
        }
    }

    /// The panes to peek at on each machine that can (`peek`), in id order. A machine without the feature,
    /// or with no card, isn't in the result.
    static func peekWanted(cards: [OverviewCard]) -> [MachineKey: [PaneID]] {
        Dictionary(grouping: cards.filter(\.hasPeek), by: \.key.machine)
            .mapValues { Array(Set($0.map(\.key.pane))).sorted() }
    }
}

/// Shared grid layout from `ClothoKit.OverviewGridLayout`.
typealias OverviewLayout = OverviewGridLayout
