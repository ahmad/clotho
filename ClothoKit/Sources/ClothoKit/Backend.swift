import Foundation

// The interface the UI talks to. Method and event names follow docs/protocol.md one to one, so the
// clothod client (M5) and FakeBackend are interchangeable behind it.

/// Spawn options shared by every command that creates a pane. Nil fields take the daemon's defaults.
public struct SpawnOptions: Codable, Equatable, Sendable {
    public var command: [String]?
    public var cwd: String?
    public var env: [String: String]?
    public var cols: Int?
    public var rows: Int?

    public init(command: [String]? = nil, cwd: String? = nil, env: [String: String]? = nil, cols: Int? = nil, rows: Int? = nil) {
        self.command = command
        self.cwd = cwd
        self.env = env
        self.cols = cols
        self.rows = rows
    }
}

public struct Size: Codable, Equatable, Sendable {
    public var cols: Int
    public var rows: Int

    public init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }
}

/// The `hello` reply.
public struct Hello: Codable, Equatable, Sendable {
    public struct Machine: Codable, Equatable, Sendable {
        public var hostname: String
        public var os: String
        public var arch: String
        /// The expanded home directory (clothod 0.1.3+), for file browser breadcrumbs.
        public var home: String?

        public init(hostname: String, os: String, arch: String, home: String? = nil) {
            self.hostname = hostname
            self.os = os
            self.arch = arch
            self.home = home
        }
    }

    public var `protocol`: Int
    /// The range of protocol versions the daemon accepts.
    public var protocolMin: Int?
    public var protocolMax: Int?
    public var daemon: String
    public var version: String
    /// The PTY holder's lifetime. When it changes, every cached seq and pane state is invalid.
    public var instance: String
    public var pid: Int32?
    public var machine: Machine?
    /// Optional methods and behaviors the daemon announces (`features`; none when absent). Names this
    /// client doesn't know are kept in `featureNames` and otherwise ignored.
    public var featureNames: [String]?
    public var features: Set<Feature> { Set((featureNames ?? []).compactMap(Feature.init(rawValue:))) }

    public enum Feature: String, Sendable {
        /// `pane.keys`: text and named keys, encoded for the pane's current modes.
        case paneKeys = "pane.keys"
        case agents
        case agentReportPid = "agent.report.pid"
        case ping
        case splitSetRatio = "split.set_ratio"
        /// Push alerts to phones through a relay (docs/push.md).
        case push
        /// `push.activity` / `push.activity_end`: Live Activity updates through the relay (docs/push.md, "Live Activities").
        case pushActivity = "push.activity"
        /// File access: `fs.*` and FILE_DATA streams (protocol.md, "Files").
        case fs
        /// `pane.clipboard` events: OSC 52 copies from a pane's application.
        case paneClipboard = "pane.clipboard"
        /// `agent.mute`: the user mutes an agent until unmuted or its session ends.
        case agentMute = "agent.mute"
        /// `pane.search`: search a pane's scrollback on the daemon (0.1.11).
        case paneSearch = "pane.search"
        /// `agent.history`: an agent's recorded transitions and messages (0.1.11).
        case agentHistory = "agent.history"
        /// `agent.decide` and the agent's `requests`: answer Claude's permission requests (0.1.13).
        case agentDecide = "agent.decide"
        /// `settings.get` / `settings.set` and `settings` events (clothod 0.1.7).
        case settings
        /// Fewer, clearer alerts (clothod 0.1.31): agents' `needs_user` and `settling`, `client.active`,
        /// and the `notification_rewrite_health` setting.
        case alerts
        /// `service.status` / `install` / `uninstall` and `service` events: start clothod at login (0.1.7).
        case service
        /// `client.colors`: the client's terminal colours, which the daemon reports to apps that ask (OSC
        /// 10/11/12, OSC 4, mode 2031), so they draw for a light or dark background as shown (0.1.20).
        case clientColors = "client.colors"
        /// Panes come back after a restart, marked `restored`; `pane.dismiss_restored` clears the mark (0.1.21).
        case restore
        /// `workspace.move` and `tab.move`: reorder workspaces, reorder or move tabs (0.1.22).
        case move
        /// Panes carry `git`: repo, branch, worktree and pull request (0.1.23).
        case git
        /// `pane.move` and `tab.join`: a pane, or a whole tab, into a split beside another pane (0.1.26).
        case paneMove = "pane.move"
        /// `pane.focus`: the pane takes the viewport of the client that focused it most recently; typing
        /// no longer picks the size (0.1.28).
        case paneFocus = "pane.focus"
        /// Agents carry `summary` (Haiku's one-line rewrite of their message, plain text) and
        /// `summary_pending`; the `notification_rewrite` setting turns the rewrite off (0.1.29).
        case summary
        /// A pane's `git` carries `changes` and `changes_reason`, and `git.changes` / `git.diff` list
        /// the changed files and give one file's diff (0.1.32).
        case gitChanges = "git.changes"
        /// `tab.create` and `workspace.create` take `worktree`: a new git worktree on a new branch,
        /// with the new Tab in it (0.1.32).
        case worktree
        /// `peek.subscribe` / `peek.unsubscribe` and `peek` events: the last lines of panes' screens as
        /// plain text, without subscribing to the panes (0.1.32).
        case peek
        /// More agent kinds: `opencode`, `gemini`, `copilot`, `aider`, `amp`, `cursor`, and any name a
        /// reporter gave (`clothod report --kind deploy`); show an unknown one by its name (0.1.33).
        case agentKinds = "agent.kinds"
        /// Agents with `source: "osc"`: a program in the pane sent a terminal notification or status
        /// sequence (OSC 9, 99, 777, 7501). Their text is plain, and an ack may remove them (0.1.33).
        case agentOsc = "agent.osc"
        /// A pane's `progress`, from OSC 9;4 and OSC 7501 (0.1.33).
        case paneProgress = "pane.progress"
        /// `changes.token` in a pane's `git` and `token` in the `git.changes` reply: it moves whenever
        /// the list or a diff would differ, so a client reloads on a difference and doesn't poll (0.1.33).
        case gitChangesToken = "git.changes.token"
        /// Structured client presence (`client.presence` with `focused`/`present`/`away`, 0.1.34).
        case presence
        /// Tiered alerts, `notify.set` policies, `agent.resolved`, `push.log`, `min_turn_secs`,
        /// `clear_enabled`, and `done_push` (0.1.34).
        case alertsV2 = "alerts.v2"
        /// Rich agent metadata such as `choices` on `AgentInfo` and `PermissionRequest` (0.1.34).
        case agentRich = "agent.rich"
        /// Daemon-managed hook inspection & installation (`hooks.status`, `hooks.install`, `hooks.uninstall`,
        /// and `hooks` events, 0.1.34).
        case hooks
        /// Structured per-pane turn timeline (`agent.turns` RPC, `agent.turn` event, `PostToolUseFailure`,
        /// stall detection, and `stall_timeout_secs`, 0.1.35).
        case agentTurns = "agent.turns"
        /// Opt-in OSC 133 shell command marks & output (`pane.commands`, `pane.command_output`, 0.1.35).
        case paneCommands = "pane.commands"
        /// Read-only commit log and worktree lifecycle (`git.commits`, `worktree.list`, `worktree.remove`, 0.1.35).
        case gitV2 = "git.v2"
        /// Machine-wide bounded scrollback search (`pane.search_all`, 0.1.35).
        case searchAll = "search.all"
        /// Opt-in lightweight `focus.changed` / `layout.delta` events and decoupled per-client focus
        /// (`focus {client_only: true}`, 0.1.36).
        case syncDelta = "sync.delta"
        /// Privacy-safe daemon telemetry RPC (`daemon.health`, 0.1.36).
        case daemonHealth = "daemon.health"
        /// Optional zstd-compressed `SNAPSHOT_ZSTD` (type 6) frames (0.1.36). Advertised by `ClothodBackend`
        /// backed by the offline pure-C `ClothoZstd` target (`<= 16 MiB` bounded streaming decompression).
        case snapshotZstd = "snapshot.zstd"
        /// Structured `AskUserQuestion` `questions`, `req_kind` (`question`/`plan`/`permission`),
        /// `agent.decide` `answers`, boilerplate suppression, and encrypted push `rk`/`qs` (0.1.37).
        case agentQuestions = "agent.questions"
        /// Async chunked `pane.paste` and hardened one-shot `pane.paste_file` (0.1.37).
        case panePaste = "pane.paste"
        /// An Antigravity agent's `questions` and `question`, `agent.answer` to answer its question
        /// picker, and `pane.keys` refusing `text` with `question_pending` while it asks (0.1.40).
        case agentAnswer = "agent.answer"
        /// A call with several questions, and a multi-select question, answered one question at a time:
        /// the agent's `question.count` and `question.step`, and `agent.answer`'s `index` and `options`
        /// (0.1.41).
        case agentAnswerSteps = "agent.answer.steps"
    }

