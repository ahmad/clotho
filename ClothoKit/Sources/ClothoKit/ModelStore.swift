import Combine
import Foundation

/// Receives one pane's data stream, in order. Implemented by the view that shows the pane.
@MainActor
public protocol PaneDataSink: AnyObject {
    func paneSubscribed(_ subscription: Subscription)
    func paneOutput(seq: UInt64, bytes: Data)
    func paneSnapshot(seq: UInt64, cols: Int, rows: Int, bytes: Data)
    func paneResized(cols: Int, rows: Int, seq: UInt64)
    func paneResync()
    /// The daemon's `instance` changed, so any seq the sink holds is meaningless.
    func paneReset()
    /// The pane's application set the clipboard (OSC 52); see `SessionEvent.clipboard`. Only sinks
    /// get it, so only panes a client shows can set the clipboard. Does nothing unless implemented.
    func paneClipboard(text: String, selection: Bool)
}

public extension PaneDataSink {
    func paneClipboard(text: String, selection: Bool) {}
}

/// Where a backend's connection stands, for showing next to a machine.
public enum ConnectionState: Equatable, Sendable {
    /// Not started yet.
    case idle
    /// Working toward a connection; the text names the step ("Connecting", "Installing clothod").
    case connecting(String)
    case connected
    /// Was connected (or tried) and is retrying; the text is the last error.
    case reconnecting(String)

    public var isConnected: Bool { self == .connected }
}

/// Mirrors the daemon's model by applying a backend's events, and routes pane data to sinks.
@MainActor
public final class ModelStore: ObservableObject {
    public let backend: SessionBackend
    @Published public private(set) var state = ModelState()
    /// The backend stopped retrying on its own (see `RetryPolicy`); `backend.reconnectNow()` asks again.
    @Published public private(set) var retryPaused = false
    @Published public private(set) var hello: Hello?
    @Published public private(set) var connection = ConnectionState.idle
    public var isConnected: Bool { connection.isConnected }
    /// Called for every model change, after `state` is updated (AppKit observers that don't use Combine).
    public var onChange: (() -> Void)?
    public var onBell: ((PaneID) -> Void)?
    /// The daemon's settings as of its last `settings` event (fetch them first with `backend.getSettings()`).
    @Published public private(set) var settings: DaemonSettings?
    /// The machine's settings changed, from any client.
    public var onSettings: ((DaemonSettings) -> Void)?
    /// The machine's login service as last fetched or announced (`loadService()`, `service` events).
    @Published public private(set) var service: DaemonService?
    public var onService: ((DaemonService) -> Void)?
    /// An agent changed state: the pane, its previous info and its new one.
    public var onAgentChange: ((PaneID, AgentInfo?, AgentInfo?) -> Void)?
    /// An agent's attention was resolved/cleared (`agent.resolved`, clothod 0.1.34). Clients clear
    /// any delivered notification for `(machine, pane)` immediately.
    public var onAgentResolved: ((PaneID, UInt64?) -> Void)?
    /// Hook installation status as last fetched or announced (`loadHooks()`, `hooks` events).
    @Published public private(set) var hooks: [AgentHookStatus]?
    public var onHooks: ((HooksMutationResult) -> Void)?
    /// A hooked agent turn finalized (`agent.turn`, clothod 0.1.35).
    public var onAgentTurn: ((PaneID, AgentTurn) -> Void)?
    /// The last lines of a pane's screen arrived (`SessionEvent.peek`, after `backend.peekSubscribe`).
    /// Peeks aren't model: `state` doesn't change and `onChange` isn't called.
    public var onPeek: ((PaneID, [String]) -> Void)?
    /// Privacy-safe daemon telemetry as last fetched (`loadHealth()`, clothod 0.1.36).
    @Published public private(set) var health: DaemonHealth?

