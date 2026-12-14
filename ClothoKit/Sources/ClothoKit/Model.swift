import Foundation

// The model clothod owns: Machine (the daemon) > Workspace > Tab > split tree > Pane.
// Shapes and JSON names follow docs/protocol.md ("Model"). IDs are integers below 2^53, stable for the
// object's life and never reused within one daemon `instance`.

public typealias WorkspaceID = UInt64
public typealias TabID = UInt64
public typealias PaneID = UInt64
public typealias SplitID = UInt64

/// `horizontal` puts `a` left of `b`; `vertical` puts `a` above `b`.
public enum Axis: String, Codable, Sendable {
    case horizontal, vertical
}

/// Where `pane.split` puts the new pane relative to the existing one.
public enum Direction: String, Codable, Sendable, CaseIterable {
    case right, down, left, up

    public var axis: Axis { self == .left || self == .right ? .horizontal : .vertical }
    /// True when the new pane becomes `b` (right or below).
    public var newPaneIsSecond: Bool { self == .right || self == .down }
}

/// A node of a tab's split tree: `{"type": "pane", "pane"}` or `{"type": "split", "id", "axis", "ratio", "a", "b"}`.
public indirect enum Layout: Equatable, Sendable {
    case pane(PaneID)
    /// `ratio` is `a`'s share, between 0.05 and 0.95.
    case split(id: SplitID, axis: Axis, ratio: Double, a: Layout, b: Layout)

    public static let ratioRange: ClosedRange<Double> = 0.05...0.95

    /// Panes in reading order (left to right, top to bottom).
    public var panes: [PaneID] {
        switch self {
        case .pane(let id): return [id]
        case .split(_, _, _, let a, let b): return a.panes + b.panes
        }
    }

    public func contains(_ pane: PaneID) -> Bool { panes.contains(pane) }
}

extension Layout: Codable {
    private enum CodingKeys: String, CodingKey { case type, pane, id, axis, ratio, a, b }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "pane":
            self = .pane(try c.decode(PaneID.self, forKey: .pane))
        case "split":
            self = .split(id: try c.decode(SplitID.self, forKey: .id), axis: try c.decode(Axis.self, forKey: .axis),
                          ratio: try c.decode(Double.self, forKey: .ratio),
                          a: try c.decode(Layout.self, forKey: .a), b: try c.decode(Layout.self, forKey: .b))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown layout node \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pane(let id):
            try c.encode("pane", forKey: .type)
            try c.encode(id, forKey: .pane)
        case let .split(id, axis, ratio, a, b):
            try c.encode("split", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(axis, forKey: .axis)
            try c.encode(ratio, forKey: .ratio)
            try c.encode(a, forKey: .a)
            try c.encode(b, forKey: .b)
        }
    }
}

/// How a pane's process ended: `{"code": 0}` or `{"signal": 9}`.
public struct PaneExit: Codable, Equatable, Sendable {
    public var code: Int32?
    public var signal: Int32?

    public init(code: Int32? = nil, signal: Int32? = nil) {
        self.code = code
        self.signal = signal
    }
}

/// Urgency tier of an agent's current state (`alerts.v2`, clothod 0.1.34).
public enum AlertTier: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// Needs user action: permission request, question, failed turn, or terminal bell.
    case action
    /// Finished turn worth reviewing (`done` with `needs_user == false`).
    case review
    /// Background / no alert needed (working, muted, settling, resolved, or suppressed).
    case passive
}

/// Per-machine, per-workspace, or per-pane notification mode (`notify.set`, clothod 0.1.34).
public enum NotifyMode: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// Default smart policy: action alerts always notify; done turns notify when long enough or watched.
    case smart
    /// Notify only on Tier-1 `action` items (permissions, questions, errors).
    case actionOnly = "action_only"
    /// Notify on both `action` items and `review` (done) turns.
    case notifyDone = "notify_done"
    /// Silence all notifications and pushes in this scope.
    case muted

    public var title: String {
        switch self {
        case .smart: return "Smart (Default)"
        case .actionOnly: return "Action Only"
        case .notifyDone: return "Notify on Done"
        case .muted: return "Muted"
        }
    }

    public var shortTitle: String {
        switch self {
        case .smart: return "Smart"
        case .actionOnly: return "Action Only"
        case .notifyDone: return "Notify on Done"
        case .muted: return "Muted"
        }
    }
}

/// User presence state reported by clients (`client.presence`, clothod 0.1.34).
public enum PresenceState: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// Clotho is frontmost and the user is active (looking at `focused_panes`).
    case focused
    /// The machine is unlocked and the user is active in another app.
    case present
    /// The screen is locked, asleep, or idle beyond threshold.
    case away
}

/// Scope for `notify.set` (`alerts.v2`, clothod 0.1.34).
public enum NotifyScope: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case machine, workspace, pane
}

/// Per-device phone preference for Tier-2 `review` (done) pushes (`push.register`, clothod 0.1.34).
public enum DonePushPreference: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// Follow machine/workspace/pane policy and `min_turn_secs`.
    case auto
    /// Always push finished turns (unless muted/snoozed).
    case always
    /// Never push plain finished turns to this device; push Tier-1 `action` only.
    case never
}

/// Reply of `notify.set` (`alerts.v2`, clothod 0.1.34).
public struct NotifyPolicyResult: Codable, Equatable, Sendable {
    public var scope: NotifyScope
    public var id: UInt64?
    public var notifyMode: NotifyMode?
    public var watchOnce: Bool
    public var snoozeUntil: Double?

    enum CodingKeys: String, CodingKey {
        case scope, id
        case notifyMode = "notify_mode"
        case watchOnce = "watch_once"
        case snoozeUntil = "snooze_until"
    }

    public init(scope: NotifyScope, id: UInt64? = nil, notifyMode: NotifyMode? = nil, watchOnce: Bool = false,
                snoozeUntil: Double? = nil) {
        self.scope = scope
        self.id = id
        self.notifyMode = notifyMode
        self.watchOnce = watchOnce
        self.snoozeUntil = snoozeUntil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scope = try c.decode(NotifyScope.self, forKey: .scope)
        id = try c.decodeIfPresent(UInt64.self, forKey: .id)
        notifyMode = try? c.decodeIfPresent(NotifyMode.self, forKey: .notifyMode)
        watchOnce = try c.decodeIfPresent(Bool.self, forKey: .watchOnce) ?? false
        snoozeUntil = try c.decodeIfPresent(Double.self, forKey: .snoozeUntil)
    }
}

/// One privacy-safe push/alert decision entry from `push.log` (`alerts.v2`, clothod 0.1.34).
public struct PushDecisionEntry: Codable, Equatable, Sendable {
    /// Unix timestamp in seconds.
    public var at: Double
    /// e.g. "sent", "cleared", "suppressed", "dropped", "held", "deferred", "batched".
    public var decision: String
    public var pane: PaneID
    public var agent: String
    public var state: String
    public var tier: String
    /// Privacy-safe classification label emitted by clothod ("needs-you", "done", or "unknown") —
    /// never workspace/tab names or private payloads.
    public var label: String
    public var silent: Bool?
    public var devices: Int?
    public var reason: String?

    public var date: Date { Date(timeIntervalSince1970: at) }
    public var parsedTier: AlertTier? { AlertTier(rawValue: tier) }

    public init(at: Double, decision: String, pane: PaneID, agent: String, state: String, tier: String,
                label: String, silent: Bool? = nil, devices: Int? = nil, reason: String? = nil) {
        self.at = at
        self.decision = decision
        self.pane = pane
        self.agent = agent
        self.state = state
        self.tier = tier
        self.label = label
        self.silent = silent
        self.devices = devices
        self.reason = reason
    }
}

/// Reply of `push.log` (`alerts.v2`, clothod 0.1.34).
public struct PushDecisionLog: Codable, Equatable, Sendable {
    public var entries: [PushDecisionEntry]
    public var max: Int

    public init(entries: [PushDecisionEntry], max: Int = 200) {
        self.entries = entries
        self.max = max
    }
}