    /// The daemon's executable. After an upgrade it can differ from the holder's.
    public var exe: String?
    /// The daemon's install id (`<version>-<hash>`).
    public var build: String?
    public var holder: Holder?
    /// A legacy holder that can't be upgraded in place: finishing an update means restarting the machine's
    /// sessions (`shutdown` + `start`, which ends their shells), only ever with the user's OK.
    public var holderOutdated: Bool?

    public struct Holder: Codable, Equatable, Sendable {
        public var pid: Int32?
        public var version: String?
        public var `protocol`: Int?
        public var exe: String?
        public var build: String?
        public var canUpgrade: Bool?
        public var outdated: Bool?
        /// The macOS launchd namespace the holder (and so every shell) runs in: "Aqua", "Background",
        /// "none", or nil (not macOS, or an older holder). See `Hello.shellsLackSystemServices`.
        public var namespace: String?

        enum CodingKeys: String, CodingKey {
            case pid, version, `protocol`, exe, build, canUpgrade = "can_upgrade", outdated, namespace
        }
    }

    /// The daemon's own launchd namespace (macOS; nil elsewhere or on older daemons).
    public var namespace: String?

    /// Whether this machine's shells run outside the user's login session (a holder namespace other than
    /// "Aqua"), where they can lose DNS, the keychain and user lookups. Restarting the machine's sessions
    /// fixes it; the layout and agents come back (restore).
    public var shellsLackSystemServices: Bool {
        guard let namespace = holder?.namespace else { return false }
        return namespace != "Aqua"
    }

    enum CodingKeys: String, CodingKey {
        case `protocol`, protocolMin = "protocol_min", protocolMax = "protocol_max", daemon, version, instance, pid, machine, exe, holder
        case build, holderOutdated = "holder_outdated", namespace
        case featureNames = "features"
    }

    public init(protocol: Int, protocolMin: Int? = nil, protocolMax: Int? = nil, daemon: String, version: String, instance: String, pid: Int32? = nil, machine: Machine? = nil) {
        self.protocol = `protocol`
        self.protocolMin = protocolMin
        self.protocolMax = protocolMax
        self.daemon = daemon
        self.version = version
        self.instance = instance
        self.pid = pid
        self.machine = machine
    }
}

/// The `worktree` option of `tab.create` and `workspace.create` (protocol.md, "Worktree Tabs"): a new
/// git worktree on a new branch, beside the repository the spawn's `cwd` is in.
public struct WorktreeRequest: Codable, Equatable, Sendable {
    /// The new branch: 1 to 100 letters, digits, '.', '_', '-' or '/', and a valid branch name.
    public var name: String
    /// Where the branch starts (a branch, tag or commit). Nil: the HEAD of the work tree `cwd` is in.
    public var base: String?

    public init(name: String, base: String? = nil) {
        self.name = name
        self.base = base
    }
}

/// The worktree a create made: its folder, its branch, and the short sha the branch starts at.
public struct CreatedWorktree: Codable, Equatable, Sendable {
    public var path: String
    public var branch: String
    public var head: String?

    public init(path: String, branch: String, head: String? = nil) {
        self.path = path
        self.branch = branch
        self.head = head
    }
}

public struct CreatedWorkspace: Codable, Equatable, Sendable {
    public var workspace: WorkspaceID
    public var tab: TabID
    public var pane: PaneID
    /// The worktree made for it, when one was asked for.
    public var worktree: CreatedWorktree?

    public init(workspace: WorkspaceID, tab: TabID, pane: PaneID, worktree: CreatedWorktree? = nil) {
        self.workspace = workspace
        self.tab = tab
        self.pane = pane
        self.worktree = worktree
    }
}

public struct CreatedTab: Codable, Equatable, Sendable {
    public var tab: TabID
    public var pane: PaneID
    /// The worktree made for it, when one was asked for.
    public var worktree: CreatedWorktree?

    public init(tab: TabID, pane: PaneID, worktree: CreatedWorktree? = nil) {
        self.tab = tab
        self.pane = pane
        self.worktree = worktree
    }
}

public struct CreatedSplit: Codable, Equatable, Sendable {
    public var pane: PaneID
    public var split: SplitID

    public init(pane: PaneID, split: SplitID) {
        self.pane = pane
        self.split = split
    }
}

/// The `pane.subscribe` reply. `seq` is where the stream continues; `cols`/`rows` is the pane's current size.
public struct Subscription: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        /// Nothing missed; live OUTPUT follows.
        case live
        /// OUTPUT frames from the requested `have_seq` follow, then live output.
        case replay
        /// One SNAPSHOT at `seq` follows, then live OUTPUT.
        case snapshot
    }

    public var mode: Mode
    public var seq: UInt64
    public var cols: Int
    public var rows: Int

    public init(mode: Mode, seq: UInt64, cols: Int, rows: Int) {
        self.mode = mode
        self.seq = seq
        self.cols = cols
        self.rows = rows
    }
}

public enum FocusTarget: Equatable, Sendable {
    case pane(PaneID)
    case tab(TabID)
    case workspace(WorkspaceID)
}

/// Everything a backend delivers, in the order the daemon produced it.
public enum SessionEvent: Sendable {
    /// `hello` succeeded; a changed `instance` means drop all pane state.
    case connected(Hello)
    /// The connection dropped (or an attempt failed); the backend keeps reconnecting on its own and sends
    /// `connected` again.
    case disconnected(String)
    /// A step on the way to connecting, such as "Connecting" or "Installing clothod".
    case progress(String)
    /// It stopped retrying on its own after too many failures (the last one's reason); `reconnectNow()`
    /// tries again. Only with a `RetryPolicy` limit.
    case retryPaused(String)