    /// Whether `state` is the live model, or a saved one shown until the daemon sends its own.
    public enum Phase: Equatable, Sendable { case saved, live }
    @Published public private(set) var phase = Phase.live
    public var isSaved: Bool { phase == .saved }
    /// What `restore` loaded, while `phase` is `.saved`.
    public private(set) var saved: CachedMachineState?
    /// When the connection last dropped; nil while it's up or before it ever was.
    private var lostAt: Date?

    private var sinks: [PaneID: [ObjectIdentifier: WeakSink]] = [:]
    /// Ref-counted active backend subscribers per pane so closing or hiding one window never unsubscribes
    /// a pane still displayed in another window.
    private var activeSubscribers: [PaneID: [ObjectIdentifier: WeakSink]] = [:]
    private var task: Task<Void, Never>?

    /// A focus shown before the daemon confirmed it (`focus(_:)`): re-applied to the daemon's states until
    /// one has it, the request fails, or `until` passes.
    private var localFocus: (target: FocusTarget, focus: Focus, until: Date)?
    /// The daemon's own focus and active tabs, to go back to when a focus request fails.
    private var daemonFocus: (focus: Focus, activeTabs: [WorkspaceID: TabID?])?
    /// How long a local focus waits for the daemon; after a successful reply, `localFocusGrace`.
    public static var localFocusTimeout: TimeInterval = 3
    public static var localFocusGrace: TimeInterval = 0.5

    /// Moves shown before the daemon confirmed them (`move(_:)`), oldest first: re-applied to the daemon's
    /// states until their reply plus `localFocusGrace`, or `localFocusTimeout`. Re-applying a move the daemon
    /// already made changes nothing, so a state with it in is safe to apply it to again.
    private var localMoves: [(id: Int, move: MoveRequest, until: Date)] = []
    private var nextLocalMove = 0
    /// The daemon's latest state, before local moves and focus: what a refused move goes back to.
    private var daemonState: ModelState?

    public init(backend: SessionBackend) {
        self.backend = backend
    }

    /// Starts consuming events and connects the backend.
    public func start() async throws {
        if task == nil {
            let events = backend.events
            task = Task { [weak self] in
                for await event in events {
                    self?.apply(event)
                }
            }
        }
        try await backend.start()
    }

    /// Fetches the daemon's settings into `settings` (events keep them current afterwards).
    @discardableResult
    public func loadSettings() async throws -> DaemonSettings {
        let loaded = try await backend.getSettings()
        settings = loaded
        return loaded
    }

    /// Changes the daemon's settings and keeps `settings` in step with the reply.
    @discardableResult
    public func changeSettings(_ change: DaemonSettings.Change) async throws -> DaemonSettings {
        let changed = try await backend.setSettings(change)
        settings = changed
        return changed
    }

    /// Fetches the login service's status into `service`.
    @discardableResult
    public func loadService() async throws -> DaemonService {
        let loaded = try await backend.serviceStatus()
        service = loaded
        return loaded
    }

    /// Turns start at login on or off, and keeps `service` in step with the reply.
    @discardableResult
    public func setStartsAtLogin(_ on: Bool) async throws -> DaemonService {
        let result = try await (on ? backend.installService() : backend.uninstallService())
        service = result
        return result
    }

    /// Reports structured user presence (`client.presence`, clothod 0.1.34).
    public func sendPresence(state: PresenceState, focusedPanes: [PaneID] = [], deviceID: String? = nil) async throws {
        try await backend.sendPresence(state: state, focusedPanes: focusedPanes, deviceID: deviceID)
    }

    /// Updates notification policy (`notify.set`, clothod 0.1.34) for machine, workspace, or pane.
    @discardableResult
    public func setNotifyPolicy(scope: NotifyScope, id: UInt64? = nil, mode: NotifyMode?? = nil,
                                watchOnce: Bool? = nil, snoozeUntil: Double?? = nil) async throws -> NotifyPolicyResult {
        try await backend.setNotifyPolicy(scope: scope, id: id, mode: mode, watchOnce: watchOnce, snoozeUntil: snoozeUntil)
    }

