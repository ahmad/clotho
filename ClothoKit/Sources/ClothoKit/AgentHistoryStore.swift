import Foundation

/// Deduplicating store and human-readable formatter for `agent.history` entries, shared by macOS and iOS.
///
/// `clothod`'s `agent.history` `since` filter is inclusive (`at >= since`) so entries with identical
/// timestamps aren't missed across polls; naively appending poll results duplicates the boundary entry.
/// `AgentHistoryStore` deduplicates overlapping entries deterministically while preserving order and
/// capping to the daemon's retained maximum.
public struct AgentHistoryStore: Equatable, Sendable {
    /// Human-readable presentation of a single `AgentHistoryEntry`, UI-framework-independent.
    public struct Presentation: Equatable, Sendable {
        public enum Tone: Equatable, Sendable {
            case accent
            case attention
            case success
            case error
            case muted
            case secondary
        }

        public var symbol: String
        public var tone: Tone
        public var what: String
        public var detail: String

        public init(symbol: String, tone: Tone, what: String, detail: String) {
            self.symbol = symbol
            self.tone = tone
            self.what = what
            self.detail = detail
        }
    }

    public private(set) var pane: PaneID?
    public private(set) var maxEntries: Int
    /// Oldest first, deduplicated.
    public private(set) var entries: [AgentHistoryEntry] = []

    /// High-water mark timestamp to pass as `since` on incremental polls.
    public var lastTimestamp: Double? { entries.last?.at }

    public init(pane: PaneID? = nil, maxEntries: Int = 200) {
        self.pane = pane
        self.maxEntries = max(1, maxEntries)
    }

    /// Replaces the store with a full fetch result for `history.pane`.
    public mutating func replace(with history: AgentHistory) {
        pane = history.pane
        maxEntries = max(1, history.max)
        entries = []
        append(history.entries)
    }

    /// Merges an incremental fetch (`since` poll) for `history.pane`, dropping duplicates at or before
    /// the boundary. If `history.pane` differs from the current pane, replaces the store cleanly.
    @discardableResult
    public mutating func merge(_ history: AgentHistory) -> Int {
        if pane != nil && pane != history.pane {
            replace(with: history)
            return entries.count
        }
        pane = history.pane
        maxEntries = max(1, history.max)
        return append(history.entries)
    }

    /// Appends raw entries (oldest first), skipping any entry already present with the same timestamp
    /// and fields (handling inclusive `since` boundaries and repeated identical boundary timestamps).
    @discardableResult
    public mutating func append(_ incoming: [AgentHistoryEntry]) -> Int {
        guard !incoming.isEmpty else { return 0 }
        var added = 0
        // Count identical occurrences already in `entries` per timestamp so legitimate duplicate events
        // within a single batch are preserved while re-fetched boundary entries are skipped.
        var existingCounts: [EntryKey: Int] = [:]
        if let firstAt = incoming.first?.at {
            for existing in entries where existing.at >= firstAt {
                existingCounts[EntryKey(existing), default: 0] += 1
            }
        }
        var seenInBatch: [EntryKey: Int] = [:]
        for entry in incoming {
            let key = EntryKey(entry)
            let batchOrdinal = seenInBatch[key, default: 0] + 1
            seenInBatch[key] = batchOrdinal
            if batchOrdinal <= existingCounts[key, default: 0] {
                continue
            }
            entries.append(entry)
            added += 1
        }
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        return added
    }

    /// Clears all stored entries.
    public mutating func clear() {
        pane = nil
        entries.removeAll()
    }

    /// Formats one `AgentHistoryEntry` into plain, safe human text for Activity / History views.
    /// Plain-text entries (`drawsPlainText`: flagged `plain_text`, or osc) stay strictly plain text
    /// (`AgentNotice.plainLine`) without Markdown parsing. A state entry flagged `idle` reads "Idle" with
    /// a neutral symbol, never Done's check.
    public static func describe(_ entry: AgentHistoryEntry) -> Presentation {
        let state = entry.state ?? .unknown
        let isOsc = entry.source == "osc"
        let isPlain = entry.drawsPlainText
        var detail = entry.message.map { isPlain ? AgentNotice.plainLine($0) : PlainText.oneLine($0) } ?? ""
        let origin: String?
        if entry.guess == true {
            origin = "detected from output"
        } else if isOsc {
            origin = "from a terminal notification"
        } else if let source = entry.source, !source.isEmpty {
            origin = "from \(AgentKind.safeText(source))"
        } else {
            origin = nil
        }
        if let origin {
            if detail.isEmpty {
                detail = origin.prefix(1).uppercased() + origin.dropFirst()
            } else {
                detail += " (\(origin))"
            }
        }

        switch entry.event {
        case .state:
            let isIdle = entry.idle == true
            let now = isIdle ? AgentStatusGroup.idleTitle : label(for: state)
            let what: String
            if let from = entry.from, from != state {
                what = "\(label(for: from)) → \(now)"
            } else {
                what = now
            }
            if isIdle {
                return Presentation(symbol: "moon.zzz", tone: .secondary, what: what, detail: detail)
            }
            return Presentation(symbol: symbol(for: state), tone: tone(for: state), what: what, detail: detail)
        case .attention:
            let raised = entry.attention == true
            return Presentation(symbol: raised ? "bell.fill" : "checkmark",
                                tone: raised ? .attention : .success,
                                what: raised ? AgentStatusGroup.needsYou.title : "Resolved",
                                detail: detail)
        case .update:
            return Presentation(symbol: "text.bubble", tone: .secondary, what: "Update", detail: detail)
        case .mute:
            return Presentation(symbol: "bell.slash", tone: .muted, what: "Muted", detail: detail)
        case .unmute:
            return Presentation(symbol: "bell", tone: .secondary, what: "Unmuted", detail: detail)
        case .gone:
            return Presentation(symbol: "xmark.circle", tone: .secondary, what: "Ended", detail: detail)
        case .unknown:
            return Presentation(symbol: "questionmark.circle", tone: .secondary, what: entry.eventName, detail: detail)
        }
    }

    private static func label(for state: AgentInfo.State) -> String {
        switch state {
        case .starting: return "Starting"
        case .running: return "Working"
        case .waiting: return AgentStatusGroup.needsYou.title
        case .done: return AgentStatusGroup.done.title
        case .error: return "Error"
        case .unknown: return "Unknown"
        }
    }

    private static func symbol(for state: AgentInfo.State) -> String {
        switch state {
        case .starting, .running: return "sparkle"
        case .waiting: return "exclamationmark.circle.fill"
        case .done: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private static func tone(for state: AgentInfo.State) -> Presentation.Tone {
        switch state {
        case .starting, .running: return .accent
        case .waiting: return .attention
        case .done: return .success
        case .error: return .error
        case .unknown: return .secondary
        }
    }

    private struct EntryKey: Hashable {
        var atBits: UInt64
        var eventName: String
        var kind: String?
        var stateName: String?
        var fromName: String?
        var message: String?
        var session: String?
        var pid: Int32?
        var source: String?
        var guess: Bool?
        var attention: Bool?
        var muted: Bool?
        var idle: Bool?
        var plainText: Bool?

        init(_ e: AgentHistoryEntry) {
            atBits = e.at.bitPattern
            eventName = e.eventName
            kind = e.kind
            stateName = e.stateName
            fromName = e.fromName
            message = e.message
            session = e.session
            pid = e.pid
            source = e.source
            guess = e.guess
            attention = e.attention
            muted = e.muted
            idle = e.idle
            plainText = e.plainText
        }
    }
}