/// One agent's hook installation status (`hooks.status`, `hooks.install`, `hooks.uninstall`, clothod 0.1.34).
public struct AgentHookStatus: Codable, Equatable, Sendable, Identifiable {
    /// The agents `clothod hooks` installs for (`hooks.install` / `hooks.uninstall`): clothod 0.1.38's
    /// list, `AgentKind.hookable`. An older daemon has `gemini` where this has `antigravity`.
    public static let supportedAgents: [String] = AgentKind.hookable

    /// A kind an older clothod had hooks for (`gemini`): never installed, listed only while it is there.
    public var isRetired: Bool { AgentKind.retiredHookable.contains(agent) }

    /// Whether Clotho's hook is in the agent's file, current or not. A `conflict` or `invalid` file has
    /// none; for a status this client doesn't know, the daemon's `installed` flag decides.
    public var isThere: Bool {
        switch status {
        case .installed, .outdated: return true
        case .unknown: return installed
        case .notInstalled, .conflict, .invalid: return false
        }
    }

    /// Whether to offer installing (or updating) this agent's hook: not for a retired kind, and not over
    /// a `conflict` or `invalid` file, which the daemon refuses to write.
    public var offersInstall: Bool {
        !isRetired && (status == .notInstalled || status == .outdated)
    }

    /// The lines to show, in the daemon's order: a retired kind's line is dropped unless its hook is
    /// still there (so it can be removed); everything else stays.
    public static func listed(_ statuses: [AgentHookStatus]) -> [AgentHookStatus] {
        statuses.filter { !$0.isRetired || $0.isThere }
    }

