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
    /// Compact git change delta (e.g. `"+128 −32 · 6f"`, <= 32 chars).
    public var gitChanges: String?
    /// Structured options for interactive questions (`AskUserQuestion`).
    public var choices: [String]?
    /// Authoritative Tier-1 needs-you pane IDs currently active on this machine (for badge sync).
    public var needsYouPanes: [PaneID]?
    /// Additional coalesced review/done turns bundled into this push.
    public var batch: [PushBatchItem]?
    /// Fixed-size padding string (ignored by readers).
    public var pad: String?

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
        case gitChanges = "gc"
        case choices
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
                needsYouPanes: [PaneID]? = nil, batch: [PushBatchItem]? = nil, pad: String? = nil) {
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
        self.gitChanges = gitChanges
        self.choices = choices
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
        gitChanges = try c.decodeIfPresent(String.self, forKey: .gitChanges)
        choices = try c.decodeIfPresent([String].self, forKey: .choices)
        needsYouPanes = try c.decodeIfPresent([PaneID].self, forKey: .needsYouPanes)
        batch = try c.decodeIfPresent([PushBatchItem].self, forKey: .batch)
        pad = try c.decodeIfPresent(String.self, forKey: .pad)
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

    public var canReply: Bool {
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

    /// Canonical notification category (`agent.permission`, `agent.question`, `agent.review`, or `nil`).
    public var category: AlertNotificationCategory? {
        if hasPermissionRequest { return .permission }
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
            plainText: isOscSourced,
            gitChanges: gitChanges,
            includeAgentInSubtitle: usedPlaceTitle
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