    /// Fetches the privacy-safe push/alert decision log (`push.log`, clothod 0.1.34).
    public func pushLog(limit: Int? = nil) async throws -> PushDecisionLog {
        try await backend.pushLog(limit: limit)
    }

    /// Fetches hook statuses into `hooks`.
    @discardableResult
    public func loadHooks() async throws -> [AgentHookStatus] {
        let loaded = try await backend.hooksStatus()
        hooks = loaded
        return loaded
    }

    /// Installs hooks for the given agents and updates `hooks`. nil is clothod 0.1.38's list
    /// (`AgentKind.hookable`); against an older daemon pass the agents from `loadHooks()`, and never
    /// `gemini`.
    @discardableResult
    public func installHooks(agents: [String]? = nil) async throws -> HooksMutationResult {
        let result = try await backend.hooksInstall(agents: agents)
        hooks = result.agents
        return result
    }

    /// Uninstalls hooks for the given agents and updates `hooks`. nil is clothod 0.1.38's list
    /// (`AgentKind.hookable`); against an older daemon pass the agents from `loadHooks()`.
    @discardableResult
    public func uninstallHooks(agents: [String]? = nil) async throws -> HooksMutationResult {
        let result = try await backend.hooksUninstall(agents: agents)
        hooks = result.agents
        return result
    }

    /// Fetches structured turns for `pane` (`agent.turns`, clothod 0.1.35).
    public func agentTurns(_ pane: PaneID, limit: Int? = nil, sinceTurn: UInt64? = nil) async throws -> AgentTurnsResult {
        try await backend.agentTurns(pane, limit: limit, sinceTurn: sinceTurn)
    }

    /// Fetches recent OSC 133 command marks for `pane` (`pane.commands`, clothod 0.1.35).
    public func paneCommands(_ pane: PaneID, limit: Int? = nil) async throws -> PaneCommandsResult {
        try await backend.paneCommands(pane, limit: limit)
    }

    /// Fetches plain-text output of one OSC 133 command (`pane.command_output`, clothod 0.1.35).
    public func paneCommandOutput(_ pane: PaneID, index: UInt64? = nil) async throws -> CommandOutput {
        try await backend.paneCommandOutput(pane, index: index)
    }

    /// Fetches recent commits for `pane`'s git repository (`git.commits`, clothod 0.1.35).
    public func gitCommits(_ pane: PaneID, limit: Int? = nil) async throws -> GitCommitsResult {
        try await backend.gitCommits(pane, limit: limit)
    }

    /// Lists git worktrees for `pane`'s repository (`worktree.list`, clothod 0.1.35).
    public func worktreeList(_ pane: PaneID) async throws -> [WorktreeInfo] {
        try await backend.worktreeList(pane)
    }

    /// Removes a git worktree (`worktree.remove`, clothod 0.1.35).
    public func worktreeRemove(_ pane: PaneID, path: String, force: Bool = false) async throws -> WorktreeRemoveResult {
        try await backend.worktreeRemove(pane, path: path, force: force)
    }

    /// Searches across all panes on this machine (`pane.search_all`, clothod 0.1.35).
    public func searchAllPanes(query: String, regex: Bool = false, caseSensitive: Bool = false,
                               limit: Int? = nil) async throws -> SearchAllResult {
        try await backend.searchAllPanes(query: query, regex: regex, caseSensitive: caseSensitive, limit: limit)
    }

    /// Fetches privacy-safe daemon telemetry (`daemon.health`, clothod 0.1.36) into `health`.
    @discardableResult
    public func loadHealth() async throws -> DaemonHealth {
        let loaded = try await backend.daemonHealth()
        health = loaded
        return loaded
    }

    public func stop() {
        task?.cancel()
        task = nil
        backend.stop()
    }

    // MARK: Saved state