    // Model events (after `events.subscribe`).
    /// Replaces the whole model.
    case state(ModelState)
    /// Shared focus changed (`focus.changed`, feature `sync.delta`, clothod 0.1.36).
    case focusChanged(rev: UInt64, focus: Focus)
    /// A split's ratio changed (`layout.delta`, feature `sync.delta`, clothod 0.1.36).
    case layoutDelta(rev: UInt64, workspace: WorkspaceID, tab: TabID, layout: Layout)
    /// Replaces one pane.
    case pane(Pane, rev: UInt64)
    case bell(PaneID)
    /// The pane's application set the clipboard (OSC 52), sent only to clients attached to the pane.
    /// `selection` is true for the primary selection (`p`/`s` targets), false for the clipboard.
    /// Applications can never read the clipboard.
    case clipboard(PaneID, text: String, selection: Bool)
    /// The machine's daemon settings changed (by any client).
    case settings(DaemonSettings)
    /// A client installed or removed the machine's login service.
    case service(DaemonService)

    // A pane's data stream (only for subscribed panes), in order.
    /// The `pane.subscribe` reply, delivered in stream order ahead of the pane's first frame.
    case subscribed(PaneID, Subscription)
    /// Bytes covering `[seq, seq + bytes.count)`.
    case output(PaneID, seq: UInt64, bytes: Data)
    /// Terminal state after exactly `seq` bytes, at `cols`×`rows`. Starts with a full reset.
    case snapshot(PaneID, seq: UInt64, cols: Int, rows: Int, bytes: Data)
    /// The PTY size changed at `seq`; later bytes were produced at the new size.
    case resized(PaneID, cols: Int, rows: Int, seq: UInt64)
    /// The client fell behind; a SNAPSHOT follows.
    case resync(PaneID)

    /// An agent in a pane changed state (nil: it went away). The pane in `state` carries it too.
    case agent(PaneID, AgentInfo?)

    /// A pane's attention was cleared/resolved (`agent.resolved`, clothod 0.1.34): clears stale
    /// delivered notifications across devices even if resolved from another client or in-terminal.
    case agentResolved(PaneID, attentionId: UInt64?)

    /// Hook installation status changed on this machine (`hooks` event, clothod 0.1.34).
    case hooks(HooksMutationResult)

    /// A hooked agent turn finalized (`agent.turn` lightweight event, clothod 0.1.35).
    case agentTurn(PaneID, AgentTurn)

    /// The last lines of a pane's screen (`peek`), oldest first: from a `peekSubscribe` reply, then
    /// whenever they change. Not part of the model: no `rev`, nothing stored.
    case peek(PaneID, lines: [String])
}

/// The last lines of one pane's screen, as a `peek.subscribe` reply has them: plain text, oldest first,
/// control characters already removed by the daemon. There can be fewer lines than asked for, or none.
public struct PanePeek: Sendable, Equatable, Decodable {
    public var pane: PaneID
    public var lines: [String]

    public init(pane: PaneID, lines: [String]) {
        self.pane = pane
        self.lines = lines
    }
}

/// A pane's visible screen as plain text (`pane.text`): one string per row, trailing blanks trimmed.
public struct PaneText: Codable, Equatable, Sendable {
    public var lines: [String]
    public var cursorCol: Int
    public var cursorRow: Int
    public var cols: Int
    public var rows: Int
    /// The output position the text reflects.
    public var seq: UInt64

    public init(lines: [String], cursorCol: Int = 0, cursorRow: Int = 0, cols: Int, rows: Int, seq: UInt64 = 0) {
        self.lines = lines
        self.cursorCol = cursorCol
        self.cursorRow = cursorRow
        self.cols = cols
        self.rows = rows
        self.seq = seq
    }

    /// The lines joined, with trailing empty rows dropped.
    public var text: String {
        var lines = lines
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    enum CodingKeys: String, CodingKey { case lines, cursor, cols, rows, seq }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lines = try c.decode([String].self, forKey: .lines)
        let cursor = try c.decodeIfPresent([Int].self, forKey: .cursor) ?? []
        cursorCol = cursor.first ?? 0
        cursorRow = cursor.dropFirst().first ?? 0
        cols = try c.decode(Int.self, forKey: .cols)
        rows = try c.decode(Int.self, forKey: .rows)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(lines, forKey: .lines)
        try c.encode([cursorCol, cursorRow], forKey: .cursor)
        try c.encode(cols, forKey: .cols)
        try c.encode(rows, forKey: .rows)
        try c.encode(seq, forKey: .seq)
    }
}

public struct BackendError: Error, LocalizedError, Equatable, Sendable {
    /// One of the protocol's error codes, such as `not_found` or `spawn_failed`.
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    /// `agent.decide`'s "already answered": the request was answered (here or in the terminal),
    /// retired or never existed. Don't retry; say so.
    public var isStale: Bool { code == "stale" }

    public var errorDescription: String? { message }
}

public protocol SessionBackend: AnyObject, Sendable {
    /// Every event, in order. There is one stream per backend; consume it once.
    var events: AsyncStream<SessionEvent> { get }

    /// Connects (`hello`, then `events.subscribe`), which leads to `connected` and `state` events.
    func start() async throws
    func stop()
    /// Drops the connection and reconnects at once, resuming every pane.
    func reconnectNow()

    /// The whole model (`state.get`).
    func getState() async throws -> ModelState

    func createWorkspace(name: String?, spawn: SpawnOptions) async throws -> CreatedWorkspace
    func renameWorkspace(_ workspace: WorkspaceID, name: String) async throws
    func closeWorkspace(_ workspace: WorkspaceID) async throws

    func createTab(in workspace: WorkspaceID, spawn: SpawnOptions) async throws -> CreatedTab
    /// Nil clears the title, so the tab shows its active pane's title.
    func renameTab(_ tab: TabID, title: String?) async throws
    func closeTab(_ tab: TabID) async throws

    func split(_ pane: PaneID, direction: Direction, ratio: Double?, spawn: SpawnOptions) async throws -> CreatedSplit
    func closePane(_ pane: PaneID) async throws
    func setRatio(_ split: SplitID, ratio: Double) async throws
    func focus(_ target: FocusTarget) async throws

    /// Starts (or restarts) the pane's data stream. `haveSeq` resumes from a seq already applied.
    @discardableResult
    func subscribe(_ pane: PaneID, haveSeq: UInt64?, scrollback: Int?, viewport: Size?) async throws -> Subscription
    func unsubscribe(_ pane: PaneID) async throws
    /// The size this client can show the pane at; the daemon decides the PTY size.
    func setViewport(_ pane: PaneID, _ size: Size) async throws
    /// Forces the PTY size.
    func resize(_ pane: PaneID, _ size: Size) async throws
    /// Tells the daemon this client's user is now looking at `pane` (`pane.focus`): the pane takes this
    /// client's viewport. Call it when the pane really gets the user's focus (focused in the key window,
    /// the window or app becoming active, switching to its tab), once per action. Does nothing when
    /// hello's `features` lacks `.paneFocus`.
    func focusPane(_ pane: PaneID) async throws
    /// Tells the daemon the user is at this app right now (`client.active`), so it holds back pushes to
    /// their phone. A Mac app sends it about once a minute while the user is really at it. Does nothing
    /// when hello's `features` lacks `.alerts`.
    func clientActive() async throws
    /// Reports structured client presence (`client.presence`, clothod 0.1.34) when hello's `features`
    /// contains `.presence`. `focusedPanes` lists panes currently visible/focused in this client; `deviceID`
    /// identifies the client instance. Does nothing when the daemon lacks `.presence`.
    func sendPresence(state: PresenceState, focusedPanes: [PaneID], deviceID: String?) async throws