    public enum Status: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
        case installed
        case outdated
        case notInstalled = "not_installed"
        case conflict
        case invalid
        case unknown

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Status(rawValue: raw) ?? .unknown
        }
    }

    public var id: String { agent }
    public var agent: String
    public var status: Status
    public var chained: Bool
    public var installed: Bool
    public var upToDate: Bool
    public var file: String
    public var exists: Bool
    public var dirExists: Bool
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case agent, status, chained, installed
        case upToDate = "up_to_date"
        case file, exists
        case dirExists = "dir_exists"
        case error
    }

    public init(agent: String, status: Status, chained: Bool = false, installed: Bool, upToDate: Bool,
                file: String, exists: Bool = false, dirExists: Bool = false, error: String? = nil) {
        self.agent = agent
        self.status = status
        self.chained = chained
        self.installed = installed
        self.upToDate = upToDate
        self.file = file
        self.exists = exists
        self.dirExists = dirExists
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(String.self, forKey: .agent)
        status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .unknown
        chained = try c.decodeIfPresent(Bool.self, forKey: .chained) ?? false
        installed = try c.decodeIfPresent(Bool.self, forKey: .installed) ?? false
        upToDate = try c.decodeIfPresent(Bool.self, forKey: .upToDate) ?? false
        file = try c.decodeIfPresent(String.self, forKey: .file) ?? ""
        exists = try c.decodeIfPresent(Bool.self, forKey: .exists) ?? false
        dirExists = try c.decodeIfPresent(Bool.self, forKey: .dirExists) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

/// One agent's outcome in `hooks.install` / `hooks.uninstall` (`hooks`, clothod 0.1.34).
public struct HookInstallResult: Codable, Equatable, Sendable {
    public var agent: String
    public var file: String
    public var changed: Bool
    public var status: AgentHookStatus.Status
    public var backup: String?
    public var message: String

    public init(agent: String, file: String, changed: Bool, status: AgentHookStatus.Status,
                backup: String? = nil, message: String) {
        self.agent = agent
        self.file = file
        self.changed = changed
        self.status = status
        self.backup = backup
        self.message = message
    }

    enum CodingKeys: String, CodingKey { case agent, file, changed, status, backup, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(String.self, forKey: .agent)
        file = try c.decodeIfPresent(String.self, forKey: .file) ?? ""
        changed = try c.decodeIfPresent(Bool.self, forKey: .changed) ?? false
        status = try c.decodeIfPresent(AgentHookStatus.Status.self, forKey: .status) ?? .unknown
        backup = try c.decodeIfPresent(String.self, forKey: .backup)
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

/// Reply of `hooks.install` / `hooks.uninstall` and body of the `hooks` event (`hooks`, clothod 0.1.34).
public struct HooksMutationResult: Codable, Equatable, Sendable {
    public var results: [HookInstallResult]
    public var agents: [AgentHookStatus]

    public init(results: [HookInstallResult] = [], agents: [AgentHookStatus]) {
        self.results = results
        self.agents = agents
    }

    enum CodingKeys: String, CodingKey { case results, agents }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        results = try c.decodeIfPresent([HookInstallResult].self, forKey: .results) ?? []
        agents = try c.decodeIfPresent([AgentHookStatus].self, forKey: .agents) ?? []
    }
}

/// A coding agent (Claude Code, Codex, …) running in a pane, as clothod reports it in the pane's `agent`
/// field. Draft shape from clothod-80; unknown fields and states are tolerated.
public struct AgentInfo: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable, CaseIterable {
        case starting, running, waiting, done, error
        /// A state this client doesn't know yet.
        case unknown

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = State(rawValue: raw) ?? .unknown
        }
    }

    /// "claude", "codex", …
    public var kind: String
    public var state: State
    /// "hook" when the agent reports through `clothod hooks`, otherwise detected from the terminal.
    public var source: String?
    /// What the agent says it's doing or waiting for.
    public var message: String?
    /// When the state last changed, in seconds since 1970.
    public var since: Double?
    /// True until someone acknowledges a waiting, done or error state (`agent.ack`).
    public var attention: Bool?
    /// The agent's own session id, if it has one.
    public var session: String?
    /// Muted by the user (`agent.mute`): it stays quiet, whatever it does, until unmuted or until this
    /// agent session ends. Absent means not muted.
    public var muted: Bool?
    /// The wire's `quiet`: the last rise of `attention` happened while the user was at the pane (a turn
    /// ending into `done` within 60 s of their input there). It still counts as attention (badge, Agents
    /// panel), but no notification goes out for it. Kept until the next rise. Absent (older daemons)
    /// means false. Not `isQuiet`, which is about a detected agent going quiet.
    public var quietRise: Bool?
    /// The first line of what the user typed to start this turn (at most 120 characters); nil for turns
    /// nobody typed (a peer's message, a task waking it). For done, `message` is the agent's last reply.
    public var prompt: String?
    /// The last tool the agent used this turn ("Bash"), and its key input ("npm test", a file path, a
    /// pattern; at most 160 characters). For a permission wait, what it asks to run.
    public var tool: String?
    public var toolInput: String?
    /// When this turn began, in seconds since 1970.
    public var turnStarted: Double?
    /// Permission requests the agent waits on, oldest first (`agent.decide` answers one). Absent (older
    /// daemons, Codex) means none; see `pendingRequests`.
    public var requests: [PermissionRequest]?
    /// A one-line summary of `message` the daemon had Haiku write (`agent.summary`, clothod 0.1.29), plain
    /// text. Notifications prefer it to the message; absent on older daemons or until it's written.
    public var summary: String?
    /// True while the daemon's rewrite of `summary` is on its way (at most ~30 s); a `pane` event brings
    /// the new summary with this false. Absent means false. See `isSummaryPending`.
    public var summaryPending: Bool?
    /// The wire's `needs_user` (clothod 0.1.31, feature `alerts`): true when the user has to do something
    /// (always for waiting and error; for done, a reply that ends in a question or a blocked turn), false
    /// when the agent only finished. Nil when not known: while it works, possibly while a done turn
    /// settles, and on older daemons, where notifications are worded by `state` as before. It may change
    /// once, together with `summary`, while `summaryPending` is true.
    public var needsUser: Bool?
    /// A hook reported done and the daemon's settle window (about 30 s) is running: `attention` hasn't
    /// risen for this turn yet. Shown as done, with no badge or notification. Absent (older daemons)
    /// means false. See `isSettling`.
    public var settling: Bool?
    /// Server-computed urgency tier (`alerts.v2`, clothod 0.1.34): `.action`, `.review`, or `.passive`.
    /// Nil on older daemons or unknown wire values; see `effectiveTier`.
    public var tier: AlertTier?
    /// Monotonic id for the current attention rise (`alerts.v2`, clothod 0.1.34), echoed in `agent.resolved`.
    public var attentionId: UInt64?
    /// Structured answer options from `AskUserQuestion` or similar rich prompts (`agent.rich`, clothod 0.1.34).
    public var choices: [String]?
    /// Structured questions extracted from `AskUserQuestion` (`agent.questions`, clothod 0.1.37).
    public var questions: [AskQuestion]?
    /// The Antigravity `ask_question` call that `questions` belong to (feature `agent.answer`, clothod
    /// 0.1.40): present only while its picker is believed to be up and no answer was sent for it. Its
    /// `id` is what `agent.answer` takes. Absent otherwise; see `holdsPickerQuestion` and `answerPolicy`.
    public var question: AgentQuestion?
    /// True when a hooked running agent stayed silent beyond `stall_timeout_secs` (`agent.turns`, clothod 0.1.35).
    public var stalled: Bool?
    /// The wire's `idle`: the agent rests at its prompt with nothing for the user (a `done` that isn't a
    /// finished turn to review: a fresh agent's first done, or a wait that was dropped). The daemon sends
    /// it with `attention` false. Absent (older daemons) means false. See `isIdle`.
    public var idle: Bool?
    /// The wire's `plain_text`: `message` and `summary` are plain text, not Markdown, whatever `source`
    /// says (a hooked agent whose wait text comes from the terminal). Absent means false. See
    /// `drawsPlainText`.
    public var plainText: Bool?

    /// Whether a better summary is still coming.
    public var isSummaryPending: Bool { summaryPending == true }
    /// Whether this agent has triggered stalled-agent escalation.
    public var isStalled: Bool { stalled == true }

    enum CodingKeys: String, CodingKey {
        case kind, state, source, message, since, attention, session, muted, prompt, tool, requests, summary
        case summaryPending = "summary_pending"
        case needsUser = "needs_user"
        case settling
        case quietRise = "quiet"
        case toolInput = "tool_input"
        case turnStarted = "turn_started"
        case tier
        case attentionId = "attention_id"
        case choices
        case questions
        case question
        case stalled
        case idle
        case plainText = "plain_text"
    }

    public init(kind: String, state: State, source: String? = nil, message: String? = nil, since: Double? = nil,
                attention: Bool? = nil, session: String? = nil, muted: Bool? = nil, quietRise: Bool? = nil,
                prompt: String? = nil, tool: String? = nil, toolInput: String? = nil, turnStarted: Double? = nil,
                requests: [PermissionRequest]? = nil, summary: String? = nil, summaryPending: Bool? = nil,
                needsUser: Bool? = nil, settling: Bool? = nil, tier: AlertTier? = nil,
                attentionId: UInt64? = nil, choices: [String]? = nil, questions: [AskQuestion]? = nil,
                stalled: Bool? = nil, idle: Bool? = nil, plainText: Bool? = nil, question: AgentQuestion? = nil) {
        self.kind = kind
        self.state = state
        self.source = source
        self.message = message
        self.since = since
        self.attention = attention
        self.session = session
        self.muted = muted
        self.quietRise = quietRise
        self.prompt = prompt
        self.tool = tool
        self.toolInput = toolInput
        self.turnStarted = turnStarted
        self.requests = requests
        self.summary = summary
        self.summaryPending = summaryPending
        self.needsUser = needsUser
        self.settling = settling
        self.tier = tier
        self.attentionId = attentionId
        self.choices = choices
        self.questions = questions
        self.stalled = stalled
        self.idle = idle
        self.plainText = plainText
        self.question = question
    }

    /// Tolerates unknown future `tier` strings without failing to decode the pane/state event.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        state = try c.decode(State.self, forKey: .state)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        since = try c.decodeIfPresent(Double.self, forKey: .since)
        attention = try c.decodeIfPresent(Bool.self, forKey: .attention)
        session = try c.decodeIfPresent(String.self, forKey: .session)
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted)
        quietRise = try c.decodeIfPresent(Bool.self, forKey: .quietRise)
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        tool = try c.decodeIfPresent(String.self, forKey: .tool)
        toolInput = try c.decodeIfPresent(String.self, forKey: .toolInput)
        turnStarted = try c.decodeIfPresent(Double.self, forKey: .turnStarted)
        requests = try c.decodeIfPresent([PermissionRequest].self, forKey: .requests)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        summaryPending = try c.decodeIfPresent(Bool.self, forKey: .summaryPending)
        needsUser = try c.decodeIfPresent(Bool.self, forKey: .needsUser)
        settling = try c.decodeIfPresent(Bool.self, forKey: .settling)
        tier = try? c.decodeIfPresent(AlertTier.self, forKey: .tier)
        attentionId = try c.decodeIfPresent(UInt64.self, forKey: .attentionId)
        choices = try c.decodeIfPresent([String].self, forKey: .choices)
        questions = try? c.decodeIfPresent([AskQuestion].self, forKey: .questions)
        question = try? c.decodeIfPresent(AgentQuestion.self, forKey: .question)
        stalled = try c.decodeIfPresent(Bool.self, forKey: .stalled)
        idle = try c.decodeIfPresent(Bool.self, forKey: .idle)
        plainText = try c.decodeIfPresent(Bool.self, forKey: .plainText)
    }

    /// The permission requests waiting for an answer; empty when none.
    public var pendingRequests: [PermissionRequest] { requests ?? [] }

    /// Structured questions offered on the head pending request or mirrored on this agent; empty when none.
    public var pendingQuestions: [AskQuestion] {
        if let reqQuestions = pendingRequests.first?.questions, !reqQuestions.isEmpty { return reqQuestions }
        if let questions, !questions.isEmpty { return questions }
        return []
    }

    /// Whether this agent asks through a picker in its own terminal UI: a hook-reported Antigravity with
    /// `questions` (feature `agent.answer`, clothod 0.1.40). No typed reply may reach it (the text would
    /// land on whichever line the picker highlights, and the daemon refuses it with `question_pending`):
    /// it has no `pendingChoices`, `acceptsReplies` is false, and `answerPolicy` says how it may be
    /// answered. True in any state, with or without `question`, as the daemon's own rule is.
    public var holdsPickerQuestion: Bool { kind == "antigravity" && isHookSourced && !(questions ?? []).isEmpty }

    /// Choices offered on this agent (or its first pending request); empty when none. Always empty for an
    /// agent that `holdsPickerQuestion`: a choice is typed as its label, and nothing may be typed there.
    public var pendingChoices: [String] {
        if holdsPickerQuestion { return [] }
        if let choices, !choices.isEmpty { return choices }
        if let reqChoices = pendingRequests.first?.choices, !reqChoices.isEmpty { return reqChoices }
        if let firstOptions = pendingQuestions.first?.options, !firstOptions.isEmpty {
            return firstOptions.map(\.label)
        }
        return []
    }

    /// Server tier when reported, otherwise derived from `needsAttention`, `state`, `stalled`, and `needsUser`.
    public var effectiveTier: AlertTier {
        if let tier { return tier }
        guard needsAttention else { return .passive }
        if isStalled { return .action }
        return state == .done && needsUser != true ? .review : .action
    }

    /// How long the turn took, once it ended (done or error): `since` minus `turnStarted`. Nil for an
    /// idle agent: its done is not the end of a turn, and `turnStarted` may be a stale one.
    public var turnDuration: TimeInterval? {
        guard !isIdle, state == .done || state == .error, let since, let turnStarted, since >= turnStarted else { return nil }
        return since - turnStarted
    }

    public var isMuted: Bool { muted == true }
    /// Whether this attention rise was quiet (see `quietRise`).
    public var isQuietRise: Bool { quietRise == true }
    /// Whether a done turn is still in its settle window (see `settling`).
    public var isSettling: Bool { settling == true }
    /// Whether the agent rests with nothing for the user (see `idle`).
    public var isIdle: Bool { idle == true }

    /// Whether going from `before` to this calls for a notification: attention rose (false to true) into
    /// waiting, done or error, the agent isn't muted, and the rise wasn't quiet. Banners, pushes and the
    /// Mac's notifications all follow this; badges and the Agents panel follow `needsAttention`.
    public func notifiesRise(from before: AgentInfo?) -> Bool {
        needsAttention && before?.needsAttention != true && [.waiting, .done, .error].contains(state) && !isQuietRise
    }

    public var isHookSourced: Bool { source == "hook" }
    public var sinceDate: Date? { since.map { Date(timeIntervalSince1970: $0) } }
    /// The daemon raises `attention` only on real signals (a hook-reported waiting, done or error, or a
    /// bell from a detected agent) and clears it on ack or input. A detected agent that has merely gone
    /// quiet can be "waiting" without it, and doesn't need the user.
    /// A muted agent never needs the user, whatever its attention says. Nor does a settling one: the
    /// daemon keeps `attention` false until the settle window ends, so that check is defence only.
    /// The same goes for an idle one: the daemon never sends `idle` together with `attention`, so that
    /// check is defence only too. Badges, counts, notifications, marks and Resolve all follow from here.
    public var needsAttention: Bool { attention == true && !isMuted && !isSettling && !isIdle }

    /// Waiting without attention: detected as quiet, which may only be a slow reply or a long build.
    public var isQuiet: Bool { state == .waiting && !needsAttention }
}