    /// Shows a saved model until the daemon's arrives: `state` becomes the saved one and `phase`
    /// `.saved`. The first `state` from the daemon replaces it whole (no merge) and makes it `.live`,
    /// without `onAgentChange` calls, as on any first load. Ignored once live data has arrived, and for
    /// caches of another format.
    public func restore(_ cached: CachedMachineState) {
        guard cached.format == CachedMachineState.currentFormat, phase == .saved || state.rev == 0 && state.workspaces.isEmpty else { return }
        saved = cached
        state = cached.state
        phase = .saved
        onChange?()
    }

    /// The model to save: the live one with `lastSeen` now (or when the connection dropped), or, while
    /// still showing a saved one, that one unchanged.
    public func cacheSnapshot(now: Date = Date()) -> CachedMachineState {
        if phase == .saved, let saved { return saved }
        return CachedMachineState(state: state, lastSeen: isConnected ? now : (lostAt ?? now), daemonVersion: hello?.version,
                                  instance: hello?.instance, featureNames: hello?.featureNames ?? [])
    }

    /// The daemon's features: live once connected, else those saved with the model.
    public var features: Set<Hello.Feature> { hello?.features ?? saved?.features ?? [] }

    // MARK: Focus

    /// Focuses `target` now, in `state` (by the daemon's rules, `ModelState.focusing`), and in the daemon.
    /// A click shows on the frame it happens in rather than after a round trip; the daemon's state then
    /// confirms it. States that arrive before the daemon has it (older changes, still in flight) keep the
    /// local focus. If the daemon refuses, the daemon's focus comes back and the error is thrown.
    /// The pane got the user's focus on this client: it takes this client's viewport
    /// (`SessionBackend.focusPane`, feature `pane.focus`; nothing on older daemons).
    public func focusPane(_ pane: PaneID) async throws {
        try await backend.focusPane(pane)
    }

    public func focus(_ target: FocusTarget) async throws {
        showFocus(target)
        try await sendFocus(target)
    }

    /// Focuses `target`. When `clientOnly` is true (`sync.delta`, clothod 0.1.36), updates only this
    /// client's decoupled focus on the daemon without mutating shared `state.focus`.
    @discardableResult
    public func focus(_ target: FocusTarget, clientOnly: Bool) async throws -> Focus? {
        if clientOnly {
            return try await backend.focus(target, clientOnly: true)
        }
        try await focus(target)
        return state.focus
    }

    /// The local half of `focus(_:)`: `state` shows the focus at once (synchronously, with `onChange`).
    /// Follow it with `sendFocus(_:)`. Returns whether the target is in the model.
    @discardableResult
    public func showFocus(_ target: FocusTarget) -> Bool {
        guard phase == .live, let shown = state.focusing(target) else { return false }
        if localFocus == nil { daemonFocus = (state.focus, Self.activeTabs(state)) }
        localFocus = (target, shown.focus, Date().addingTimeInterval(Self.localFocusTimeout))
        if shown != state {
            state = shown
            onChange?()
        }
        return true
    }

    /// The daemon's half of `focus(_:)`.
    public func sendFocus(_ target: FocusTarget) async throws {
        do {
            try await backend.focus(target)
            // The daemon has it. Its state may already be here (then this was cleared), or be on its way.
            if let local = localFocus, local.target == target {
                localFocus!.until = min(local.until, Date().addingTimeInterval(Self.localFocusGrace))
            }
        } catch {
            if let local = localFocus, local.target == target {
                localFocus = nil
                if let daemon = daemonFocus {
                    state.focus = daemon.focus
                    for (index, workspace) in state.workspaces.enumerated() {
                        if let tab = daemon.activeTabs[workspace.id] { state.workspaces[index].activeTab = tab }
                    }
                    onChange?()
                }
            }
            throw error
        }
    }

    // MARK: Moves

    /// Moves a workspace or tab now, in `state` (by the daemon's rules, `ModelState.moving`), and in the
    /// daemon: a drop shows on the frame it happens in. States that arrive before the daemon has it keep
    /// the move. If the daemon refuses, the daemon's state comes back and the error is thrown.
    public func move(_ move: MoveRequest) async throws {
        // A pane move or tab join shows with the daemon's state event, which carries the new split's id.
        if move.isDaemonOnly { return try await backend.move(move) }
        guard let id = showMove(move) else { throw BackendError(code: "not_found", message: "nothing to move: \(move)") }
        try await sendMove(move, id: id)
    }