    /// Updates notification policy (`notify.set`, clothod 0.1.34) for a machine, workspace, or pane.
    /// For double-optional `mode` and `snoozeUntil`: `nil` leaves the field unchanged; `.some(nil)`
    /// explicitly clears it (`null` on the wire) to inherit or unsnooze.
    @discardableResult
    func setNotifyPolicy(scope: NotifyScope, id: UInt64?, mode: NotifyMode??, watchOnce: Bool?,
                         snoozeUntil: Double??) async throws -> NotifyPolicyResult

    /// Fetches the daemon's privacy-safe push/alert decision log (`push.log`, clothod 0.1.34).
    func pushLog(limit: Int?) async throws -> PushDecisionLog

    /// Inspects, installs, or uninstalls agent hooks on this machine (`hooks.*`, clothod 0.1.34).
    func hooksStatus() async throws -> [AgentHookStatus]
    func hooksInstall(agents: [String]?) async throws -> HooksMutationResult
    func hooksUninstall(agents: [String]?) async throws -> HooksMutationResult

    /// Keys, paste, mouse and focus reports. Never the local emulator's automatic replies.
    func sendInput(_ pane: PaneID, _ bytes: Data)

    /// Remembers the colours this client shows panes in and tells the daemon (`client.colors`), now and
    /// after every reconnect, when it announces `.clientColors`. Nil clears them. A requirement (not only
    /// an extension method) so calls through `SessionBackend` reach the backend's own.
    func setTerminalColors(_ colors: TerminalColors?)

    /// Clears a pane's `restored` mark on the daemon, for every client (`pane.dismiss_restored`), when hello's
    /// `features` contains `.restore`. The daemon also clears it on the pane's first typing.
    func dismissRestored(_ pane: PaneID) async throws

    /// Applies a move on the daemon (`workspace.move` or `tab.move`), when hello's `features` contains
    /// `.move`. The rules are `ModelState.moving`'s.
    func move(_ move: MoveRequest) async throws

    /// Acknowledges a pane's agent state (`agent.ack`), clearing its `attention`.
    func ackAgent(_ pane: PaneID) async throws

    /// Mutes or unmutes a pane's agent (`agent.mute`), when hello's `features` contains `.agentMute`.
    func muteAgent(_ pane: PaneID, muted: Bool) async throws

    /// The visible screen of a pane as plain text (`pane.text`), e.g. a preview for a pane this client
    /// never opened. Every clothod has it.
    func paneText(_ pane: PaneID) async throws -> PaneText

    /// Answers one of an agent's permission `requests` (`agent.decide`), when hello's `features` contains
    /// `.agentDecide`. `message` (deny only, at most 300 characters) is told to the agent. Fails with a
    /// `BackendError` whose `isStale` is true when the request was already answered or retired.
    func decide(pane: PaneID, request: String, decision: PermissionDecision, message: String?) async throws

    /// Answers a permission, question, or plan request (`agent.decide`), optionally sending structured
    /// `answers` (`{"<question>": "<answer>"}`, feature `agent.questions`, clothod 0.1.37) on allow.
    func decide(pane: PaneID, request: String, decision: PermissionDecision, message: String?, answers: [String: String]?) async throws

    /// Answers the question an Antigravity agent's picker shows (`agent.answer`), when hello's `features`
    /// contains `.agentAnswer`. `question` is the agent's `question.id`. `index` is the question of the
    /// call being answered, from 1 (the agent's `question.step.index`), when hello's `features` contains
    /// `.agentAnswerSteps`; nil is 0.1.40's request, for a call's only, single-select question. Fails
    /// with a `BackendError` that `AgentAnswerFailure` reads (`stale`, `not_showing`, `unsupported`,
    /// `busy`); on any of them nothing was sent. Never retry on your own, except as
    /// `answer(pane:target:_:retryingBusy:)` does.
    func answer(pane: PaneID, question: String, index: Int?, _ answer: AgentAnswer) async throws

    /// Pastes UTF-8 text into `pane` via async chunked `pane.paste` (feature `pane.paste`, clothod 0.1.37).
    /// When `bracketed` is nil, the daemon resolves it from the pane's current `?2004` mode.
    func pasteText(pane: PaneID, text: String, bracketed: Bool?) async throws -> PasteResult

    /// Uploads a file (`<= 4 MiB` decoded) in one RPC into `~/.cache/clotho/paste/` and optionally pastes
    /// its shell-escaped path into `pane` (`pane.paste_file`, feature `pane.paste`, clothod 0.1.37).
    func pasteFile(pane: PaneID, name: String, data: Data, pastePath: Bool) async throws -> PasteFileResult

    /// Searches the scrollback the daemon keeps for a pane (`pane.search`), newest match first, when hello's
    /// `features` contains `.paneSearch`. A bad regex or an empty query fails with `bad_request`.
    func searchPane(_ pane: PaneID, query: String, options: PaneSearchOptions) async throws -> PaneSearchResult

    /// An agent's recorded history (`agent.history`), oldest first, when hello's `features` contains
    /// `.agentHistory`. `since` (unix seconds) fetches only newer entries.
    func agentHistory(_ pane: PaneID, limit: Int?, since: Double?) async throws -> AgentHistory

    /// The changed files of the pane's work tree, in two groups (`git.changes`), when hello's `features`
    /// contains `.gitChanges`. `limit` is the most files per group (nil: the daemon's 500). The errors
    /// are `GitErrorCode`'s.
    func gitChanges(_ pane: PaneID, limit: Int?) async throws -> GitChanges
    /// One file's diff as hunks (`git.diff`). `path` is a file's `path` from `gitChanges`, and for a
    /// renamed file `oldPath` is its `oldPath`. `context` is the unchanged lines around each change (0
    /// to 20; nil: the daemon's 3).
    func gitDiff(_ pane: PaneID, path: String, group: GitChangeGroup, oldPath: String?, context: Int?) async throws -> GitDiff

    /// A Tab in a new git worktree on a new branch (`tab.create` with `worktree`), when hello's
    /// `features` contains `.worktree`. `spawn.cwd` is required and names the repository. Answered
    /// when the checkout is done, which can take two minutes. See `Error.worktreeLeftBehind`.
    func createTab(in workspace: WorkspaceID, spawn: SpawnOptions, worktree: WorktreeRequest) async throws -> CreatedTab
    /// A Workspace whose first Tab is in a new git worktree (`workspace.create` with `worktree`).
    func createWorkspace(name: String?, spawn: SpawnOptions, worktree: WorktreeRequest) async throws -> CreatedWorkspace

    /// Pastes `text` (bracketed if the app enabled it), then presses `keys` ("enter", "esc", "tab", "up",
    /// "ctrl+c", "shift+tab", "f5"…), encoded by the daemon for the pane's current modes (`pane.keys`).
    /// Only when hello's `features` contains `.paneKeys`; never fall back to raw bytes.
    func sendKeys(_ pane: PaneID, text: String?, keys: [String]) async throws

    /// The daemon's machine-wide settings (`settings.get`), when hello's `features` contains `.settings`.
    func getSettings() async throws -> DaemonSettings
    /// Changes them (`settings.set`); only the fields given change. The reply is the new settings.
    func setSettings(_ change: DaemonSettings.Change) async throws -> DaemonSettings

    /// Start at login (`service.*`), when hello's `features` contains `.service`. Each returns the service
    /// as it is afterwards. Install is idempotent; uninstall never stops the daemon.
    func serviceStatus() async throws -> DaemonService
    func installService() async throws -> DaemonService
    func uninstallService() async throws -> DaemonService