/// The Antigravity `ask_question` call an agent's `questions` belong to (`AgentInfo.question`, feature
/// `agent.answer`, clothod 0.1.40).
public struct AgentQuestion: Codable, Equatable, Hashable, Sendable {
    /// What `agent.answer` takes as `question`.
    public var id: String
    /// The ways `agent.answer` can answer it, from `"option"`, `"text"` (Write-in) and `"skip"`. Empty
    /// means view-only: the user answers in the terminal. Names this client doesn't know are kept and
    /// ignored (see `AgentAnswerPolicy`).
    public var answer: [String]
    /// How many options the first question has in the picker, uncut: more than `questions[0].options`
    /// holds when that list was capped.
    public var options: Int
    /// How many questions the call has, uncut: more than `questions` holds when that list was capped at 4
    /// (feature `agent.answer.steps`, clothod 0.1.41). Nil from 0.1.40.
    public var count: Int?
    /// The question the picker shows now, read from the pane's screen (feature `agent.answer.steps`,
    /// clothod 0.1.41). A call of one question always has one; a call of several only while the screen
    /// proves which question is up. Nil (or a step whose `answer` is empty) is view-only right now.
    public var step: Step?

    /// One page of the picker: which question of the call it shows and how it can be answered now.
    public struct Step: Codable, Equatable, Hashable, Sendable {
        /// Which question of the call, from 1: the question is `questions[index - 1]` when `index` is at
        /// most `questions.count`. What `agent.answer` takes as `index`.
        public var index: Int
        /// Whether the question is multi-select.
        public var multi: Bool
        /// How many options the question has in the picker, uncut.
        public var options: Int
        /// The ways `agent.answer` can answer this step, from `"option"` (single-select), `"options"`
        /// (multi-select), `"text"` and `"skip"`. Empty means view-only. Names this client doesn't know are
        /// kept and ignored.
        public var answer: [String]

        public init(index: Int, multi: Bool = false, options: Int = 0, answer: [String] = []) {
            self.index = index
            self.multi = multi
            self.options = options
            self.answer = answer
        }

        enum CodingKeys: String, CodingKey {
            case index, multi, options, answer
        }

        /// `index` is required; a missing `multi` is false, `options` 0 and `answer` none.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            index = try c.decode(Int.self, forKey: .index)
            multi = try c.decodeIfPresent(Bool.self, forKey: .multi) ?? false
            options = try c.decodeIfPresent(Int.self, forKey: .options) ?? 0
            answer = try c.decodeIfPresent([String].self, forKey: .answer) ?? []
        }
    }

    public init(id: String, answer: [String] = [], options: Int = 0, count: Int? = nil, step: Step? = nil) {
        self.id = id
        self.answer = answer
        self.options = options
        self.count = count
        self.step = step
    }

    enum CodingKeys: String, CodingKey {
        case id, answer, options, count, step
    }

    /// A missing `answer` is none (view-only), a missing `options` is 0. A missing or malformed `count`
    /// or `step` is nil: the rest of the question still decodes.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        answer = try c.decodeIfPresent([String].self, forKey: .answer) ?? []
        options = try c.decodeIfPresent(Int.self, forKey: .options) ?? 0
        count = try? c.decodeIfPresent(Int.self, forKey: .count)
        step = try? c.decodeIfPresent(Step.self, forKey: .step)
    }
}

/// Semantic classification of a `PermissionRequest` (`agent.questions`, clothod 0.1.37).
public enum PermissionRequestKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// Interactive multiple-choice question (`AskUserQuestion`).
    case question
    /// Plan review approval (`ExitPlanMode` / `EnterPlanMode`).
    case plan
    /// Standard tool approval (`Bash`, `Edit`, `Write`, etc.).
    case permission

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PermissionRequestKind(rawValue: raw) ?? .permission
    }

    /// Backwards-compatible fallback when talking to daemons older than 0.1.37 that omit `req_kind`.
    public static func inferred(fromTool tool: String?) -> PermissionRequestKind {
        switch tool {
        case "AskUserQuestion": return .question
        case "ExitPlanMode", "EnterPlanMode": return .plan
        default: return .permission
        }
    }

    /// Decodes compact push payload `rk` token (`"q"` / `"p"` / `"t"`).
    public static func fromPushCode(_ code: String?) -> PermissionRequestKind? {
        switch code {
        case "q", "question": return .question
        case "p", "plan": return .plan
        case "t", "permission": return .permission
        default: return nil
        }
    }

    /// Compact push payload `rk` token (`"q"` / `"p"` / `"t"`).
    public var pushCode: String {
        switch self {
        case .question: return "q"
        case .plan: return "p"
        case .permission: return "t"
        }
    }
}

/// One selectable option in an `AskQuestion` (`agent.questions`, clothod 0.1.37).
public struct AskQuestionOption: Codable, Equatable, Hashable, Sendable {
    public var label: String
    public var description: String?

    public init(label: String, description: String? = nil) {
        self.label = label
        self.description = description
    }
}

/// One structured question in an `AskUserQuestion` prompt (`agent.questions`, clothod 0.1.37).
public struct AskQuestion: Codable, Equatable, Hashable, Sendable {
    public var question: String
    public var header: String?
    public var multiSelect: Bool
    public var options: [AskQuestionOption]

    enum CodingKeys: String, CodingKey {
        case question, header
        case multiSelect = "multi_select"
        case options
    }

    public init(question: String, header: String? = nil, multiSelect: Bool = false, options: [AskQuestionOption] = []) {
        self.question = question
        self.header = header
        self.multiSelect = multiSelect
        self.options = options
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        header = try c.decodeIfPresent(String.self, forKey: .header)
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        options = try c.decodeIfPresent([AskQuestionOption].self, forKey: .options) ?? []
    }
}

/// Result of `pane.paste` (`pane.paste`, clothod 0.1.37).
public struct PasteResult: Codable, Equatable, Sendable {
    public var bytes: Int
    public var bracketed: Bool

    public init(bytes: Int, bracketed: Bool) {
        self.bytes = bytes
        self.bracketed = bracketed
    }
}

/// Result of `pane.paste_file` (`pane.paste`, clothod 0.1.37).
public struct PasteFileResult: Codable, Equatable, Sendable {
    public var path: String
    public var bytes: Int

    public init(path: String, bytes: Int) {
        self.path = path
        self.bytes = bytes
    }
}

/// A tool call, question, or plan review an agent waits on (an entry of `AgentInfo.requests`).
public struct PermissionRequest: Codable, Equatable, Sendable, Identifiable {
    /// The daemon's id for this request; it only ever names this one.
    public var id: String
    /// "Bash", "Edit", "AskUserQuestion", "ExitPlanMode", …
    public var tool: String
    /// Its key input ("npm test", a file path, a question), or nil.
    public var summary: String?
    /// Semantic kind (`question`, `plan`, or `permission`), falling back to `tool` on older daemons.
    public var reqKind: PermissionRequestKind
    /// Flat option labels for backwards compatibility (`agent.rich`, clothod 0.1.34).
    public var choices: [String]?
    /// Structured questions with options/descriptions/multi-select (`agent.questions`, clothod 0.1.37).
    public var questions: [AskQuestion]

    enum CodingKeys: String, CodingKey {
        case id, tool, summary, choices, questions
        case reqKind = "req_kind"
    }