    /// The local half of `move(_:)`: `state` shows it at once (with `onChange`). Returns its id for
    /// `sendMove`, or nil when it isn't in the model.
    @discardableResult
    public func showMove(_ move: MoveRequest) -> Int? {
        guard phase == .live, let moved = state.moving(move) else { return nil }
        nextLocalMove += 1
        localMoves.append((nextLocalMove, move, Date().addingTimeInterval(Self.localFocusTimeout)))
        if moved != state {
            state = moved
            onChange?()
        }
        return nextLocalMove
    }

    /// The daemon's half of `move(_:)`.
    public func sendMove(_ move: MoveRequest, id: Int) async throws {
        do {
            try await backend.move(move)
            if let index = localMoves.firstIndex(where: { $0.id == id }) {
                localMoves[index].until = min(localMoves[index].until, Date().addingTimeInterval(Self.localFocusGrace))
            }
        } catch {
            localMoves.removeAll { $0.id == id }
            if var shown = daemonState {
                for local in localMoves { shown = shown.moving(local.move) ?? shown }
                if let local = localFocus, let focused = shown.focusing(local.target) { shown = focused }
                state = shown
                onChange?()
            }
            throw error
        }
    }

    /// Whether a move is shown that the daemon hasn't confirmed yet.
    public var isMoveLocal: Bool { !localMoves.isEmpty }

    /// Whether `state.focus` is a local one the daemon hasn't confirmed yet.
    public var isFocusLocal: Bool { localFocus != nil }

    private static func activeTabs(_ state: ModelState) -> [WorkspaceID: TabID?] {
        Dictionary(state.workspaces.map { ($0.id, $0.activeTab) }, uniquingKeysWith: { a, _ in a })
    }

    public func register(_ sink: PaneDataSink, for pane: PaneID) {
        var list = sinks[pane] ?? [:]
        list[ObjectIdentifier(sink)] = WeakSink(sink)
        sinks[pane] = list
    }

    public func unregister(_ pane: PaneID) {
        sinks[pane] = nil
        activeSubscribers[pane] = nil
    }

    /// Unregisters one specific sink for `pane` (preserving any other window's sink viewing the same pane).
    public func unregister(_ sink: PaneDataSink, for pane: PaneID) {
        let id = ObjectIdentifier(sink)
        if var list = sinks[pane] {
            list.removeValue(forKey: id)
            sinks[pane] = list.isEmpty ? nil : list
        }
        if var subs = activeSubscribers[pane] {
            subs.removeValue(forKey: id)
            activeSubscribers[pane] = subs.isEmpty ? nil : subs
        }
    }

    /// Records that `sink` holds an active live backend subscription for `pane`.
    public func beginSubscription(for pane: PaneID, by sink: PaneDataSink) {
        var subs = activeSubscribers[pane] ?? [:]
        subs = subs.filter { $0.value.sink != nil }
        subs[ObjectIdentifier(sink)] = WeakSink(sink)
        activeSubscribers[pane] = subs
    }

    /// Releases `sink`'s live backend subscription for `pane`. Returns `true` only when no other live
    /// subscriber remains for `pane`, signalling the caller to send `backend.unsubscribe(pane)`.
    @discardableResult
    public func endSubscription(for pane: PaneID, by sink: PaneDataSink) -> Bool {
        var subs = activeSubscribers[pane] ?? [:]
        subs.removeValue(forKey: ObjectIdentifier(sink))
        subs = subs.filter { $0.value.sink != nil }
        activeSubscribers[pane] = subs.isEmpty ? nil : subs
        return subs.isEmpty
    }

    /// Number of live active subscribers currently viewing `pane`.
    public func activeSubscriberCount(for pane: PaneID) -> Int {
        guard var subs = activeSubscribers[pane] else { return 0 }
        subs = subs.filter { $0.value.sink != nil }
        activeSubscribers[pane] = subs.isEmpty ? nil : subs
        return subs.count
    }

