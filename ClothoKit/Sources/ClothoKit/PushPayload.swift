import Foundation

// Foundation-only Codable schema for decrypted push payloads (v1 and v2 alert pushes, plus v2
// `/v1/clear` silent clear pushes), designed to be imported directly by both the iOS app and
// `ClothoNotify` Notification Service Extension without any AppKit/UIKit dependencies.

/// One item in a coalesced batch push (`batch` field of `PushAlertPayload`, clothod 0.1.34).
public struct PushBatchItem: Codable, Equatable, Sendable {
    /// Pane ID.
    public var pane: PaneID
    /// Tab title, if known.
    public var tab: String?
    /// Agent kind ("claude", "codex", …).
    public var kind: String
    /// Short summary, if available.
    public var summary: String?

    enum CodingKeys: String, CodingKey {
        case pane = "p"
        case tab = "tb"
        case kind = "k"
        case summary = "sm"
    }

    public init(pane: PaneID, tab: String? = nil, kind: String, summary: String? = nil) {
        self.pane = pane
        self.tab = tab
        self.kind = kind
        self.summary = summary
    }
}

/// Decrypted plaintext payload of a push alert (v1 and v2, `docs/push.md`).
public struct PushAlertPayload: Codable, Equatable, Sendable {
    /// Payload schema version (1 or 2).
    public var version: Int
    /// Machine label echoed from `push.register`.
    public var machine: String
    /// Pane ID.
    public var pane: PaneID
    /// Agent kind ("claude", "codex", …).
    public var kind: String
    /// Raw agent state ("waiting", "done", "error", …).
    public var state: String
    /// Agent message (for done, its last reply).
    public var message: String
    /// Unix timestamp in seconds.
    public var timestamp: Double
    /// Workspace name, if known.
    public var workspace: String?
    /// Workspace ID, if present (for canonical `threadIdentifier`).
    public var workspaceID: WorkspaceID?
    /// Tab display title, if known.
    public var tab: String?
    /// Project name (last component of cwd).
    public var project: String?
    /// First line of user prompt that started the turn.
    public var prompt: String?
    /// Last or requested tool name ("Bash", "Edit", …).
    public var tool: String?
    /// Tool key input ("npm test", file path, …).
    public var toolInput: String?
    /// Permission request ID for `agent.decide`.
    public var requestID: String?
    /// Turn duration in seconds.
    public var duration: Double?
    /// Daemon-generated one-line summary.
    public var summary: String?
    /// Daemon-determined `needs_user`.
    public var needsUser: Bool?

    // v2 (`alerts.v2`, clothod 0.1.34) fields:
    /// Compact tier token: `"a"` (action) or `"r"` (review).
    public var tierCode: String?
    /// Agent source: `"hook"`, `"detected"`, or `"osc"`.
    public var source: String?
    /// Whether this agent accepts replies from the phone.
    public var replyable: Bool?
    /// The wire's `pt`: `msg` and `sm` are plain text, not Markdown, whatever `src` says (the agent's
    /// `plain_text`). Absent means false. See `drawsPlainText`.
    public var plainText: Bool?
    /// Compact git change delta (e.g. `"+128 −32 · 6f"`, <= 32 chars).
    public var gitChanges: String?
    /// Structured options for interactive questions (`AskUserQuestion`).
    public var choices: [String]?
    /// Permission request kind (`rk`: `"q"` / `"p"` / `"t"`, feature `agent.questions`, clothod 0.1.37).
    public var reqKind: PermissionRequestKind?
    /// Structured questions (`qs`: `[{q, h?, ms?, o: [{l, d?}]}]`, feature `agent.questions`, clothod 0.1.37).
    public var questions: [AskQuestion]?
    /// Authoritative Tier-1 needs-you pane IDs currently active on this machine (for badge sync).
    public var needsYouPanes: [PaneID]?
    /// Additional coalesced review/done turns bundled into this push.
    public var batch: [PushBatchItem]?
    /// Fixed-size padding string (ignored by readers).
    public var pad: String?

    private struct CompactOption: Codable {
        var l: String
        var d: String?
    }

