import Foundation

// Shared structured Turn Card & Briefing aggregator (`agent.turns` + `PaneGit.Changes` + `PeekLines`)
// used by macOS Activity Turn Cards & Turn Review Drawer (`⇧⌘D`) and iOS Dual-Mode Briefing View.

public struct BriefingTurnCard: Equatable, Sendable, Identifiable {
    public var id: UInt64 { turn.turnId }
    public var turn: AgentTurn
    public var isActive: Bool
    /// Sanitized single-line prompt that initiated this turn, if any.
    public var promptText: String?
    /// Formatted elapsed duration ("4m", "32s") for completed turns.
    public var durationText: String?
    /// Compact diff delta badge ("+128 −32 · 6f"), when files changed during this turn.
    public var diffBadge: String?
    /// Grouped tool pill summaries, e.g. [("Bash", 4, 1)] = (name, total, failures).
    public var toolPills: [ToolPill]
    /// Sanitized headline summary.
    public var summaryText: String?
    /// Safe parsed Markdown blocks from `fullReply ?? summary`.
    public var replyBlocks: [SafeMarkdown.Block]

    public struct ToolPill: Equatable, Sendable {
        public var name: String
        public var count: Int
        public var failures: Int

        public init(name: String, count: Int, failures: Int = 0) {
            self.name = name
            self.count = count
            self.failures = failures
        }

        public var label: String {
            var base = count > 1 ? "\(name) ×\(count)" : name
            if failures > 0 { base += " (\(failures) failed)" }
            return base
        }
    }

    public init(turn: AgentTurn, isActive: Bool = false, plainTextOnly: Bool = false) {
        self.turn = turn
        self.isActive = isActive
        let cleanedPrompt = turn.prompt.map { SafeMarkdown.sanitize($0, maxCharacters: 300).trimmingCharacters(in: .whitespacesAndNewlines) }
        self.promptText = cleanedPrompt?.isEmpty == false ? cleanedPrompt : nil
        self.durationText = turn.duration.flatMap { RelativeTime.duration($0) }
        self.diffBadge = turn.diffDelta?.compactText
        self.toolPills = Self.aggregateTools(turn.tools)

        let cleanedSummary = turn.summary.map { SafeMarkdown.sanitize($0, maxCharacters: 600).trimmingCharacters(in: .whitespacesAndNewlines) }
        self.summaryText = cleanedSummary?.isEmpty == false ? cleanedSummary : nil

        let bodySource = (turn.fullReply?.isEmpty == false ? turn.fullReply : turn.summary) ?? ""
        if bodySource.isEmpty {
            self.replyBlocks = []
        } else if plainTextOnly {
            self.replyBlocks = SafeMarkdown.plainTextBlocks(bodySource)
        } else {
            self.replyBlocks = SafeMarkdown.parse(bodySource)
        }
    }

    private static func aggregateTools(_ tools: [AgentTurnTool]) -> [ToolPill] {
        var order: [String] = []
        var counts: [String: (total: Int, failed: Int)] = [:]
        for tool in tools {
            let name = DiffText.display(tool.name)
            guard !name.isEmpty else { continue }
            if counts[name] == nil { order.append(name) }
            var entry = counts[name] ?? (0, 0)
            entry.total += 1
            if !tool.ok { entry.failed += 1 }
            counts[name] = entry
        }
        return order.map { name in
            let entry = counts[name] ?? (0, 0)
            return ToolPill(name: name, count: entry.total, failures: entry.failed)
        }
    }
}

/// Per-pane turn timeline aggregator combining `agent.turns`, live `agent.turn` events,
/// `PeekLines`, and `PaneGit.Changes`.
public struct AgentBriefingStore: Equatable, Sendable {
    public private(set) var pane: PaneID?
    public private(set) var maxTurns: Int
    /// Finalized turns in chronological order (oldest first, matching `agent.turns`).
    public private(set) var turns: [AgentTurn] = []
    /// Currently in-progress turn, if any.
    public private(set) var activeTurn: AgentTurn?
    /// Latest live terminal peek lines for this pane.
    public private(set) var peekLines: [String] = []
    /// Latest git changes summary for this pane.
    public private(set) var gitChanges: PaneGit.Changes?