    private func notifySinks(for pane: PaneID, _ body: (PaneDataSink) -> Void) {
        guard var list = sinks[pane] else { return }
        var dead: [ObjectIdentifier] = []
        for (id, weakSink) in list {
            if let sink = weakSink.sink {
                body(sink)
            } else {
                dead.append(id)
            }
        }
        if !dead.isEmpty {
            for id in dead { list.removeValue(forKey: id) }
            sinks[pane] = list.isEmpty ? nil : list
        }
    }

    private func notifyAllSinks(_ body: (PaneDataSink) -> Void) {
        for pane in Array(sinks.keys) {
            notifySinks(for: pane, body)
        }
    }

    func apply(_ event: SessionEvent) {
        switch event {
        case .connected(let newHello):
            // A new holder means new shells; pane IDs may be reused, so every sink starts over. That
            // includes panes shown from a saved model of another instance.
            if let previous = hello?.instance ?? (phase == .saved ? saved?.instance : nil), previous != newHello.instance {
                notifyAllSinks { $0.paneReset() }
            }
            hello = newHello
            connection = .connected
            retryPaused = false
            lostAt = nil
            onChange?()
        case .disconnected(let reason):
            if connection.isConnected { lostAt = Date() }
            localFocus = nil
            localMoves.removeAll()
            connection = .reconnecting(reason)
            retryPaused = false
            onChange?()
        case .progress(let step):
            connection = .connecting(step)
            retryPaused = false
            onChange?()
        case .retryPaused(let reason):
            connection = .reconnecting(reason)
            retryPaused = true
            onChange?()
        case .state(var newState):
            daemonState = newState
            let now = Date()
            localMoves.removeAll { now >= $0.until }
            for local in localMoves { newState = newState.moving(local.move) ?? newState }
            if let local = localFocus {
                daemonFocus = (newState.focus, Self.activeTabs(newState))
                if newState.focus == local.focus || Date() >= local.until {
                    localFocus = nil
                } else if let shown = newState.focusing(local.target) {
                    newState = shown
                } else {
                    localFocus = nil
                }
            }
            state = newState
            if phase == .saved {
                phase = .live
                saved = nil
            }
            onChange?()
        case .focusChanged(let rev, let focus):
            guard phase == .live, rev >= state.rev else { return }
            if var ds = daemonState {
                Self.applyFocusDelta(focus, rev: rev, to: &ds)
                daemonState = ds
            }
            var updated = state
            Self.applyFocusDelta(focus, rev: rev, to: &updated)
            if let local = localFocus {
                daemonFocus = (focus, Self.activeTabs(daemonState ?? updated))
                if focus == local.focus || Date() >= local.until {
                    localFocus = nil
                } else if let shown = updated.focusing(local.target) {
                    updated = shown
                } else {
                    localFocus = nil
                }
            }
            state = updated
            onChange?()
        case .layoutDelta(let rev, let workspaceID, let tabID, let layout):
            guard phase == .live, rev >= state.rev else { return }
            if var ds = daemonState {
                Self.applyLayoutDelta(workspace: workspaceID, tab: tabID, layout: layout, rev: rev, to: &ds)
                daemonState = ds
            }
            var updated = state
            Self.applyLayoutDelta(workspace: workspaceID, tab: tabID, layout: layout, rev: rev, to: &updated)
            state = updated
            onChange?()
        case .pane(let pane, let rev):
            // While a saved model shows, changes to the live one it doesn't have yet are dropped: the
            // daemon's whole state follows.
            guard phase == .live else { return }
            if let index = state.panes.firstIndex(where: { $0.id == pane.id }) {
                let before = state.panes[index].agent
                state.panes[index] = pane
                if before != pane.agent { onAgentChange?(pane.id, before, pane.agent) }
            } else {
                state.panes.append(pane)
            }
            state.rev = max(state.rev, rev)
            onChange?()
        case .bell(let pane):
            onBell?(pane)
        case .settings(let new):
            settings = new
            onSettings?(new)
        case .service(let new):
            service = new
            onService?(new)
        case .clipboard(let pane, let text, let selection):
            notifySinks(for: pane) { $0.paneClipboard(text: text, selection: selection) }
        case .subscribed(let pane, let subscription):
            notifySinks(for: pane) { $0.paneSubscribed(subscription) }
        case .output(let pane, let seq, let bytes):
            notifySinks(for: pane) { $0.paneOutput(seq: seq, bytes: bytes) }
        case .snapshot(let pane, let seq, let cols, let rows, let bytes):
            notifySinks(for: pane) { $0.paneSnapshot(seq: seq, cols: cols, rows: rows, bytes: bytes) }
        case .resized(let pane, let cols, let rows, let seq):
            notifySinks(for: pane) { $0.paneResized(cols: cols, rows: rows, seq: seq) }
        case .resync(let pane):
            notifySinks(for: pane) { $0.paneResync() }
        case .agent(let pane, let agent):
            guard phase == .live else { return }
            guard let index = state.panes.firstIndex(where: { $0.id == pane }), state.panes[index].agent != agent else { return }
            let before = state.panes[index].agent
            state.panes[index].agent = agent
            onAgentChange?(pane, before, agent)
            onChange?()
        case .agentResolved(let pane, let attentionId):
            guard phase == .live else { return }
            onAgentResolved?(pane, attentionId)
        case .hooks(let mutation):
            hooks = mutation.agents
            onHooks?(mutation)
        case .agentTurn(let pane, let turn):
            guard phase == .live else { return }
            onAgentTurn?(pane, turn)
        case .peek(let pane, let lines):
            onPeek?(pane, lines)
        }
    }