    private struct CompactQuestion: Codable {
        var q: String
        var h: String?
        var ms: Bool?
        var o: [CompactOption]?
    }

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case machine = "m"
        case pane = "p"
        case kind = "k"
        case state = "s"
        case message = "msg"
        case timestamp = "t"
        case workspace = "w"
        case workspaceID = "wid"
        case tab = "tb"
        case project = "pj"
        case prompt = "q"
        case tool
        case toolInput = "cmd"
        case requestID = "rq"
        case duration = "d"
        case summary = "sm"
        case needsUser = "nu"
        case tierCode = "tr"
        case source = "src"
        case replyable
        case plainText = "pt"
        case gitChanges = "gc"
        case choices
        case reqKind = "rk"
        case questions = "qs"
        case needsYouPanes = "ny"
        case batch
        case pad
    }

    public init(version: Int = 2, machine: String, pane: PaneID, kind: String, state: String,
                message: String = "", timestamp: Double, workspace: String? = nil,
                workspaceID: WorkspaceID? = nil, tab: String? = nil, project: String? = nil,
                prompt: String? = nil, tool: String? = nil, toolInput: String? = nil,
                requestID: String? = nil, duration: Double? = nil, summary: String? = nil,
                needsUser: Bool? = nil, tierCode: String? = nil, source: String? = nil,
                replyable: Bool? = nil, gitChanges: String? = nil, choices: [String]? = nil,
                reqKind: PermissionRequestKind? = nil, questions: [AskQuestion]? = nil,
                needsYouPanes: [PaneID]? = nil, batch: [PushBatchItem]? = nil, pad: String? = nil,
                plainText: Bool? = nil) {
        self.version = version
        self.machine = machine
        self.pane = pane
        self.kind = kind
        self.state = state
        self.message = message
        self.timestamp = timestamp
        self.workspace = workspace
        self.workspaceID = workspaceID
        self.tab = tab
        self.project = project
        self.prompt = prompt
        self.tool = tool
        self.toolInput = toolInput
        self.requestID = requestID
        self.duration = duration
        self.summary = summary
        self.needsUser = needsUser
        self.tierCode = tierCode
        self.source = source
        self.replyable = replyable
        self.plainText = plainText
        self.gitChanges = gitChanges
        self.choices = choices
        self.reqKind = reqKind
        self.questions = questions
        self.needsYouPanes = needsYouPanes
        self.batch = batch
        self.pad = pad
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        machine = try c.decode(String.self, forKey: .machine)
        pane = try c.decode(PaneID.self, forKey: .pane)
        kind = try c.decode(String.self, forKey: .kind)
        state = try c.decode(String.self, forKey: .state)
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        timestamp = try c.decode(Double.self, forKey: .timestamp)
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace)
        workspaceID = try c.decodeIfPresent(WorkspaceID.self, forKey: .workspaceID)
        tab = try c.decodeIfPresent(String.self, forKey: .tab)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        tool = try c.decodeIfPresent(String.self, forKey: .tool)
        toolInput = try c.decodeIfPresent(String.self, forKey: .toolInput)
        requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        needsUser = try c.decodeIfPresent(Bool.self, forKey: .needsUser)
        tierCode = try c.decodeIfPresent(String.self, forKey: .tierCode)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        replyable = try c.decodeIfPresent(Bool.self, forKey: .replyable)
        plainText = try c.decodeIfPresent(Bool.self, forKey: .plainText)
        gitChanges = try c.decodeIfPresent(String.self, forKey: .gitChanges)
        choices = try c.decodeIfPresent([String].self, forKey: .choices)
        let rawRK = try? c.decodeIfPresent(String.self, forKey: .reqKind)
        reqKind = PermissionRequestKind.fromPushCode(rawRK)
        if let compact = try? c.decodeIfPresent([CompactQuestion].self, forKey: .questions) {
            questions = compact.map { item in
                AskQuestion(
                    question: item.q,
                    header: item.h,
                    multiSelect: item.ms ?? false,
                    options: (item.o ?? []).map { AskQuestionOption(label: $0.l, description: $0.d) }
                )
            }
        } else {
            questions = nil
        }
        needsYouPanes = try c.decodeIfPresent([PaneID].self, forKey: .needsYouPanes)
        batch = try c.decodeIfPresent([PushBatchItem].self, forKey: .batch)
        pad = try c.decodeIfPresent(String.self, forKey: .pad)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(machine, forKey: .machine)
        try c.encode(pane, forKey: .pane)
        try c.encode(kind, forKey: .kind)
        try c.encode(state, forKey: .state)
        try c.encode(message, forKey: .message)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encodeIfPresent(workspace, forKey: .workspace)
        try c.encodeIfPresent(workspaceID, forKey: .workspaceID)
        try c.encodeIfPresent(tab, forKey: .tab)
        try c.encodeIfPresent(project, forKey: .project)
        try c.encodeIfPresent(prompt, forKey: .prompt)
        try c.encodeIfPresent(tool, forKey: .tool)
        try c.encodeIfPresent(toolInput, forKey: .toolInput)
        try c.encodeIfPresent(requestID, forKey: .requestID)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(needsUser, forKey: .needsUser)
        try c.encodeIfPresent(tierCode, forKey: .tierCode)
        try c.encodeIfPresent(source, forKey: .source)
        try c.encodeIfPresent(replyable, forKey: .replyable)
        try c.encodeIfPresent(plainText, forKey: .plainText)
        try c.encodeIfPresent(gitChanges, forKey: .gitChanges)
        try c.encodeIfPresent(choices, forKey: .choices)
        try c.encodeIfPresent(reqKind?.pushCode, forKey: .reqKind)
        if let questions, !questions.isEmpty {
            let compact = questions.map { q in
                CompactQuestion(
                    q: q.question,
                    h: q.header,
                    ms: q.multiSelect ? true : nil,
                    o: q.options.map { CompactOption(l: $0.label, d: $0.description) }
                )
            }
            try c.encode(compact, forKey: .questions)
        }
        try c.encodeIfPresent(needsYouPanes, forKey: .needsYouPanes)
        try c.encodeIfPresent(batch, forKey: .batch)
        try c.encodeIfPresent(pad, forKey: .pad)
    }

    /// Resolved urgency tier from `tr`, falling back cleanly for v1 payloads.
    public var tier: AlertTier {
        switch tierCode {
        case "a", "action": return .action
        case "r", "review": return .review
        case "p", "passive": return .passive
        default:
            if state == "waiting" || state == "error" || needsUser == true { return .action }
            if state == "done" { return .review }
            return .passive
        }
    }

    public var isOscSourced: Bool { source == "osc" }

    /// Whether the message and summary are plain text, never Markdown: `pt` says so, or the agent is
    /// osc-sourced (see `AgentInfo.drawsPlainText`). Who can answer (`canReply`) stays on the source.
    public var drawsPlainText: Bool { plainText == true || isOscSourced }

    /// Whether the alert offers Reply…. Never for an Antigravity that asks with its picker (kind
    /// `antigravity`, not osc-sourced, with `questions`; see `AgentInfo.holdsPickerQuestion`), whatever
    /// `replyable` says: typed text can't answer it.
    public var canReply: Bool {
        if kind == "antigravity", !isOscSourced, questions?.isEmpty == false { return false }
        if let replyable { return replyable }
        if isOscSourced { return false }
        return AgentKind.of(kind).isCodingAgent
    }

    public var hasPermissionRequest: Bool {
        guard let requestID else { return false }
        return !requestID.isEmpty
    }

    /// Parsed `(machineID, machineName)` from `machine` (`"<UUID> <displayName>"` as registered by iOS,
    /// falling back to `(machine, machine)` for plain labels).
    public var parsedLabel: (machineID: String, machineName: String) {
        PushEnvelope.parseMachineLabel(machine)
    }

    /// Canonical machine identifier parsed from `machine` (UUID string for iOS labels, else `machine`).
    public var machineID: String { parsedLabel.machineID }

    /// Human-readable machine display name parsed from `machine`.
    public var machineName: String { parsedLabel.machineName }

    /// Canonical notification identifier matching macOS & iOS (`"agent.<machineID>.<pane>"`).
    public var notificationIdentifier: String {
        AlertCoordinator.notificationIdentifier(machine: machineID, pane: pane)
    }

    /// Canonical thread identifier (`"<machineID>/<workspaceID>"` or `"<machineID>"`).
    public var threadIdentifier: String {
        AlertCoordinator.threadIdentifier(machine: machineID, workspaceID: workspaceID)
    }

    /// Resolved permission request kind (`rk` when present, falling back to `tool` name for v1).
    public var effectiveReqKind: PermissionRequestKind {
        reqKind ?? ((questions?.isEmpty == false) ? .question : PermissionRequestKind.inferred(fromTool: tool))
    }

    /// Canonical notification category (`agent.permission`, `agent.plan`, `agent.question`, `agent.review`, or `nil`).
    public var category: AlertNotificationCategory? {
        if hasPermissionRequest {
            switch effectiveReqKind {
            case .plan: return .plan
            case .question: return .question
            case .permission: return .permission
            }
        }
        guard canReply else { return nil }
        return tier == .review ? .review : .question
    }

    /// Renders this push payload into a unified `AgentNotice` (title, enriched subtitle, body).
    public func notice(machineName: String? = nil) -> AgentNotice {
        let displayMachine = machineName ?? self.machineName
        let usedPlaceTitle = tab != nil
            && AgentNotice.placeTitle(state: state, needsUser: needsUser, workspace: workspace, tab: tab) != nil
        var rendered = AgentNotice(
            kind: kind,
            state: state,
            machine: displayMachine,
            workspace: workspace,
            project: project,
            duration: duration,
            result: message.isEmpty ? nil : message,
            tool: tool,
            toolInput: toolInput,
            fallback: prompt,
            summary: summary,
            needsUser: needsUser,
            tab: tab,
            plainText: drawsPlainText,
            gitChanges: gitChanges,
            includeAgentInSubtitle: usedPlaceTitle,
            reqKind: reqKind,
            questions: questions,
            choices: choices
        )
        if let batch {
            let extra = batch.filter { $0.pane != pane }.count
            if extra > 0 {
                if rendered.body.isEmpty {
                    rendered.body = extra == 1 ? "1 more finished" : "\(extra) more finished"
                } else {
                    let suffix = extra == 1 ? " (+1 more finished)" : " (+\(extra) more finished)"
                    let room = max(0, AgentNotice.bodyLimit - suffix.count)
                    rendered.body = AgentNotice.clip(rendered.body, to: room) + suffix
                }
            }
        }
        return rendered
    }
}