    // Push alerts (docs/push.md), when hello's `features` contains `.push`.
    func pushRegister(_ registration: PushRegistration) async throws
    func pushUnregister(device: String) async throws
    func pushList() async throws -> [PushDevice]
    func pushTest(device: String) async throws

    // Live Activities (docs/push.md, "Live Activities"), when hello's `features` contains `.pushActivity`.
    /// Sends an activity's push token for `pane` to the machine, which then pushes the pane's agent to it.
    /// Replaces an earlier token for the same pane and device. `device` must be `push.register`ed
    /// (`not_found` otherwise); `token` is 64–200 hex characters; `env` defaults to the registration's.
    func pushActivity(pane: PaneID, device: String, token: String, env: String?) async throws
    /// Tells the machine to forget the pane's activity token. Nothing is sent: the app ends the activity.
    func pushActivityEnd(pane: PaneID, device: String) async throws
    /// The machine's live activity tokens, as `push.list` reports them (never the token).
    func pushActivities() async throws -> [PushActivity]

    /// Sets this backend's one peek subscription (`peek.subscribe`), replacing any earlier one, when
    /// hello's `features` contains `.peek` (`unknown_method` otherwise). `panes` nil is every pane, also
    /// ones made later; ids that name no pane are skipped. `lines` is how many lines of each, 1 to 8
    /// (other values are brought into that range). Returns each wanted pane's lines as they are now.
    /// The same lines also arrive as `.peek` events, in stream order ahead of any later change: draw
    /// from the events, never from this result, so a reply can't overwrite a newer event. The backend
    /// sends the subscription again after every reconnect.
    func peekSubscribe(panes: [PaneID]?, lines: Int) async throws -> [PanePeek]
    /// Ends the peek subscription (`peek.unsubscribe`). Harmless without one.
    func peekUnsubscribe() async throws

    /// Bounded structured turn timeline (`agent.turns`, clothod 0.1.35) when hello's `features` contains `.agentTurns`.
    func agentTurns(_ pane: PaneID, limit: Int?, sinceTurn: UInt64?) async throws -> AgentTurnsResult
    /// Recent OSC 133 command marks (`pane.commands`, clothod 0.1.35) when hello's `features` contains `.paneCommands`.
    func paneCommands(_ pane: PaneID, limit: Int?) async throws -> PaneCommandsResult
    /// Plain-text output of one OSC 133 command (`pane.command_output`, clothod 0.1.35).
    func paneCommandOutput(_ pane: PaneID, index: UInt64?) async throws -> CommandOutput
    /// Read-only commit history for the pane's repository (`git.commits`, clothod 0.1.35) when `features` contains `.gitV2`.
    func gitCommits(_ pane: PaneID, limit: Int?) async throws -> GitCommitsResult
    /// Worktrees belonging to the pane's repository (`worktree.list`, clothod 0.1.35).
    func worktreeList(_ pane: PaneID) async throws -> [WorktreeInfo]
    /// Hardened removal of a worktree (`worktree.remove`, clothod 0.1.35).
    func worktreeRemove(_ pane: PaneID, path: String, force: Bool) async throws -> WorktreeRemoveResult
    /// Machine-wide scrollback search across all panes (`pane.search_all`, clothod 0.1.35).
    func searchAllPanes(query: String, regex: Bool, caseSensitive: Bool, limit: Int?) async throws -> SearchAllResult

    /// Focuses `target`. When `clientOnly` is true (feature `sync.delta`, clothod 0.1.36), updates
    /// only this client's per-client focus without touching shared `Model.focus` or notifying other
    /// clients, and returns the resolved `Focus`.
    @discardableResult
    func focus(_ target: FocusTarget, clientOnly: Bool) async throws -> Focus?

    /// Privacy-safe daemon telemetry (`daemon.health`, clothod 0.1.36) when `features` contains `.daemonHealth`.
    func daemonHealth() async throws -> DaemonHealth
}

public extension SessionBackend {
    /// Drops the connection and reconnects at once (after sleep or a network change). A no-op for
    /// backends without a connection.
    func reconnectNow() {}

    /// Backends without a daemon have no apps to tell.
    func setTerminalColors(_ colors: TerminalColors?) {}

    func dismissRestored(_ pane: PaneID) async throws {
        throw BackendError(code: "unknown_method", message: "this backend doesn't restore panes")
    }

    func move(_ move: MoveRequest) async throws {
        throw BackendError(code: "unknown_method", message: "this backend can't move tabs or workspaces")
    }

    func ackAgent(_ pane: PaneID) async throws {}

    /// Backends with one client: its viewport is already the size.
    func focusPane(_ pane: PaneID) async throws {}

    /// Backends with no phone to push to: nothing to say.
    func clientActive() async throws {}

    func sendPresence(state: PresenceState, focusedPanes: [PaneID], deviceID: String?) async throws {}

    @discardableResult
    func setNotifyPolicy(scope: NotifyScope, id: UInt64?, mode: NotifyMode??, watchOnce: Bool?,
                         snoozeUntil: Double??) async throws -> NotifyPolicyResult {
        throw BackendError(code: "unknown_method", message: "this backend has no notification policies")
    }

    func pushLog(limit: Int?) async throws -> PushDecisionLog {
        throw BackendError(code: "unknown_method", message: "this backend has no push decision log")
    }

    func hooksStatus() async throws -> [AgentHookStatus] {
        throw BackendError(code: "unknown_method", message: "this backend doesn't manage agent hooks")
    }

