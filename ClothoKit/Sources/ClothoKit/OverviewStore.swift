import CoreGraphics
import Foundation

// Shared Overview model & grid layout, extracted from macOS `OverviewModel` so both Mac Overview 2.0
// and iOS / iPadOS fleet boards share identical lane ordering, filtering, peek subscriptions, and
// grid navigation math.

/// Additional per-machine and per-pane metadata supplied alongside `AgentDirectory` entries.
public struct OverviewSourceData: Equatable, Sendable {
    public var features: [String: Set<Hello.Feature>]
    public var git: [AlertPaneKey: PaneGit]

    public init(features: [String: Set<Hello.Feature>] = [:], git: [AlertPaneKey: PaneGit] = [:]) {
        self.features = features
        self.git = git
    }
}

/// Platform-neutral card model for one active agent in Overview.
public struct OverviewCardData: Equatable, Sendable, Identifiable {
    public var id: AlertPaneKey { key }
    public let key: AlertPaneKey
    public let lane: AgentStatusGroup
    public let tier: AlertTier
    public let isError: Bool
    public let isStalled: Bool
    public let place: String
    public let age: String
    public let message: String?
    public let sub: String
    public let hasPeek: Bool
    public let branch: String?
    public let changes: PaneGit.Changes?
    public let canMute: Bool
    public let canResolve: Bool
    public let canDecide: Bool
    public let canReply: Bool
    public let isMuted: Bool
    public let pendingRequest: PermissionRequest?
    public let choices: [String]
    public let tab: TabID?
    public let machineName: String
    public let workspace: String?
    public let tabTitle: String?
    public let agent: String
    public let agentFullName: String
    public let agentSymbol: String
    public let took: String?

    public static let noRepo = "no repo"
    public var branchText: String { branch ?? Self.noRepo }