    public init(pane: PaneID? = nil, maxTurns: Int = 50) {
        self.pane = pane
        self.maxTurns = max(1, maxTurns)
    }

    public var latestTurnId: UInt64? { turns.last?.turnId }
    public var latestTurn: AgentTurn? { activeTurn ?? turns.last }

    /// Merges a full or incremental `agent.turns` RPC response (preserving any richer `fullReply`
    /// already present if the newer record omitted it).
    public mutating func merge(_ result: AgentTurnsResult) {
        if pane != result.pane {
            pane = result.pane
            turns.removeAll()
            activeTurn = nil
            peekLines.removeAll()
            gitChanges = nil
        }
        maxTurns = max(1, result.max)
        for incoming in result.turns {
            upsert(incoming)
        }
        activeTurn = result.active
        trim()
    }

    /// Applies a live lightweight `agent.turn` event without losing an already-fetched `fullReply`.
    public mutating func apply(liveTurn: AgentTurn, pane targetPane: PaneID) {
        guard pane == nil || pane == targetPane else { return }
        pane = targetPane
        if activeTurn?.turnId == liveTurn.turnId { activeTurn = nil }
        upsert(liveTurn)
        trim()
    }

    public mutating func updatePeek(_ lines: [String]) {
        peekLines = lines
    }

    public mutating func updateGitChanges(_ changes: PaneGit.Changes?) {
        gitChanges = changes
    }

    public mutating func clear() {
        turns.removeAll()
        activeTurn = nil
        peekLines.removeAll()
        gitChanges = nil
    }

    /// Builds `BriefingTurnCard` items (newest first by default for Activity & Briefing timelines).
    public func cards(newestFirst: Bool = true, plainTextOnly: Bool = false) -> [BriefingTurnCard] {
        var list = turns.map { BriefingTurnCard(turn: $0, isActive: false, plainTextOnly: plainTextOnly) }
        if let activeTurn {
            list.append(BriefingTurnCard(turn: activeTurn, isActive: true, plainTextOnly: plainTextOnly))
        }
        return newestFirst ? Array(list.reversed()) : list
    }

    /// Formats a clean, plain-text summary suitable for "Copy Summary".
    public static func copyableSummary(for turn: AgentTurn) -> String {
        var parts: [String] = []
        if let prompt = turn.prompt, !prompt.isEmpty {
            parts.append("Prompt: \(SafeMarkdown.sanitize(prompt, maxCharacters: 300))")
        }
        if let full = turn.fullReply, !full.isEmpty {
            parts.append(SafeMarkdown.plainText(of: SafeMarkdown.parse(full)))
        } else if let summary = turn.summary, !summary.isEmpty {
            parts.append(SafeMarkdown.sanitize(summary, maxCharacters: 600))
        }
        if let delta = turn.diffDelta, !delta.isEmpty, let compact = delta.compactText {
            let paths = delta.paths.prefix(10).map(DiffText.display).joined(separator: ", ")
            parts.append(paths.isEmpty ? "Changes: \(compact)" : "Changes: \(compact) (\(paths))")
        }
        return parts.joined(separator: "\n\n")
    }

    private mutating func upsert(_ incoming: AgentTurn) {
        if let idx = turns.firstIndex(where: { $0.turnId == incoming.turnId }) {
            var merged = incoming
            if merged.fullReply == nil, let existingFull = turns[idx].fullReply {
                merged.fullReply = existingFull
            }
            if merged.diffDelta == nil, let existingDelta = turns[idx].diffDelta {
                merged.diffDelta = existingDelta
            }
            if merged.tools.isEmpty, !turns[idx].tools.isEmpty {
                merged.tools = turns[idx].tools
            }
            if merged.prompt == nil, let existingPrompt = turns[idx].prompt {
                merged.prompt = existingPrompt
            }
            turns[idx] = merged
        } else {
            turns.append(incoming)
            turns.sort { $0.turnId < $1.turnId }
        }
    }

    private mutating func trim() {
        if turns.count > maxTurns {
            turns.removeFirst(turns.count - maxTurns)
        }
    }
}