    func hooksInstall(agents: [String]?) async throws -> HooksMutationResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't manage agent hooks")
    }

    func hooksUninstall(agents: [String]?) async throws -> HooksMutationResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't manage agent hooks")
    }

    func agentTurns(_ pane: PaneID, limit: Int?, sinceTurn: UInt64?) async throws -> AgentTurnsResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't record agent turns")
    }

    func paneCommands(_ pane: PaneID, limit: Int?) async throws -> PaneCommandsResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't track shell commands")
    }

    func paneCommandOutput(_ pane: PaneID, index: UInt64?) async throws -> CommandOutput {
        throw BackendError(code: "unknown_method", message: "this backend doesn't track shell commands")
    }

    func gitCommits(_ pane: PaneID, limit: Int?) async throws -> GitCommitsResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't list git commits")
    }

    func worktreeList(_ pane: PaneID) async throws -> [WorktreeInfo] {
        throw BackendError(code: "unknown_method", message: "this backend doesn't list worktrees")
    }

    func worktreeRemove(_ pane: PaneID, path: String, force: Bool) async throws -> WorktreeRemoveResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't remove worktrees")
    }

    func searchAllPanes(query: String, regex: Bool, caseSensitive: Bool, limit: Int?) async throws -> SearchAllResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't search across all panes")
    }

    func muteAgent(_ pane: PaneID, muted: Bool) async throws {
        throw BackendError(code: "unknown_method", message: "this backend can't mute agents")
    }

    func searchPane(_ pane: PaneID, query: String, options: PaneSearchOptions) async throws -> PaneSearchResult {
        throw BackendError(code: "unknown_method", message: "this backend can't search scrollback")
    }

    func paneText(_ pane: PaneID) async throws -> PaneText {
        throw BackendError(code: "unknown_method", message: "this backend can't read a pane's text")
    }

    func decide(pane: PaneID, request: String, decision: PermissionDecision, message: String?) async throws {
        throw BackendError(code: "unknown_method", message: "this backend can't answer permission requests")
    }

    func decide(pane: PaneID, request: String, decision: PermissionDecision, message: String?, answers: [String: String]?) async throws {
        try await decide(pane: pane, request: request, decision: decision, message: message)
    }

    func decidePermission(pane: PaneID, request: String, decision: PermissionDecision, message: String? = nil,
                          answers: [String: String]? = nil) async throws {
        try await decide(pane: pane, request: request, decision: decision, message: message, answers: answers)
    }

    func answer(pane: PaneID, question: String, index: Int?, _ answer: AgentAnswer) async throws {
        throw BackendError(code: "unknown_method", message: "this backend can't answer an agent's question")
    }

    /// 0.1.40's `agent.answer`, without `index`: an answer to a call's only, single-select question.
    func answer(pane: PaneID, question: String, _ answer: AgentAnswer) async throws {
        try await self.answer(pane: pane, question: question, index: nil, answer)
    }

    /// Answers `target` (`agent.answer`, with its `index` when it has one). Without `retryingBusy` it is one
    /// send. With it, a `busy` refusal (the terminal had not caught up with the last input yet, clothod
    /// 0.1.41) waits `retryDelay`, asks `shouldRetry` (say false once the question changed or the surface
    /// went away), and sends the same request exactly once more; the daemon judges that one against the
    /// page that is up then. Whatever the last try threw is thrown. Nothing but `busy` is ever retried.
    func answer(pane: PaneID, target: AgentAnswerTarget, _ answer: AgentAnswer, retryingBusy: Bool = false,
                retryDelay: TimeInterval = AgentAnswer.busyRetryDelay,
                shouldRetry: @Sendable () async -> Bool = { true }) async throws {
        do {
            try await self.answer(pane: pane, question: target.questionID, index: target.index, answer)
        } catch let error as BackendError where retryingBusy && error.code == "busy" {
            if retryDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000)) }
            guard !Task.isCancelled, await shouldRetry() else { throw error }
            try await self.answer(pane: pane, question: target.questionID, index: target.index, answer)
        }
    }

    func pasteText(pane: PaneID, text: String, bracketed: Bool? = nil) async throws -> PasteResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't support pane.paste")
    }

    func pasteFile(pane: PaneID, name: String, data: Data, pastePath: Bool = true) async throws -> PasteFileResult {
        throw BackendError(code: "unknown_method", message: "this backend doesn't support pane.paste_file")
    }

    func agentHistory(_ pane: PaneID, limit: Int?, since: Double?) async throws -> AgentHistory {
        throw BackendError(code: "unknown_method", message: "this backend keeps no agent history")
    }

    func gitChanges(_ pane: PaneID, limit: Int?) async throws -> GitChanges {
        throw BackendError(code: "unknown_method", message: "this backend can't list changes")
    }

    func peekSubscribe(panes: [PaneID]?, lines: Int) async throws -> [PanePeek] {
        throw BackendError(code: "unknown_method", message: "this backend can't peek at panes")
    }

    func peekUnsubscribe() async throws {
        throw BackendError(code: "unknown_method", message: "this backend can't peek at panes")
    }

    func gitDiff(_ pane: PaneID, path: String, group: GitChangeGroup, oldPath: String?, context: Int?) async throws -> GitDiff {
        throw BackendError(code: "unknown_method", message: "this backend can't show diffs")
    }

    func createTab(in workspace: WorkspaceID, spawn: SpawnOptions, worktree: WorktreeRequest) async throws -> CreatedTab {
        throw BackendError(code: "unknown_method", message: "this backend can't make worktrees")
    }

    func createWorkspace(name: String?, spawn: SpawnOptions, worktree: WorktreeRequest) async throws -> CreatedWorkspace {
        throw BackendError(code: "unknown_method", message: "this backend can't make worktrees")
    }

    func getSettings() async throws -> DaemonSettings {
        throw BackendError(code: "unknown_method", message: "this backend has no settings")
    }

    func setSettings(_ change: DaemonSettings.Change) async throws -> DaemonSettings {
        throw BackendError(code: "unknown_method", message: "this backend has no settings")
    }

    func serviceStatus() async throws -> DaemonService { throw Self.noService }
    func installService() async throws -> DaemonService { throw Self.noService }
    func uninstallService() async throws -> DaemonService { throw Self.noService }

    private static var noService: BackendError { BackendError(code: "unknown_method", message: "this backend can't start at login") }

    func sendKeys(_ pane: PaneID, text: String?, keys: [String]) async throws {
        throw BackendError(code: "unknown_method", message: "this backend can't send keys")
    }

    func pushRegister(_ registration: PushRegistration) async throws { throw Self.noPush }
    func pushUnregister(device: String) async throws { throw Self.noPush }
    func pushList() async throws -> [PushDevice] { throw Self.noPush }
    func pushTest(device: String) async throws { throw Self.noPush }
    func pushActivity(pane: PaneID, device: String, token: String, env: String?) async throws { throw Self.noActivities }
    func pushActivityEnd(pane: PaneID, device: String) async throws { throw Self.noActivities }
    func pushActivities() async throws -> [PushActivity] { throw Self.noActivities }

    private static var noPush: BackendError { BackendError(code: "unknown_method", message: "this backend has no push alerts") }
    private static var noActivities: BackendError { BackendError(code: "unknown_method", message: "this backend has no Live Activities") }

    func createWorkspace(name: String? = nil) async throws -> CreatedWorkspace {
        try await createWorkspace(name: name, spawn: SpawnOptions())
    }

    func createTab(in workspace: WorkspaceID) async throws -> CreatedTab {
        try await createTab(in: workspace, spawn: SpawnOptions())
    }

    func split(_ pane: PaneID, direction: Direction, spawn: SpawnOptions = SpawnOptions()) async throws -> CreatedSplit {
        try await split(pane, direction: direction, ratio: nil, spawn: spawn)
    }

    @discardableResult
    func focus(_ target: FocusTarget, clientOnly: Bool) async throws -> Focus? {
        if clientOnly {
            throw BackendError(code: "unknown_method", message: "this backend doesn't support client_only focus")
        }
        try await focus(target)
        return nil
    }

    func daemonHealth() async throws -> DaemonHealth {
        throw BackendError(code: "unknown_method", message: "this backend doesn't report daemon health")
    }
}

/// A phone's registration for push alerts from this machine (`push.register`).
public struct PushRegistration: Codable, Equatable, Sendable {
    /// A stable id the phone chose.
    public var device: String
    /// The relay's opaque handle for the phone.
    public var handle: String
    /// The phone's X25519 public key, base64.
    public var key: String
    /// The app's own id for this machine, echoed back in payloads.
    public var label: String
    /// The relay's URL.
    public var relay: String
    /// "sandbox" or "production".
    public var env: String
    /// Whether this device accepts silent `/v1/clear` pushes (`alerts.v2`, clothod 0.1.34).
    public var clearEnabled: Bool?
    /// Per-device preference for Tier-2 `review` (done) pushes (`alerts.v2`, clothod 0.1.34).
    public var donePush: DonePushPreference?

    enum CodingKeys: String, CodingKey {
        case device, handle, key, label, relay, env
        case clearEnabled = "clear_enabled"
        case donePush = "done_push"
    }