    public init(id: String, tool: String, summary: String? = nil, choices: [String]? = nil,
                reqKind: PermissionRequestKind? = nil, questions: [AskQuestion] = []) {
        self.id = id
        self.tool = tool
        self.summary = summary
        self.choices = choices
        self.reqKind = reqKind ?? PermissionRequestKind.inferred(fromTool: tool)
        self.questions = questions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        tool = try c.decode(String.self, forKey: .tool)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        choices = try c.decodeIfPresent([String].self, forKey: .choices)
        let decodedKind = try? c.decodeIfPresent(PermissionRequestKind.self, forKey: .reqKind)
        reqKind = decodedKind ?? PermissionRequestKind.inferred(fromTool: tool)
        questions = (try? c.decodeIfPresent([AskQuestion].self, forKey: .questions)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(tool, forKey: .tool)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encode(reqKind, forKey: .reqKind)
        try c.encodeIfPresent(choices, forKey: .choices)
        if !questions.isEmpty {
            try c.encode(questions, forKey: .questions)
        }
    }

    /// Human-readable, tool-aware summary of this request (never "Allow Bash:", "Allow AskUserQuestion:",
    /// "Allow ExitPlanMode:", or double "??").
    public var question: String {
        AgentNotice.formatPermissionAsk(
            tool: tool,
            toolInput: summary,
            reqKind: reqKind,
            questions: questions.isEmpty ? nil : questions,
            choices: choices
        ) ?? AgentNotice.appendQuestionMarkIfNeeded("Allow \(tool)")
    }
}

/// An answer to a permission request (`agent.decide`).
public enum PermissionDecision: String, Codable, Sendable {
    case allow, deny
}

public struct Pane: Codable, Equatable, Sendable, Identifiable {
    public var id: PaneID
    /// The PTY size.
    public var cols: Int
    public var rows: Int
    public var pid: Int32?
    public var command: [String]?
    /// From OSC 0/2; nil if never set.
    public var title: String?
    /// From OSC 7, falling back to the process's cwd; nil if unknown.
    public var cwd: String?
    /// The pane's output length so far.
    public var seq: UInt64
    /// Nil while the process runs.
    public var exited: PaneExit?
    public var agent: AgentInfo?
    /// Set when the daemon brought this pane back after a restart (`restore`); nil for a normal pane, and
    /// once dismissed (`pane.dismiss_restored`, or the user's first typing in it).
    public var restored: PaneRestore?
    /// The git work tree the pane's folder is in (feature `git`); nil outside one.
    public var git: PaneGit?
    /// How far the pane's program says it is (feature `pane.progress`, clothod 0.1.33); nil when it
    /// says nothing. Also nil for a shape this client can't read. It is the pane's, with or without an
    /// agent, and only for drawing.
    public var progress: PaneProgress?
    /// Per-pane notification mode override (`alerts.v2`, clothod 0.1.34); nil inherits workspace/machine.
    public var notifyMode: NotifyMode?
    /// One-shot "Watch until done" flag (`alerts.v2`, clothod 0.1.34); cleared after the next done alert.
    public var watchOnce: Bool?
    /// Unix timestamp until which notifications for this pane are snoozed (`alerts.v2`, clothod 0.1.34).
    public var snoozeUntil: Double?

    public var isWatchOnce: Bool { watchOnce == true }

    public func isSnoozed(at now: Date = Date()) -> Bool {
        snoozeUntil.map { $0 > now.timeIntervalSince1970 } ?? false
    }

    public init(id: PaneID, cols: Int, rows: Int, pid: Int32? = nil, command: [String]? = nil, title: String? = nil,
                cwd: String? = nil, seq: UInt64 = 0, exited: PaneExit? = nil, agent: AgentInfo? = nil, restored: PaneRestore? = nil,
                git: PaneGit? = nil, progress: PaneProgress? = nil, notifyMode: NotifyMode? = nil,
                watchOnce: Bool? = nil, snoozeUntil: Double? = nil) {
        self.id = id
        self.cols = cols
        self.rows = rows
        self.pid = pid
        self.command = command
        self.title = title
        self.cwd = cwd
        self.seq = seq
        self.exited = exited
        self.agent = agent
        self.restored = restored
        self.git = git
        self.progress = progress
        self.notifyMode = notifyMode
        self.watchOnce = watchOnce
        self.snoozeUntil = snoozeUntil
    }

    enum CodingKeys: String, CodingKey {
        case id, cols, rows, pid, command, title, cwd, seq, exited, agent, restored, git, progress
        case notifyMode = "notify_mode"
        case watchOnce = "watch_once"
        case snoozeUntil = "snooze_until"
    }

    /// As the synthesized one, except `progress` and `notifyMode`: a shape this client can't read becomes
    /// nil, and never fails the pane or the `state` it arrives in (a decode error drops the whole event).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(PaneID.self, forKey: .id)
        cols = try c.decode(Int.self, forKey: .cols)
        rows = try c.decode(Int.self, forKey: .rows)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid)
        command = try c.decodeIfPresent([String].self, forKey: .command)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        seq = try c.decode(UInt64.self, forKey: .seq)
        exited = try c.decodeIfPresent(PaneExit.self, forKey: .exited)
        agent = try c.decodeIfPresent(AgentInfo.self, forKey: .agent)
        restored = try c.decodeIfPresent(PaneRestore.self, forKey: .restored)
        git = try c.decodeIfPresent(PaneGit.self, forKey: .git)
        progress = try? c.decodeIfPresent(PaneProgress.self, forKey: .progress)
        notifyMode = try? c.decodeIfPresent(NotifyMode.self, forKey: .notifyMode)
        watchOnce = try c.decodeIfPresent(Bool.self, forKey: .watchOnce)
        snoozeUntil = try c.decodeIfPresent(Double.self, forKey: .snoozeUntil)
    }
}

/// Where a pane is in git: its repo, branch (or detached commit), linked worktree and pull request.
public struct PaneGit: Codable, Equatable, Sendable {
    /// The repo's name, shared by all its worktrees.
    public var repo: String
    /// This worktree's top-level folder.
    public var root: String?
    /// "owner/name" when origin is on GitHub.
    public var remote: String?
    /// Nil when detached; `head` says where.
    public var branch: String?
    /// The short commit; nil for an unborn branch.
    public var head: String?
    /// A linked worktree; nil for the main one.
    public var worktree: Worktree?
    public var pr: PullRequest?
    /// Why `pr` is nil: "none", "pending", "default_branch", "detached", "no_remote", "no_gh", "gh_auth",
    /// "gh_error", "timeout"; others mean unknown.
    public var prReason: String?
    /// How much changed in the work tree (feature `git.changes`, clothod 0.1.32). Nil when nothing is
    /// known: `changesReason` says why. Also nil for a shape this client can't read.
    public var changes: Changes?
    /// Why `changes` is nil: "pending", "no_git", "git_unsupported", "unsafe", "timeout", "too_large",
    /// "partial_clone", "error"; others mean unknown (`GitText.reason`).
    public var changesReason: String?

    /// The counts of a work tree's changes (protocol.md, "Changes"): what isn't committed, and what
    /// the branch's commits changed since it left its base.
    public struct Changes: Codable, Equatable, Sendable {
        /// The work tree against HEAD: staged, unstaged and untracked together.
        public var uncommitted: Count
        /// HEAD against the merge base with the base branch. Nil on the base branch itself, without a
        /// base, or when git failed on this part (`reason`). A fresh worktree has zeros here, not nil.
        public var branch: BranchCount?
        /// Why `branch` is nil although there is a base: "timeout", "too_large", "partial_clone", "error".
        public var reason: String?
        /// Stands for what the list and the diffs would show now (feature `git.changes.token`, clothod
        /// 0.1.33): it moves whenever any of that changes, also when every count stays. Opaque: compare
        /// for equality only. Nil on a daemon without the feature. It is part of `==`; see `counts`.
        public var token: String?

        /// Files and lines. The lines are nil when they weren't counted; `files` is still right.
        public struct Count: Codable, Equatable, Sendable {
            public var files: Int
            public var added: Int?
            public var removed: Int?

            public init(files: Int, added: Int? = nil, removed: Int? = nil) {
                self.files = files
                self.added = added
                self.removed = removed
            }
        }