    private static func applyFocusDelta(_ focus: Focus, rev: UInt64, to model: inout ModelState) {
        model.focus = focus
        if let wsID = focus.workspace, let w = model.workspaces.firstIndex(where: { $0.id == wsID }) {
            if let tabID = focus.tab {
                model.workspaces[w].activeTab = tabID
                if let paneID = focus.pane, let t = model.workspaces[w].tabs.firstIndex(where: { $0.id == tabID }) {
                    model.workspaces[w].tabs[t].activePane = paneID
                }
            }
        }
        model.rev = max(model.rev, rev)
    }

    private static func applyLayoutDelta(workspace workspaceID: WorkspaceID, tab tabID: TabID, layout: Layout,
                                         rev: UInt64, to model: inout ModelState) {
        if let w = model.workspaces.firstIndex(where: { $0.id == workspaceID }),
           let t = model.workspaces[w].tabs.firstIndex(where: { $0.id == tabID }) {
            model.workspaces[w].tabs[t].layout = layout
        }
        model.rev = max(model.rev, rev)
    }

    // MARK: Lookups

    public var focusedWorkspace: Workspace? { state.workspace(state.focus.workspace) ?? state.workspaces.first }

    public var focusedTab: Tab? {
        guard let workspace = focusedWorkspace else { return nil }
        return workspace.tabs.first { $0.id == state.focus.tab } ?? workspace.tabs.first
    }

    public var focusedPane: Pane? {
        guard let tab = focusedTab else { return nil }
        let id = tab.layout.contains(state.focus.pane ?? 0) ? state.focus.pane : tab.activePane
        return state.pane(id)
    }

    /// A tab's display name: its title, or else its active pane's title or folder.
    public func displayTitle(of tab: Tab) -> String {
        if let title = tab.title, !title.isEmpty { return title }
        let pane = state.pane(tab.activePane)
        if let title = pane?.displayTitle { return title }
        if let cwd = pane?.cwd { return (cwd as NSString).lastPathComponent }
        return "Shell"
    }
}

private struct WeakSink {
    weak var sink: PaneDataSink?
    init(_ sink: PaneDataSink) { self.sink = sink }
}