/// Decrypted plaintext payload of a v2 `/v1/clear` silent push (`clothod 0.1.34`).
/// Wire shape: `{"v": 2, "op": "clear", "m": "<label>", "cleared": [<pane>...], "ny": [<pane>...], "pad": "..."}`.
public struct PushClearPayload: Codable, Equatable, Sendable {
    public var version: Int
    public var op: String
    public var machine: String
    /// Pane IDs whose delivered notifications should be removed immediately.
    public var cleared: [PaneID]
    /// Authoritative remaining Tier-1 needs-you pane IDs on this machine (for badge sync).
    public var needsYouPanes: [PaneID]
    public var pad: String?

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case op
        case machine = "m"
        case cleared
        case needsYouPanes = "ny"
        case pad
    }

    public init(version: Int = 2, op: String = "clear", machine: String, cleared: [PaneID],
                needsYouPanes: [PaneID] = [], pad: String? = nil) {
        self.version = version
        self.op = op
        self.machine = machine
        self.cleared = cleared
        self.needsYouPanes = needsYouPanes
        self.pad = pad
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 2
        op = try c.decode(String.self, forKey: .op)
        machine = try c.decode(String.self, forKey: .machine)
        cleared = try c.decodeIfPresent([PaneID].self, forKey: .cleared) ?? []
        needsYouPanes = try c.decodeIfPresent([PaneID].self, forKey: .needsYouPanes) ?? []
        pad = try c.decodeIfPresent(String.self, forKey: .pad)
    }

    /// Parsed `(machineID, machineName)` from `machine` (`"<UUID> <displayName>"` as registered by iOS,
    /// falling back to `(machine, machine)` for plain labels).
    public var parsedLabel: (machineID: String, machineName: String) {
        PushEnvelope.parseMachineLabel(machine)
    }

    /// Canonical machine identifier parsed from `machine` (UUID string for iOS labels, else `machine`).
    public var machineID: String { parsedLabel.machineID }

    /// Human-readable machine display name parsed from `machine`.
    public var machineName: String { parsedLabel.machineName }

    /// Canonical delivered-notification identifiers to remove from `UNUserNotificationCenter`.
    public var clearedIdentifiers: [String] {
        cleared.map { AlertCoordinator.notificationIdentifier(machine: machineID, pane: $0) }
    }
}

/// Single-pass discriminator for decrypted relay push plaintext (alert vs silent clear).
public enum PushEnvelope: Equatable, Sendable {
    case alert(PushAlertPayload)
    case clear(PushClearPayload)

    private struct OpProbe: Decodable {
        var op: String?
    }

    /// Splits an iOS push registration label (`"<UUID> <displayName>"`) into `(machineID, machineName)`.
    /// Non-UUID labels fall back to `(label, label)`.
    public static func parseMachineLabel(_ label: String) -> (machineID: String, machineName: String) {
        if let space = label.firstIndex(of: " "),
           let uuid = UUID(uuidString: String(label[..<space])) {
            let name = String(label[label.index(after: space)...])
            return (uuid.uuidString, name.isEmpty ? uuid.uuidString : name)
        }
        return (label, label)
    }

    public static func decode(from data: Data) throws -> PushEnvelope {
        let decoder = JSONDecoder()
        if let probe = try? decoder.decode(OpProbe.self, from: data), probe.op == "clear" {
            return .clear(try decoder.decode(PushClearPayload.self, from: data))
        }
        return .alert(try decoder.decode(PushAlertPayload.self, from: data))
    }
}