        public struct BranchCount: Codable, Equatable, Sendable {
            /// The base's name to show ("origin/main").
            public var base: String
            /// Commits on HEAD since it left the base.
            public var commits: Int
            public var files: Int
            public var added: Int?
            public var removed: Int?

            public init(base: String, commits: Int, files: Int, added: Int? = nil, removed: Int? = nil) {
                self.base = base
                self.commits = commits
                self.files = files
                self.added = added
                self.removed = removed
            }
        }

        public init(uncommitted: Count, branch: BranchCount? = nil, reason: String? = nil, token: String? = nil) {
            self.uncommitted = uncommitted
            self.branch = branch
            self.reason = reason
            self.token = token
        }

        /// The same without the token: what is drawn. For callers that compare or cache what they
        /// show, so an edit that leaves every count as it was doesn't read as a change to redraw.
        public var counts: Changes {
            var copy = self
            copy.token = nil
            return copy
        }

        /// Both groups added up (a file changed in both counts twice). The lines are nil when either
        /// group's weren't counted.
        public var total: (files: Int, added: Int?, removed: Int?) {
            var files = uncommitted.files
            var lines: (added: Int, removed: Int)?
            if let added = uncommitted.added, let removed = uncommitted.removed { lines = (added, removed) }
            if let branch {
                files += branch.files
                if let counted = lines, let added = branch.added, let removed = branch.removed {
                    lines = (counted.added + added, counted.removed + removed)
                } else {
                    lines = nil
                }
            }
            return (files, lines?.added, lines?.removed)
        }

        /// Nothing changed in either group.
        public var isEmpty: Bool { uncommitted.files == 0 && (branch?.files ?? 0) == 0 }
    }

    public struct Worktree: Codable, Equatable, Sendable {
        /// Its dir name under .git/worktrees.
        public var name: String
        /// Its root, relative to the main worktree's (absolute when that can't be said).
        public var path: String?

        public init(name: String, path: String? = nil) {
            self.name = name
            self.path = path
        }
    }

    enum CodingKeys: String, CodingKey {
        case repo, root, remote, branch, head, worktree, pr
        case prReason = "pr_reason"
        case changes
        case changesReason = "changes_reason"
    }

    /// As the synthesized one, except `changes`: a shape this client can't read becomes nil, and never
    /// fails the pane or the state it arrives in.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repo = try c.decode(String.self, forKey: .repo)
        root = try c.decodeIfPresent(String.self, forKey: .root)
        remote = try c.decodeIfPresent(String.self, forKey: .remote)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        head = try c.decodeIfPresent(String.self, forKey: .head)
        worktree = try c.decodeIfPresent(Worktree.self, forKey: .worktree)
        pr = try c.decodeIfPresent(PullRequest.self, forKey: .pr)
        prReason = try c.decodeIfPresent(String.self, forKey: .prReason)
        changes = try? c.decodeIfPresent(Changes.self, forKey: .changes)
        changesReason = try? c.decodeIfPresent(String.self, forKey: .changesReason)
    }

    public struct PullRequest: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case open, draft, merged, closed }
        public var number: Int
        /// Unknown states read as nil, so a newer daemon's don't break decoding. "draft" wins over open.
        public var state: State?
        public var url: String?
        /// One line, at most 120 characters.
        public var title: String?

        public init(number: Int, state: State?, url: String? = nil, title: String? = nil) {
            self.number = number
            self.state = state
            self.url = url
            self.title = title
        }

        enum CodingKeys: String, CodingKey { case number, state, url, title }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(number, forKey: .number)
            try c.encodeIfPresent(state?.rawValue, forKey: .state)
            try c.encodeIfPresent(url, forKey: .url)
            try c.encodeIfPresent(title, forKey: .title)
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            number = try c.decode(Int.self, forKey: .number)
            state = (try? c.decodeIfPresent(String.self, forKey: .state)).flatMap { State(rawValue: $0) }
            url = try c.decodeIfPresent(String.self, forKey: .url)
            title = try c.decodeIfPresent(String.self, forKey: .title)
        }
    }

    public init(repo: String, root: String? = nil, remote: String? = nil, branch: String?, head: String? = nil,
                worktree: Worktree? = nil, pr: PullRequest? = nil, prReason: String? = nil,
                changes: Changes? = nil, changesReason: String? = nil) {
        self.repo = repo
        self.root = root
        self.remote = remote
        self.branch = branch
        self.head = head
        self.worktree = worktree
        self.pr = pr
        self.prReason = prReason
        self.changes = changes
        self.changesReason = changesReason
    }

    /// The branch, or the detached commit ("@a1b2c3d").
    public var place: String { branch ?? head.map { "@\($0)" } ?? "detached" }

    /// Compact, for a tab or a sidebar row: "main · #42".
    public var short: String { [place, pr.map { "#\($0.number)" }].compactMap { $0 }.joined(separator: " · ") }

    /// For the pane's status strip, without the PR (shown on its own): "clotho · main · fix-login".
    public var summary: String { [repo, place, worktree?.name].compactMap { $0 }.joined(separator: " · ") }

    /// What ⌘P matches and shows as a subtitle: branch, worktree and PR number ("#42").
    public var searchText: String { [place, worktree?.name, pr.map { "#\($0.number)" }].compactMap { $0 }.joined(separator: " ") }
}

/// How a pane came back after a restart: a fresh shell in its folder, and the agent conversation the
/// daemon resumed in it, if any (`claude --resume <id>` or `codex resume <id>`). `continued` (clothod
/// 0.1.25) means it had no session id to name and continued the folder's latest conversation instead.
public struct PaneRestore: Codable, Equatable, Sendable {
    /// When it was restored, unix seconds.
    public var at: Double
    /// "claude" or "codex" when a conversation was resumed.
    public var agent: String?
    public var session: String?
    /// Continued the latest conversation in the folder rather than a named session.
    public var continued: Bool

    public init(at: Double, agent: String? = nil, session: String? = nil, continued: Bool = false) {
        self.at = at
        self.agent = agent
        self.session = session
        self.continued = continued
    }

    private enum CodingKeys: String, CodingKey { case at, agent, session, continued }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(Double.self, forKey: .at)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        session = try c.decodeIfPresent(String.self, forKey: .session)
        continued = try c.decodeIfPresent(Bool.self, forKey: .continued) ?? false
    }

    /// "Restored after restart", plus "· resumed Claude session" when one was; "Continued the latest
    /// conversation in this folder" when the daemon continued one without a session to name.
    public var note: String {
        let names = ["claude": "Claude", "codex": "Codex", "antigravity": "Antigravity"]
        if continued { return "Continued the latest conversation in this folder" }
        guard let agent else { return "Restored after restart" }
        return "Restored after restart · resumed \(names[agent] ?? agent) session"
    }
}

public extension Pane {
    /// The title as people should see it. Claude Code (and others) prefix their terminal title with a
    /// status glyph, "✳ Fixing tests" or a spinner frame, which is noise in a list; only that leading
    /// symbol and its space are dropped. A bare "Claude Code" says less than the folder, so that shows
    /// the cwd's name instead.
    var displayTitle: String? { Self.displayTitle(title, cwd: cwd) }

    static func displayTitle(_ title: String?, cwd: String?) -> String? {
        guard var text = title?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        // Nothing but a glyph is no title at all.
        if text.unicodeScalars.count == 1, isStatusGlyph(text.unicodeScalars.first!) { return nil }
        if let first = text.unicodeScalars.first, isStatusGlyph(first) {
            let rest = text.unicodeScalars.dropFirst()
            if let next = rest.first, next.properties.isWhitespace {
                text = String(String.UnicodeScalarView(rest)).trimmingCharacters(in: .whitespaces)
            }
        }
        if text.isEmpty { return nil }
        if text == "Claude Code", let cwd, !cwd.isEmpty, cwd != "/" { return (cwd as NSString).lastPathComponent }
        return text
    }