    public init(device: String, handle: String, key: String, label: String, relay: String, env: String,
                clearEnabled: Bool? = nil, donePush: DonePushPreference? = nil) {
        self.device = device
        self.handle = handle
        self.key = key
        self.label = label
        self.relay = relay
        self.env = env
        self.clearEnabled = clearEnabled
        self.donePush = donePush
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device = try c.decode(String.self, forKey: .device)
        handle = try c.decode(String.self, forKey: .handle)
        key = try c.decode(String.self, forKey: .key)
        label = try c.decode(String.self, forKey: .label)
        relay = try c.decode(String.self, forKey: .relay)
        env = try c.decode(String.self, forKey: .env)
        clearEnabled = try c.decodeIfPresent(Bool.self, forKey: .clearEnabled)
        donePush = try? c.decodeIfPresent(DonePushPreference.self, forKey: .donePush)
    }
}

/// A registered phone as `push.list` reports it (never its handle or key).
public struct PushDevice: Codable, Equatable, Sendable {
    public var device: String
    public var label: String
    public var relay: String
    public var env: String
    public var created: Double?
    public var lastError: String?
    public var clearEnabled: Bool?
    public var donePush: DonePushPreference?

    enum CodingKeys: String, CodingKey {
        case device, label, relay, env, created
        case lastError = "last_error"
        case clearEnabled = "clear_enabled"
        case donePush = "done_push"
    }

    public init(device: String, label: String, relay: String, env: String, created: Double? = nil,
                lastError: String? = nil, clearEnabled: Bool? = nil, donePush: DonePushPreference? = nil) {
        self.device = device
        self.label = label
        self.relay = relay
        self.env = env
        self.created = created
        self.lastError = lastError
        self.clearEnabled = clearEnabled
        self.donePush = donePush
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device = try c.decode(String.self, forKey: .device)
        label = try c.decode(String.self, forKey: .label)
        relay = try c.decode(String.self, forKey: .relay)
        env = try c.decode(String.self, forKey: .env)
        created = try c.decodeIfPresent(Double.self, forKey: .created)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        clearEnabled = try c.decodeIfPresent(Bool.self, forKey: .clearEnabled)
        donePush = try? c.decodeIfPresent(DonePushPreference.self, forKey: .donePush)
    }
}

/// A Live Activity token a machine holds, as `push.list` reports it (never the token itself).
public struct PushActivity: Codable, Equatable, Sendable {
    public var pane: PaneID
    public var device: String
    public var created: Double?
    /// The last failure sending to it, if any.
    public var lastError: String?

    enum CodingKeys: String, CodingKey { case pane, device, created, lastError = "last_error" }

    public init(pane: PaneID, device: String, created: Double? = nil, lastError: String? = nil) {
        self.pane = pane
        self.device = device
        self.created = created
        self.lastError = lastError
    }
}

/// A machine's daemon settings (protocol.md, "Settings"). They live in the machine's clothod config file
/// and apply to every client.
public struct DaemonSettings: Codable, Equatable, Sendable {
    /// History kept per pane, for new panes and panes spawned without their own value.
    public var scrollbackLines: Int
    public var limits: Limits
    /// Whether notifications get Haiku's rewrite of an agent's message (`notification_rewrite`, 0.1.29;
    /// default true). Off: the message cleaned of Markdown, and no model runs. Nil on older daemons.
    public var notificationRewrite: Bool?
    /// Whether that rewrite works on this machine (`notification_rewrite_health`, 0.1.31, feature
    /// `alerts`). Read-only: the daemon reports it in `settings.get`, `settings.set` and the `settings`
    /// event. Nil on older daemons.
    public var notificationRewriteHealth: RewriteHealth?
    /// The config file that holds them.
    public var config: String?
    /// After a set: the panes whose scrollback changed.
    public var appliedPanes: [PaneID]?
    /// Minimum turn duration (seconds) before a Tier-2 `review` (done) alert fires in `.smart` mode (`alerts.v2`, 0.1.34).
    public var minTurnSecs: Int?
    /// Machine-wide default notification mode (`alerts.v2`, 0.1.34).
    public var notifyMode: NotifyMode?
    /// Machine-wide one-shot watch flag (`alerts.v2`, 0.1.34).
    public var watchOnce: Bool?
    /// Machine-wide snooze deadline in unix seconds (`alerts.v2`, 0.1.34).
    public var snoozeUntil: Double?
    /// Seconds of silence before a running hooked agent escalates to a stalled alert (`agent.turns`, 0.1.35; 0 disables).
    public var stallTimeoutSecs: Int?

    public struct Limits: Codable, Equatable, Sendable {
        public var scrollbackLines: Range
        public var minTurnSecs: Range?
        public var stallTimeoutSecs: Range?

        public init(scrollbackLines: Range, minTurnSecs: Range? = nil, stallTimeoutSecs: Range? = nil) {
            self.scrollbackLines = scrollbackLines
            self.minTurnSecs = minTurnSecs
            self.stallTimeoutSecs = stallTimeoutSecs
        }

        enum CodingKeys: String, CodingKey {
            case scrollbackLines = "scrollback_lines"
            case minTurnSecs = "min_turn_secs"
            case stallTimeoutSecs = "stall_timeout_secs"
        }
    }

    public struct Range: Codable, Equatable, Sendable {
        public var min: Int
        public var max: Int
        public var `default`: Int

        public init(min: Int, max: Int, default value: Int) {
            self.min = min
            self.max = max
            self.default = value
        }
    }

    /// How the notification rewrite is doing (protocol.md, "Settings").
    public struct RewriteHealth: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable, CaseIterable {
            /// The last rewrite that ran worked.
            case ok
            /// The last rewrite that ran failed; `reason` says why.
            case failing
            /// The rewrite is on, but none has run since the daemon started. Also a state this client
            /// doesn't know yet.
            case unknown
            /// `notification_rewrite` is false.
            case off
            /// There is no `claude` on the machine to run it.
            case unavailable