    public init?(_ entry: AgentDirectory.Entry, source: OverviewSourceData = OverviewSourceData(), now: Date = Date()) {
        let info = entry.info
        guard let lane = info.activeStatusGroup else { return nil }
        let key = entry.key
        let features = source.features[entry.machineID] ?? []
        let git = features.contains(.git) ? source.git[key] : nil

        self.key = key
        self.lane = lane
        self.tier = info.effectiveTier
        self.isError = info.state == .error
        self.isStalled = info.isStalled
        let placeText = "\(entry.workspace.name) › \(entry.tabTitle)"
        self.place = placeText.isEmpty ? (entry.pane.title ?? info.kindName) : placeText

        let elapsed = Self.elapsed(since: info.since, now: now)
        self.age = lane == .done ? elapsed.map { "\($0) ago" } ?? "" : elapsed ?? ""

        let text: String?
        if let req = info.pendingRequests.first {
            text = req.question
        } else if let headline = info.headline, !headline.isEmpty {
            text = headline
        } else {
            text = nil
        }
        self.message = text
        self.agent = info.shortKindName
        self.agentFullName = info.kindName
        self.agentSymbol = info.kindSymbolName
        self.took = lane == .done ? info.turnDuration.flatMap { Self.time(seconds: Int($0.rounded())) } : nil
        self.isMuted = info.isMuted
        self.sub = [entry.machineName, agent, took.map { "took \($0)" }, isStalled ? "stalled" : nil, isMuted ? "muted" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        self.hasPeek = features.contains(.peek)
        self.branch = git?.place
        self.changes = features.contains(.gitChanges) ? git?.changes?.counts : nil
        self.canMute = features.contains(.agentMute)
        self.canResolve = info.needsAttention
        self.canDecide = features.contains(.agentDecide)
        self.canReply = entry.canReply
        self.pendingRequest = info.pendingRequests.first
        self.choices = info.pendingChoices
        self.tab = entry.tab.id
        self.machineName = entry.machineName
        self.workspace = entry.workspace.name
        self.tabTitle = entry.tabTitle
    }

    public static func time(seconds: Int) -> String {
        switch max(0, seconds) {
        case ..<60: return "<1 min"
        case ..<3600: return "\(seconds / 60) min"
        case ..<86400: return "\(seconds / 3600) h"
        default: return "\(seconds / 86400) d"
        }
    }

    public static func elapsed(since: Double?, now: Date) -> String? {
        since.map { time(seconds: Int(max(0, now.timeIntervalSince1970 - $0))) }
    }

    /// Accessibility summary matching macOS VoiceOver wording.
    public var spoken: String {
        let stateLabel: String
        if isError { stateLabel = "Error" } else if isStalled { stateLabel = "Stalled" } else {
            switch lane {
            case .needsYou: stateLabel = "Needs you"
            case .working: stateLabel = "Working"
            case .done: stateLabel = "Done"
            }
        }
        var parts = ["\(stateLabel): \(place)"]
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

    private static func sentence(_ text: String) -> String {
        guard let last = text.last else { return text }
        return ".!?".contains(last) ? text : text + "."
    }
}

public enum OverviewStore {
    public static let laneOrder: [AgentStatusGroup] = [.needsYou, .working, .done]

    public struct Lane: Equatable, Sendable {
        public var lane: AgentStatusGroup
        public var cards: [OverviewCardData]

        public init(lane: AgentStatusGroup, cards: [OverviewCardData]) {
            self.lane = lane
            self.cards = cards
        }
    }

    public static func lanes(from directory: AgentDirectory, source: OverviewSourceData = OverviewSourceData(),
                             now: Date = Date()) -> [Lane] {
        laneOrder.compactMap { lane in
            let members: [AgentDirectory.Entry]
            switch lane {
            case .needsYou: members = directory.needsYou
            case .working: members = directory.working
            case .done: members = directory.done
            }
            let cards = members.compactMap { OverviewCardData($0, source: source, now: now) }
            return cards.isEmpty ? nil : Lane(lane: lane, cards: cards)
        }
    }

    public static func cards(_ lanes: [Lane]) -> [OverviewCardData] {
        lanes.flatMap(\.cards)
    }

    public static func title(cards: [OverviewCardData]) -> String {
        guard !cards.isEmpty else { return "Overview · no agents" }
        let machines = Set(cards.map(\.key.machine)).count
        return "Overview · \(cards.count) \(cards.count == 1 ? "agent" : "agents") on \(machines) \(machines == 1 ? "machine" : "machines")"
    }

    /// Distinct machines present across `cards`, ordered by display name.
    public static func machines(in cards: [OverviewCardData]) -> [(id: String, name: String)] {
        var seen: [String: String] = [:]
        for card in cards where seen[card.key.machine] == nil {
            seen[card.key.machine] = card.machineName
        }
        return seen.map { ($0.key, $0.value) }.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    /// Resolvable Done pane keys for bulk "Resolve all Done".
    public static func resolvableDoneKeys(in cards: [OverviewCardData]) -> [AlertPaneKey] {
        cards.filter { $0.lane == .done && $0.canResolve }.map(\.key)
    }

    /// Filters cards by optional lane pill, optional machine pill, and text query.
    public static func filter(_ cards: [OverviewCardData], query: String = "",
                              lane: AgentStatusGroup? = nil, machine: String? = nil) -> [OverviewCardData] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return cards.filter { card in
            if let lane, card.lane != lane { return false }
            if let machine, card.key.machine != machine { return false }
            guard !words.isEmpty else { return true }
            let fields = [card.machineName, card.workspace, card.tabTitle, card.branch, card.agent,
                          card.agentFullName, card.message].compactMap { $0 }
            return words.allSatisfy { word in fields.contains { $0.range(of: word, options: .caseInsensitive) != nil } }
        }
    }

    public static func filter(_ lanes: [Lane], query: String = "",
                              lane: AgentStatusGroup? = nil, machine: String? = nil) -> [Lane] {
        lanes.compactMap { group in
            if let lane, group.lane != lane { return nil }
            let filtered = filter(group.cards, query: query, lane: lane, machine: machine)
            return filtered.isEmpty ? nil : Lane(lane: group.lane, cards: filtered)
        }
    }

    /// Panes to subscribe to `peek.subscribe` per machine.
    public static func peekWanted(cards: [OverviewCardData]) -> [String: [PaneID]] {
        Dictionary(grouping: cards.filter(\.hasPeek), by: \.key.machine)
            .mapValues { Array(Set($0.map(\.key.pane))).sorted() }
    }
}

/// Platform-neutral card grid geometry and arrow-key navigation math.
public struct OverviewGridLayout: Equatable, Sendable {
    public var sideInset: CGFloat = 18
    public var gap: CGFloat = 10
    public var minCardWidth: CGFloat = 250
    public var cardHeight: CGFloat = 132
    public var headerHeight: CGFloat = 28
    public var laneGap: CGFloat = 14

    public enum Direction: Sendable { case left, right, up, down }

    public struct Frames: Equatable, Sendable {
        public var headers: [CGRect]
        public var cards: [[CGRect]]
        public var height: CGFloat

        public init(headers: [CGRect] = [], cards: [[CGRect]] = [], height: CGFloat = 0) {
            self.headers = headers
            self.cards = cards
            self.height = height
        }
    }

    public init(sideInset: CGFloat = 18, gap: CGFloat = 10, minCardWidth: CGFloat = 250,
                cardHeight: CGFloat = 132, headerHeight: CGFloat = 28, laneGap: CGFloat = 14) {
        self.sideInset = sideInset
        self.gap = gap
        self.minCardWidth = minCardWidth
        self.cardHeight = cardHeight
        self.headerHeight = headerHeight
        self.laneGap = laneGap
    }

    public func columns(width: CGFloat) -> Int {
        guard width.isFinite, minCardWidth + gap > 0 else { return 1 }
        return max(1, Int(((width - 2 * sideInset + gap) / (minCardWidth + gap)).rounded(.down)))
    }

    public func cardWidth(width: CGFloat) -> CGFloat {
        guard width.isFinite else { return minCardWidth }
        let cols = CGFloat(columns(width: width))
        return max(0, ((width - 2 * sideInset - gap * (cols - 1)) / cols).rounded(.down))
    }

    public func frames(lanes counts: [Int], width: CGFloat) -> Frames {
        let cols = columns(width: width)
        let cardW = cardWidth(width: width)
        var result = Frames()
        var y: CGFloat = 0
        for (lane, count) in counts.enumerated() {
            if lane > 0 { y += laneGap }
            result.headers.append(CGRect(x: sideInset, y: y, width: max(0, width - 2 * sideInset), height: headerHeight))
            y += headerHeight
            let rows = (max(0, count) + cols - 1) / cols
            result.cards.append((0..<max(0, count)).map { index in
                CGRect(x: sideInset + CGFloat(index % cols) * (cardW + gap),
                       y: y + CGFloat(index / cols) * (cardHeight + gap), width: cardW, height: cardHeight)
            })
            y += CGFloat(rows) * cardHeight + CGFloat(max(0, rows - 1)) * gap
        }
        result.height = y
        return result
    }

    public static func move(from index: Int, direction: Direction, in lanes: [Int], columns: Int) -> Int {
        let total = lanes.reduce(0) { $0 + max(0, $1) }
        guard total > 0 else { return 0 }
        let idx = min(max(0, index), total - 1)
        switch direction {
        case .left: return max(0, idx - 1)
        case .right: return min(total - 1, idx + 1)
        case .up, .down:
            let rows = self.rows(lanes: lanes, columns: columns)
            guard let row = rows.firstIndex(where: { $0.contains(idx) }) else { return idx }
            let target = direction == .up ? row - 1 : row + 1
            guard rows.indices.contains(target) else { return idx }
            return rows[target].lowerBound + min(idx - rows[row].lowerBound, rows[target].count - 1)
        }
    }

    public static func rows(lanes: [Int], columns: Int) -> [Range<Int>] {
        let cols = max(1, columns)
        var result: [Range<Int>] = []
        var start = 0
        for count in lanes where count > 0 {
            let end = start + count
            while start < end {
                result.append(start..<min(end, start + cols))
                start += cols
            }
            start = end
        }
        return result
    }

    public static func selectionAfter<Key: Equatable>(change keys: [Key], selected: Key?, at index: Int?) -> Int? {
        guard !keys.isEmpty else { return nil }
        if let selected, let kept = keys.firstIndex(of: selected) { return kept }
        return min(max(0, index ?? 0), keys.count - 1)
    }
}