    /// A single symbol a program puts before its title: Claude Code's ✳ ✶ ✻ ✽ ✢, braille spinners, · and *,
    /// and other symbol characters. Never a letter, digit or ordinary punctuation like "(" or "#".
    private static func isStatusGlyph(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2800...0x28FF: return true                  // braille (spinners)
        case 0x2700...0x27BF, 0x2600...0x26FF: return true  // dingbats, misc symbols (✳ ✶ ✻ ✽ ✢, ★)
        case 0x25A0...0x25FF: return true                   // geometric shapes (● ◐ ▶)
        default: break
        }
        if "·*•".unicodeScalars.contains(scalar) { return true }
        switch scalar.properties.generalCategory {
        case .otherSymbol, .mathSymbol: return scalar.value > 0x7F
        default: return false
        }
    }
}

public struct Tab: Codable, Equatable, Sendable, Identifiable {
    public var id: TabID
    /// Nil means "show the active pane's title".
    public var title: String?
    public var activePane: PaneID
    public var layout: Layout

    enum CodingKeys: String, CodingKey { case id, title, activePane = "active_pane", layout }

    public init(id: TabID, title: String? = nil, activePane: PaneID, layout: Layout) {
        self.id = id
        self.title = title
        self.activePane = activePane
        self.layout = layout
    }
}

public struct Workspace: Codable, Equatable, Sendable, Identifiable {
    public var id: WorkspaceID
    public var name: String
    public var tabs: [Tab]
    /// The last-focused tab, which focusing the workspace returns to.
    public var activeTab: TabID?
    /// Per-workspace notification mode override (`alerts.v2`, clothod 0.1.34); nil inherits machine default.
    public var notifyMode: NotifyMode?
    /// One-shot "Watch until done" flag (`alerts.v2`, clothod 0.1.34).
    public var watchOnce: Bool?
    /// Unix timestamp until which notifications for this workspace are snoozed (`alerts.v2`, clothod 0.1.34).
    public var snoozeUntil: Double?

    public var isWatchOnce: Bool { watchOnce == true }

    public func isSnoozed(at now: Date = Date()) -> Bool {
        snoozeUntil.map { $0 > now.timeIntervalSince1970 } ?? false
    }

    enum CodingKeys: String, CodingKey {
        case id, name, tabs, activeTab = "active_tab"
        case notifyMode = "notify_mode"
        case watchOnce = "watch_once"
        case snoozeUntil = "snooze_until"
    }

    public init(id: WorkspaceID, name: String, tabs: [Tab], activeTab: TabID? = nil,
                notifyMode: NotifyMode? = nil, watchOnce: Bool? = nil, snoozeUntil: Double? = nil) {
        self.id = id
        self.name = name
        self.tabs = tabs
        self.activeTab = activeTab
        self.notifyMode = notifyMode
        self.watchOnce = watchOnce
        self.snoozeUntil = snoozeUntil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(WorkspaceID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        tabs = try c.decode([Tab].self, forKey: .tabs)
        activeTab = try c.decodeIfPresent(TabID.self, forKey: .activeTab)
        notifyMode = try? c.decodeIfPresent(NotifyMode.self, forKey: .notifyMode)
        watchOnce = try c.decodeIfPresent(Bool.self, forKey: .watchOnce)
        snoozeUntil = try c.decodeIfPresent(Double.self, forKey: .snoozeUntil)
    }
}

/// Shared by all clients: the daemon's notion of where the user is.
public struct Focus: Codable, Equatable, Sendable {
    public var workspace: WorkspaceID?
    public var tab: TabID?
    public var pane: PaneID?

    public init(workspace: WorkspaceID? = nil, tab: TabID? = nil, pane: PaneID? = nil) {
        self.workspace = workspace
        self.tab = tab
        self.pane = pane
    }
}

/// The body of `state.get` and the `state` event.
public struct ModelState: Codable, Equatable, Sendable {
    /// Goes up by one with every model change.
    public var rev: UInt64
    public var focus: Focus
    public var workspaces: [Workspace]
    public var panes: [Pane]

    public init(rev: UInt64 = 0, focus: Focus = Focus(), workspaces: [Workspace] = [], panes: [Pane] = []) {
        self.rev = rev
        self.focus = focus
        self.workspaces = workspaces
        self.panes = panes
    }

    public func workspace(_ id: WorkspaceID?) -> Workspace? { workspaces.first { $0.id == id } }
    public func pane(_ id: PaneID?) -> Pane? { panes.first { $0.id == id } }

    public func tab(_ id: TabID?) -> Tab? {
        for workspace in workspaces {
            if let tab = workspace.tabs.first(where: { $0.id == id }) { return tab }
        }
        return nil
    }

    /// The workspace and tab whose layout holds `pane`.
    public func location(of pane: PaneID) -> (workspace: Workspace, tab: Tab)? {
        for workspace in workspaces {
            if let tab = workspace.tabs.first(where: { $0.layout.contains(pane) }) { return (workspace, tab) }
        }
        return nil
    }

    public func workspace(containing tab: TabID) -> Workspace? {
        workspaces.first { $0.tabs.contains { $0.id == tab } }
    }
}

// MARK: - Phase 2 Protocol Models (clothod 0.1.35)

/// One tool invocation recorded inside a structured agent turn (`agent.turns`, clothod 0.1.35).
public struct AgentTurnTool: Codable, Equatable, Sendable {
    public var name: String
    public var input: String?
    public var ok: Bool
    public var ms: UInt64?

    public init(name: String, input: String? = nil, ok: Bool = true, ms: UInt64? = nil) {
        self.name = name
        self.input = input
        self.ok = ok
        self.ms = ms
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        input = try c.decodeIfPresent(String.self, forKey: .input)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        ms = try c.decodeIfPresent(UInt64.self, forKey: .ms)
    }
}

/// Net git diff produced during a single turn (`agent.turns`, clothod 0.1.35).
public struct TurnDiffDelta: Codable, Equatable, Sendable {
    public var files: Int
    public var added: Int
    public var removed: Int
    public var paths: [String]

    public var isEmpty: Bool { files == 0 && added == 0 && removed == 0 && paths.isEmpty }

    /// Compact badge text, e.g. `"+128 −32 · 6f"` or `"3f"`.
    public var compactText: String? {
        guard !isEmpty else { return nil }
        let lines = ChangeCountText.lines(added: added, removed: removed)
        let filesPart = files > 0 ? "\(files)f" : nil
        return [lines, filesPart].compactMap { $0 }.joined(separator: " · ")
    }

    public init(files: Int, added: Int, removed: Int, paths: [String] = []) {
        self.files = files
        self.added = added
        self.removed = removed
        self.paths = paths
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        files = try c.decodeIfPresent(Int.self, forKey: .files) ?? 0
        added = try c.decodeIfPresent(Int.self, forKey: .added) ?? 0
        removed = try c.decodeIfPresent(Int.self, forKey: .removed) ?? 0
        paths = try c.decodeIfPresent([String].self, forKey: .paths) ?? []
    }
}

/// One structured turn in an agent's bounded timeline (`agent.turns` / `agent.turn`, clothod 0.1.35).
public struct AgentTurn: Codable, Equatable, Sendable, Identifiable {
    public var id: UInt64 { turnId }
    public var turnId: UInt64
    public var session: String?
    public var prompt: String?
    public var startedAt: Double
    public var endedAt: Double?
    public var state: String
    public var tier: AlertTier
    public var summary: String?
    public var fullReply: String?
    /// Set on lightweight `agent.turn` events when `full_reply` was omitted on the wire but is
    /// available via `agent.turns`.
    public var hasFullReply: Bool?
    public var tools: [AgentTurnTool]
    public var diffDelta: TurnDiffDelta?

    enum CodingKeys: String, CodingKey {
        case turnId = "turn_id"
        case session, prompt
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case state, tier, summary
        case fullReply = "full_reply"
        case hasFullReply = "has_full_reply"
        case tools
        case diffDelta = "diff_delta"
    }

    public var startedDate: Date { Date(timeIntervalSince1970: startedAt) }
    public var endedDate: Date? { endedAt.map { Date(timeIntervalSince1970: $0) } }
    public var duration: TimeInterval? {
        guard let endedAt, endedAt >= startedAt else { return nil }
        return endedAt - startedAt
    }
    public var failedToolCount: Int { tools.filter { !$0.ok }.count }
    public var needsFullReplyFetch: Bool { hasFullReply == true && fullReply == nil }

