#if LIVE_ACTIVITIES
import ActivityKit
import ClothoKit
import Foundation

/// A Live Activity that follows one agent (docs/push.md, "Live Activities"). Its content is what the machine
/// sends through the relay: the agent's state, kind and times, and the tool, the current command or file and
/// the last message or question. Those pass Apple and the relay unencrypted: the user chose to see them
/// ("Live Activity detail", 2026-10-28).
struct AgentActivityAttributes: ActivityAttributes {
    /// The relay's `content-state`, key for key. The text keys are optional: a clothod before the detail sends
    /// only the first four, and any of them is left out when it doesn't apply.
    struct ContentState: Codable, Hashable {
        /// running, waiting, done or error.
        var state: String
        /// The agent kind as the relay takes it (`relayKind`): claude, codex, deploy, other.
        var kind: String
        /// When the current state began (unix seconds).
        var since: Int
        /// When the turn began (unix seconds): the elapsed timer counts from here.
        var started: Int
        /// The tool in use, or the one waiting for permission: "Bash", "Edit".
        var tool: String? = nil
        /// The current command, file or pattern.
        var detail: String? = nil
        /// Done: the last message. Error: the error. Waiting: the question it shows.
        var msg: String? = nil
        /// Optional agent source ("hook", "detected", "osc", clothod 0.1.34).
        var src: String? = nil
        /// Optional replyability flag (clothod 0.1.34).
        var replyable: Bool? = nil
        /// The text is plain by contract (the agent's `plain_text`, clothod 0.1.39), whatever its source: shown
        /// as typed. Named as in the push record (`pt`). Only the phone's first content sets it so far.
        var pt: Bool? = nil
    }

    /// The app's id for the machine and the pane, to open it from the activity. Set on this phone when the
    /// activity starts; never sent anywhere.
    var machine: UUID
    var pane: UInt64
    /// Where the agent is and what it was asked, also set on this phone when the user follows it, and never
    /// sent anywhere. Optional, so activities an earlier build started still decode.
    var machineName: String? = nil
    var workspace: String? = nil
    var tab: String? = nil
    var prompt: String? = nil

    /// "devbox · Clotho / orchestrator".
    var place: String? {
        let inside = [workspace, tab].compactMap { $0.flatMap { Self.line($0, max: 60) } }.joined(separator: " / ")
        let parts = [machineName.flatMap { Self.line($0, max: 40) }, inside.isEmpty ? nil : inside].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// One line, at most `max` characters, ending in "…" when cut; nil if nothing is left.
    static func line(_ text: String, max: Int = 120) -> String? {
        let flat = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        if flat.isEmpty { return nil }
        return flat.count <= max ? flat : String(flat.prefix(max - 1)) + "…"
    }

    /// A kind as clothod sends it through the relay (`Live::content` in clothod's push.rs), which takes
    /// `^[a-z][a-z0-9_-]{0,31}$`: ASCII letters lowercased, every character but a-z, 0-9, "_" and "-" replaced
    /// by "-", cut at 32, and "other" when it doesn't then start with a letter. "Claude Code" is "claude-code";
    /// "9lives" and "" are "other". The phone's first content uses it too, so the name doesn't change when
    /// the machine's first update arrives.
    static func relayKind(_ kind: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in kind.unicodeScalars.prefix(32) {
            switch scalar {
            case "a"..."z", "0"..."9", "_", "-": out.append(scalar)
            case "A"..."Z": out.append(Unicode.Scalar(UInt8(scalar.value) + 32))
            default: out.append("-")
            }
        }
        guard let first = out.first, case "a"..."z" = first else { return "other" }
        return String(out)
    }

    static func content(_ state: ContentState, staleAfter seconds: TimeInterval = 900) -> ActivityContent<ContentState> {
        ActivityContent(state: state, staleDate: Date().addingTimeInterval(seconds))
    }
}

extension AgentActivityAttributes.ContentState {
    var startedDate: Date { Date(timeIntervalSince1970: TimeInterval(started)) }
    var sinceDate: Date { Date(timeIntervalSince1970: TimeInterval(since)) }
    var isOver: Bool { state == "done" || state == "error" }

    /// "Claude", "Copilot"; a kind ClothoKit's table doesn't know by its own text ("deploy"), and "other" as
    /// "Agent". Only ever shown as text.
    var name: String { AgentInfo.shortName(ofKind: kind) }

    /// Whether `msg` is a coding agent's (Markdown) or any other program's (plain text, shown as typed).
    /// `pt` says plain outright; else explicit `src` (clothod 0.1.34), falling back to `kind` on older daemons.
    private var isPlainText: Bool {
        if pt == true { return true }
        if let src { return src == "osc" }
        return !AgentKind.of(kind).isCodingAgent
    }

    /// "is working", "is waiting for you", "finished", "hit an error".
    var verb: String {
        switch state {
        case "waiting": return "is waiting for you"
        case "done": return "finished"
        case "error": return "hit an error"
        default: return "is working"
        }
    }

    /// The state line: "Claude is running Bash", "Claude wants to use Edit", "Claude finished".
    var headline: String {
        switch (state, tool.flatMap { AgentActivityAttributes.line($0, max: 64) }) {
        case ("running", let tool?): return "\(name) is running \(tool)"
        case ("waiting", let tool?): return "\(name) wants to use \(tool)"
        default: return "\(name) \(verb)"
        }
    }

    /// The tool for the compact Dynamic Island while it's in use: an MCP tool by its last part.
    var compactTool: String? {
        guard !isOver, let tool, !tool.isEmpty else { return nil }
        return tool.components(separatedBy: "__").last { !$0.isEmpty } ?? tool
    }

    /// The command or file, one line; only while the agent is in a tool.
    var detailLine: String? { isOver ? nil : detail.flatMap { AgentActivityAttributes.line($0, max: 200) } }

    /// The last message or the question, on one line; not while running. A coding agent's is cleaned of
    /// Markdown (a machine's push may carry it); plain text (`pt`, osc, any other kind) stays as typed.
    var messageLine: String? {
        guard state != "running" else { return nil }
        return msg.flatMap { AgentActivityAttributes.line(isPlainText ? AgentNotice.plainLine($0) : PlainText.oneLine($0), max: 300) }
    }

    var symbol: String {
        switch state {
        case "waiting": return "hand.raised.fill"
        case "done": return "checkmark.circle.fill"
        case "error": return "exclamationmark.triangle.fill"
        default: return "sparkles"
        }
    }
}
#endif