            /// Never throws for a string: the `settings` event is decoded whole, and one new state
            /// must not drop it.
            public init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = State(rawValue: raw) ?? .unknown
            }
        }

        public var state: State
        /// For `failing`: one line saying why ("exit 1: Not logged in · Please run /login").
        public var reason: String?
        /// When the run this reports ended, in seconds since 1970; nil for the states no run decides.
        public var at: Double?

        public init(state: State, reason: String? = nil, at: Double? = nil) {
            self.state = state
            self.reason = reason
            self.at = at
        }
    }

    /// The fields a `settings.set` changes; nil ones stay as they are.
    public struct Change: Equatable, Sendable {
        public var scrollbackLines: Int?
        public var notificationRewrite: Bool?
        public var minTurnSecs: Int?
        public var stallTimeoutSecs: Int?
        public init(scrollbackLines: Int? = nil, notificationRewrite: Bool? = nil, minTurnSecs: Int? = nil,
                    stallTimeoutSecs: Int? = nil) {
            self.scrollbackLines = scrollbackLines
            self.notificationRewrite = notificationRewrite
            self.minTurnSecs = minTurnSecs
            self.stallTimeoutSecs = stallTimeoutSecs
        }

        var params: [String: Any] {
            var params: [String: Any] = [:]
            if let scrollbackLines { params["scrollback_lines"] = scrollbackLines }
            if let notificationRewrite { params["notification_rewrite"] = notificationRewrite }
            if let minTurnSecs { params["min_turn_secs"] = minTurnSecs }
            if let stallTimeoutSecs { params["stall_timeout_secs"] = stallTimeoutSecs }
            return params
        }
    }

    public init(scrollbackLines: Int, limits: Limits, notificationRewrite: Bool? = nil, config: String? = nil, appliedPanes: [PaneID]? = nil,
                notificationRewriteHealth: RewriteHealth? = nil, minTurnSecs: Int? = nil, notifyMode: NotifyMode? = nil,
                watchOnce: Bool? = nil, snoozeUntil: Double? = nil, stallTimeoutSecs: Int? = nil) {
        self.scrollbackLines = scrollbackLines
        self.limits = limits
        self.notificationRewrite = notificationRewrite
        self.config = config
        self.appliedPanes = appliedPanes
        self.notificationRewriteHealth = notificationRewriteHealth
        self.minTurnSecs = minTurnSecs
        self.notifyMode = notifyMode
        self.watchOnce = watchOnce
        self.snoozeUntil = snoozeUntil
        self.stallTimeoutSecs = stallTimeoutSecs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scrollbackLines = try c.decode(Int.self, forKey: .scrollbackLines)
        limits = try c.decode(Limits.self, forKey: .limits)
        notificationRewrite = try c.decodeIfPresent(Bool.self, forKey: .notificationRewrite)
        notificationRewriteHealth = try c.decodeIfPresent(RewriteHealth.self, forKey: .notificationRewriteHealth)
        config = try c.decodeIfPresent(String.self, forKey: .config)
        appliedPanes = try c.decodeIfPresent([PaneID].self, forKey: .appliedPanes)
        minTurnSecs = try c.decodeIfPresent(Int.self, forKey: .minTurnSecs)
        notifyMode = try? c.decodeIfPresent(NotifyMode.self, forKey: .notifyMode)
        watchOnce = try c.decodeIfPresent(Bool.self, forKey: .watchOnce)
        snoozeUntil = try c.decodeIfPresent(Double.self, forKey: .snoozeUntil)
        stallTimeoutSecs = try c.decodeIfPresent(Int.self, forKey: .stallTimeoutSecs)
    }

    enum CodingKeys: String, CodingKey {
        case scrollbackLines = "scrollback_lines", limits, config, appliedPanes = "applied_panes"
        case notificationRewrite = "notification_rewrite"
        case notificationRewriteHealth = "notification_rewrite_health"
        case minTurnSecs = "min_turn_secs"
        case notifyMode = "notify_mode"
        case watchOnce = "watch_once"
        case snoozeUntil = "snooze_until"
        case stallTimeoutSecs = "stall_timeout_secs"
    }
}

/// How a machine's notification rewrite is doing (`DaemonSettings.notificationRewriteHealth`).
public typealias RewriteHealth = DaemonSettings.RewriteHealth

/// The machine's login service for clothod (protocol.md, "Start at login"): a launchd agent on macOS, a
/// systemd user unit on Linux. Only the user turns it on.
public struct DaemonService: Codable, Equatable, Sendable {
    /// False when the machine has no service manager to use; `message` says why.
    public var supported: Bool
    /// "launchd" or "systemd".
    public var manager: String?
    public var label: String?
    /// The unit file.
    public var file: String?
    /// Whether it's set to start at login: the toggle's state.
    public var installed: Bool
    /// Whether the service manager has it right now.
    public var loaded: Bool
    /// False while installed means installing again refreshes it.
    public var upToDate: Bool
    public var command: [String]?
    /// Linux: whether the user's services run without a login session (nil elsewhere).
    public var linger: Bool?
    /// What's missing before it can be installed, such as "linger".
    public var needs: [String]
    /// A message for the user (for example how to enable lingering), when there's something to say.
    public var message: String?

    public init(supported: Bool, manager: String? = nil, label: String? = nil, file: String? = nil, installed: Bool,
                loaded: Bool = false, upToDate: Bool = false, command: [String]? = nil, linger: Bool? = nil,
                needs: [String] = [], message: String? = nil) {
        self.supported = supported
        self.manager = manager
        self.label = label
        self.file = file
        self.installed = installed
        self.loaded = loaded
        self.upToDate = upToDate
        self.command = command
        self.linger = linger
        self.needs = needs
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        manager = try c.decodeIfPresent(String.self, forKey: .manager)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        file = try c.decodeIfPresent(String.self, forKey: .file)
        installed = try c.decodeIfPresent(Bool.self, forKey: .installed) ?? false
        loaded = try c.decodeIfPresent(Bool.self, forKey: .loaded) ?? false
        upToDate = try c.decodeIfPresent(Bool.self, forKey: .upToDate) ?? false
        command = try c.decodeIfPresent([String].self, forKey: .command)
        linger = try c.decodeIfPresent(Bool.self, forKey: .linger)
        needs = try c.decodeIfPresent([String].self, forKey: .needs) ?? []
        message = try c.decodeIfPresent(String.self, forKey: .message)
    }

    enum CodingKeys: String, CodingKey {
        case supported, manager, label, file, installed, loaded, upToDate = "up_to_date", command, linger, needs, message
    }
}

/// Privacy-safe telemetry returned by `daemon.health` (`clothod 0.1.36`, feature `daemon.health`).
/// Deliberately omits filesystem paths, hostnames, CLI stderr/reasons, and push secrets.
public struct DaemonHealth: Codable, Equatable, Sendable {
    /// Sanitized notification rewrite health: strictly `state` and `at` (never raw `reason`).
    public struct SanitizedRewriteHealth: Codable, Equatable, Sendable {
        public var state: DaemonSettings.RewriteHealth.State
        public var at: Double?

        public init(state: DaemonSettings.RewriteHealth.State, at: Double? = nil) {
            self.state = state
            self.at = at
        }
    }

    public var version: String
    public var buildId: String?
    public var uptimeSecs: UInt64
    public var panes: Int
    public var clients: Int
    public var serveRssBytes: UInt64?
    public var holderRssBytes: UInt64?
    public var pushDevices: Int
    public var rewriteHealth: SanitizedRewriteHealth?

    enum CodingKeys: String, CodingKey {
        case version
        case buildId = "build_id"
        case uptimeSecs = "uptime_secs"
        case panes
        case clients
        case serveRssBytes = "serve_rss_bytes"
        case holderRssBytes = "holder_rss_bytes"
        case pushDevices = "push_devices"
        case rewriteHealth = "rewrite_health"
    }

    public init(version: String, buildId: String? = nil, uptimeSecs: UInt64, panes: Int, clients: Int,
                serveRssBytes: UInt64? = nil, holderRssBytes: UInt64? = nil, pushDevices: Int = 0,
                rewriteHealth: SanitizedRewriteHealth? = nil) {
        self.version = version
        self.buildId = buildId
        self.uptimeSecs = uptimeSecs
        self.panes = panes
        self.clients = clients
        self.serveRssBytes = serveRssBytes
        self.holderRssBytes = holderRssBytes
        self.pushDevices = pushDevices
        self.rewriteHealth = rewriteHealth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        buildId = try c.decodeIfPresent(String.self, forKey: .buildId)
        uptimeSecs = try c.decodeIfPresent(UInt64.self, forKey: .uptimeSecs) ?? 0
        panes = try c.decodeIfPresent(Int.self, forKey: .panes) ?? 0
        clients = try c.decodeIfPresent(Int.self, forKey: .clients) ?? 0
        serveRssBytes = try c.decodeIfPresent(UInt64.self, forKey: .serveRssBytes)
        holderRssBytes = try c.decodeIfPresent(UInt64.self, forKey: .holderRssBytes)
        pushDevices = try c.decodeIfPresent(Int.self, forKey: .pushDevices) ?? 0
        rewriteHealth = try c.decodeIfPresent(SanitizedRewriteHealth.self, forKey: .rewriteHealth)
    }
}