    public init(turnId: UInt64, session: String? = nil, prompt: String? = nil, startedAt: Double,
                endedAt: Double? = nil, state: String, tier: AlertTier = .passive, summary: String? = nil,
                fullReply: String? = nil, hasFullReply: Bool? = nil, tools: [AgentTurnTool] = [],
                diffDelta: TurnDiffDelta? = nil) {
        self.turnId = turnId
        self.session = session
        self.prompt = prompt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.state = state
        self.tier = tier
        self.summary = summary
        self.fullReply = fullReply
        self.hasFullReply = hasFullReply
        self.tools = tools
        self.diffDelta = diffDelta
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        turnId = try c.decode(UInt64.self, forKey: .turnId)
        session = try c.decodeIfPresent(String.self, forKey: .session)
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        startedAt = try c.decode(Double.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Double.self, forKey: .endedAt)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "running"
        tier = (try? c.decodeIfPresent(AlertTier.self, forKey: .tier)) ?? .passive
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        fullReply = try c.decodeIfPresent(String.self, forKey: .fullReply)
        hasFullReply = try c.decodeIfPresent(Bool.self, forKey: .hasFullReply)
        tools = try c.decodeIfPresent([AgentTurnTool].self, forKey: .tools) ?? []
        diffDelta = try c.decodeIfPresent(TurnDiffDelta.self, forKey: .diffDelta)
    }
}

/// Reply of `agent.turns` (`agent.turns`, clothod 0.1.35).
public struct AgentTurnsResult: Codable, Equatable, Sendable {
    public var pane: PaneID
    public var turns: [AgentTurn]
    public var max: Int
    public var active: AgentTurn?

    public init(pane: PaneID, turns: [AgentTurn], max: Int = 50, active: AgentTurn? = nil) {
        self.pane = pane
        self.turns = turns
        self.max = max
        self.active = active
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pane = try c.decode(PaneID.self, forKey: .pane)
        turns = try c.decodeIfPresent([AgentTurn].self, forKey: .turns) ?? []
        max = try c.decodeIfPresent(Int.self, forKey: .max) ?? 50
        active = try c.decodeIfPresent(AgentTurn.self, forKey: .active)
    }
}

/// One completed shell command recorded via OSC 133 (`pane.commands`, clothod 0.1.35).
public struct CommandMark: Codable, Equatable, Sendable, Identifiable {
    public var id: UInt64 { index }
    public var index: UInt64
    public var command: String?
    public var startedAt: Double
    public var endedAt: Double?
    public var exitCode: Int?
    public var rowStart: UInt64
    public var rowEnd: UInt64

    enum CodingKeys: String, CodingKey {
        case index, command
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case exitCode = "exit_code"
        case rowStart = "row_start"
        case rowEnd = "row_end"
    }

    public var duration: TimeInterval? {
        guard let endedAt, endedAt >= startedAt else { return nil }
        return endedAt - startedAt
    }
    public var succeeded: Bool? { exitCode.map { $0 == 0 } }

    public init(index: UInt64, command: String? = nil, startedAt: Double, endedAt: Double? = nil,
                exitCode: Int? = nil, rowStart: UInt64 = 0, rowEnd: UInt64 = 0) {
        self.index = index
        self.command = command
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.exitCode = exitCode
        self.rowStart = rowStart
        self.rowEnd = rowEnd
    }
}

/// Reply of `pane.commands` (`pane.commands`, clothod 0.1.35).
public struct PaneCommandsResult: Codable, Equatable, Sendable {
    public var pane: PaneID
    public var commands: [CommandMark]
    public var max: Int

    public init(pane: PaneID, commands: [CommandMark], max: Int = 500) {
        self.pane = pane
        self.commands = commands
        self.max = max
    }
}

/// Plain-text output of one OSC 133 command (`pane.command_output`, clothod 0.1.35).
public struct CommandOutput: Codable, Equatable, Sendable {
    public var pane: PaneID
    public var index: UInt64
    public var command: String?
    public var exitCode: Int?
    public var output: String
    public var truncated: Bool
    public var evicted: Bool

    enum CodingKeys: String, CodingKey {
        case pane, index, command
        case exitCode = "exit_code"
        case output, truncated, evicted
    }

    public init(pane: PaneID, index: UInt64, command: String? = nil, exitCode: Int? = nil,
                output: String, truncated: Bool = false, evicted: Bool = false) {
        self.pane = pane
        self.index = index
        self.command = command
        self.exitCode = exitCode
        self.output = output
        self.truncated = truncated
        self.evicted = evicted
    }
}

/// One commit entry from `git.commits` (`git.v2`, clothod 0.1.35).
public struct GitCommit: Codable, Equatable, Sendable, Identifiable {
    public var id: String { sha }
    public var sha: String
    public var shortSha: String
    public var subject: String
    public var author: String
    public var authoredAt: Int64

    enum CodingKeys: String, CodingKey {
        case sha
        case shortSha = "short_sha"
        case subject, author
        case authoredAt = "authored_at"
    }

    public var authoredDate: Date { Date(timeIntervalSince1970: TimeInterval(authoredAt)) }

    public init(sha: String, shortSha: String, subject: String, author: String, authoredAt: Int64) {
        self.sha = sha
        self.shortSha = shortSha
        self.subject = subject
        self.author = author
        self.authoredAt = authoredAt
    }
}

/// Reply of `git.commits` (`git.v2`, clothod 0.1.35).
public struct GitCommitsResult: Codable, Equatable, Sendable {
    public var root: String?
    public var branch: String?
    public var head: String?
    public var base: String?
    public var mergeBase: String?
    public var branchOnly: Bool
    public var commits: [GitCommit]
    public var truncated: Bool

    enum CodingKeys: String, CodingKey {
        case root, branch, head, base
        case mergeBase = "merge_base"
        case branchOnly = "branch_only"
        case commits, truncated
    }

    public init(root: String? = nil, branch: String? = nil, head: String? = nil, base: String? = nil,
                mergeBase: String? = nil, branchOnly: Bool = false, commits: [GitCommit] = [],
                truncated: Bool = false) {
        self.root = root
        self.branch = branch
        self.head = head
        self.base = base
        self.mergeBase = mergeBase
        self.branchOnly = branchOnly
        self.commits = commits
        self.truncated = truncated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        root = try c.decodeIfPresent(String.self, forKey: .root)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        head = try c.decodeIfPresent(String.self, forKey: .head)
        base = try c.decodeIfPresent(String.self, forKey: .base)
        mergeBase = try c.decodeIfPresent(String.self, forKey: .mergeBase)
        branchOnly = try c.decodeIfPresent(Bool.self, forKey: .branchOnly) ?? false
        commits = try c.decodeIfPresent([GitCommit].self, forKey: .commits) ?? []
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

/// One git worktree entry from `worktree.list` (`git.v2`, clothod 0.1.35).
public struct WorktreeInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: String { path }
    public var path: String
    public var head: String?
    public var branch: String?
    public var detached: Bool
    public var bare: Bool
    public var locked: Bool
    public var prunable: Bool
    public var isMain: Bool

    enum CodingKeys: String, CodingKey {
        case path, head, branch, detached, bare, locked, prunable
        case isMain = "is_main"
    }

    public init(path: String, head: String? = nil, branch: String? = nil, detached: Bool = false,
                bare: Bool = false, locked: Bool = false, prunable: Bool = false, isMain: Bool = false) {
        self.path = path
        self.head = head
        self.branch = branch
        self.detached = detached
        self.bare = bare
        self.locked = locked
        self.prunable = prunable
        self.isMain = isMain
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        head = try c.decodeIfPresent(String.self, forKey: .head)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        detached = try c.decodeIfPresent(Bool.self, forKey: .detached) ?? false
        bare = try c.decodeIfPresent(Bool.self, forKey: .bare) ?? false
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        prunable = try c.decodeIfPresent(Bool.self, forKey: .prunable) ?? false
        isMain = try c.decodeIfPresent(Bool.self, forKey: .isMain) ?? false
    }
}

/// Result of `worktree.remove` (`git.v2`, clothod 0.1.35).
public struct WorktreeRemoveResult: Codable, Equatable, Sendable {
    public var removed: Bool
    public var path: String
    public var branch: String?

    public init(removed: Bool = true, path: String, branch: String? = nil) {
        self.removed = removed
        self.path = path
        self.branch = branch
    }
}
