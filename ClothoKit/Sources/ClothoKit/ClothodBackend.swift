import Darwin
import Foundation

/// The real backend: a client for clothod's protocol (docs/protocol.md) over a transport (the local
/// Unix socket, or `clothod bridge` over SSH).
///
/// One connection carries requests, replies, events and the data of subscribed panes. If it drops,
/// the backend reconnects on its own (the transport starts or installs the daemon if needed), checks
/// `instance`, and resubscribes every pane it was showing with the seq it had reached, so the daemon
/// replays what was missed or sends a snapshot.
public final class ClothodBackend: SessionBackend, @unchecked Sendable {
    public struct Configuration: Sendable {
        public var transport: ClothodTransport
        public var clientName: String
        /// Connection lifecycle messages, for the app's log.
        public var log: (@Sendable (String) -> Void)?
        /// One line per OUTPUT, SNAPSHOT and INPUT frame (pane, seq, length), for chasing stray input.
        public var trace: (@Sendable (String) -> Void)?
        /// When to give up retrying on its own (nil: retry forever, up to the transport's delay). Once it
        /// gives up it sends `retryPaused` and waits for `reconnectNow()`, which starts the count again.
        public var retry: RetryPolicy?

        public init(transport: ClothodTransport, clientName: String = "clotho", log: (@Sendable (String) -> Void)? = nil) {
            self.transport = transport
            self.clientName = clientName
            self.log = log
        }

        /// The local daemon's socket, starting the daemon with `startDaemon` when it isn't running.
        public init(socketPath: String = ClothodBackend.defaultSocketPath(), clientName: String = "clotho",
                    log: (@Sendable (String) -> Void)? = nil, startDaemon: (@Sendable () throws -> Void)? = nil) {
            self.init(transport: UnixSocketTransport(socketPath: socketPath, startDaemon: startDaemon), clientName: clientName, log: log)
        }
    }

    public static let protocolVersion = 1
    static let maxFrame = 16 << 20
    /// Wire frame type constant for `SNAPSHOT_ZSTD` (`T_SNAPSHOT_ZSTD = 6`, clothod 0.1.36).
    public static let snapshotZstdFrameType: UInt8 = 6
    /// Client opt-in features advertised in `hello`.
    /// Both `sync.delta` and `snapshot.zstd` (backed by offline pure-C `ClothoZstd`) are enabled.
    public static let clientHelloFeatures: [String] = [
        Hello.Feature.syncDelta.rawValue,
        Hello.Feature.snapshotZstd.rawValue,
    ]

    enum FrameType: UInt8 {
        case json = 1, output = 2, input = 3, snapshot = 4, fileData = 5, snapshotZstd = 6
    }

    /// Where clothod listens: `$CLOTHOD_RUNTIME_DIR/clothod.sock`, else `$TMPDIR/clothod/clothod.sock`,
    /// falling back to `/tmp/clothod-<uid>/` when that path is too long for a socket (as clothod does).
    public static func defaultSocketPath(runtimeDir: String? = nil) -> String {
        let env = ProcessInfo.processInfo.environment
        if let dir = runtimeDir ?? env["CLOTHOD_RUNTIME_DIR"] { return (dir as NSString).appendingPathComponent("clothod.sock") }
        let tmp = env["TMPDIR"] ?? NSTemporaryDirectory()
        let path = ((tmp as NSString).appendingPathComponent("clothod") as NSString).appendingPathComponent("clothod.sock")
        if path.utf8.count < 100 { return path }
        return "/tmp/clothod-\(getuid())/clothod.sock"
    }

    public let configuration: Configuration
    public let events: AsyncStream<SessionEvent>
    private let continuation: AsyncStream<SessionEvent>.Continuation

    // Guarded by `lock`.
    private let lock = NSLock()
    private var connection: ByteStream?
    private var nextRequestID = 1
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    private var instance: String?
    private var stopped = false
    private var reconnecting = false
    /// Panes this client shows, with what it asked for, so a reconnect can resubscribe them.
    private var subscriptions: [PaneID: (scrollback: Int?, viewport: Size?)] = [:]
    /// How far each subscribed pane's stream has been delivered.
    private var deliveredSeq: [PaneID: UInt64] = [:]

    /// Open fs.read/fs.write streams by daemon stream id (ClothodFiles.swift).
    var fileStreams: [UInt64: FileStream] = [:]
    /// Run on the read thread with a request's result, before its caller resumes, so a stream is
    /// registered before any of its frames are handled.
    private var replyHooks: [Int: (Any) -> Void] = [:]
    /// The latest hello, for `supportsFiles` and `homeDirectory`.
    var lastHello: Hello?
    /// The colours this client shows panes in, sent after every hello (`setTerminalColors`).
    private var terminalColors: TerminalColors?
    /// The peek subscription the app asked for (`peekSubscribe`), sent again after every hello.
    private var peekSubscription: (panes: [PaneID]?, lines: Int)?
    /// Counts every change to `peekSubscription`, so a reply to an older one is told apart.
    private var peekGeneration = 0

    private let writeQueue = PriorityWriteQueue(label: "clotho.clothod.write")

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        (events, continuation) = AsyncStream.makeStream(of: SessionEvent.self)
    }

    deinit { stop() }

    // MARK: Lifecycle

    public func start() async throws {
        locked { stopped = false }
        do {
            try await connect()
        } catch {
            // The first attempt failed: report it, and keep trying in the background like any reconnect.
            let retry: Bool = locked {
                guard !stopped, !reconnecting else { return false }
                reconnecting = true
                lastFailure = error.localizedDescription
                return true
            }
            if retry { Task { await reconnectLoop(failures: 1) } }
            throw error
        }
    }

    public func stop() {
        let (connection, waiting): (ByteStream?, [CheckedContinuation<Any, Error>]) = locked {
            stopped = true
            defer {
                self.connection = nil
                pending.removeAll()
                subscribeRequests.removeAll()
                replyHooks.removeAll()
            }
            return (self.connection, Array(pending.values))
        }
        connection?.close()
        writeQueue.clearPending()
        // Requests in flight would otherwise wait forever: the closed connection is no longer current.
        waiting.forEach { $0.resume(throwing: BackendError(code: "disconnected", message: "the backend was stopped")) }
        failFileStreams(BackendError(code: "disconnected", message: "the backend was stopped"))
    }

    /// Remembers the colours panes show in, and sends them (`client.colors`) now if connected to a daemon
    /// that has the feature; `connect()` sends them after every hello.
    public func setTerminalColors(_ colors: TerminalColors?) {
        let send: Bool = locked {
            guard terminalColors != colors else { return false }
            terminalColors = colors
            return connection != nil && lastHello?.features.contains(.clientColors) == true
        }
        guard send else { return }
        Task { [weak self] in
            do { _ = try await self?.request("client.colors", ["colors": colors.map { $0.json } ?? NSNull()]) } catch {
                self?.configuration.log?("client.colors failed: \(error)")
            }
        }
    }

    /// Drops the current connection and reconnects right away, skipping any backoff wait. For after
    /// sleep or a network change, when a remote link is likely dead but hasn't timed out yet.
    public func reconnectNow() {
        let current: ByteStream? = locked {
            skipBackoff = true
            return connection
        }
        current?.close()
    }

    /// A file stream that the daemon owes data, acks or fs.done for this long fails with `stalled`
    /// and drops the connection (0 turns it off).
    public var fileStallTimeout: TimeInterval {
        get { locked { _fileStallTimeout } }
        set { locked { _fileStallTimeout = newValue } }
    }
    private var _fileStallTimeout: TimeInterval = 60

    private var skipBackoff = false
    /// Why the first connect failed, for a pause right after it.
    private var lastFailure = ""
    private var lastReceived = Date.distantPast
    /// Number of `T_SNAPSHOT_ZSTD` (type 6) frames successfully decompressed on this backend (test visibility).
    var zstdSnapshotCount: Int { locked { _zstdSnapshotCount } }
    private var _zstdSnapshotCount = 0

    /// A link can stall silently (a sleeping network, a wedged SSH connection), so when nothing has
    /// arrived for `interval`, ping; if no reply comes in twice that, drop the connection, which starts a
    /// reconnect. Over SSH that's 15 s and 30 s (clothod's recommendation).
    private func startHeartbeat(for stream: ByteStream, every interval: TimeInterval) {
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, self.locked({ self.connection === stream }) else { return }
                let quiet = Date().timeIntervalSince(self.locked { self.lastReceived })
                guard quiet >= interval else { continue }
                // clothod writes replies ahead of file data, so a busy transfer doesn't delay the answer.
                let answered = await self.answersWithin(interval * 2) { try await self.ping() }
                guard self.locked({ self.connection === stream }) else { return }
                if !answered {
                    self.configuration.log?("no answer from \(self.configuration.transport.name) in \(Int(interval * 2)) s; reconnecting")
                    stream.close()
                    return
                }
            }
        }
    }

    /// `ping`, or `state.get` from daemons that predate it.
    private func ping() async throws -> Any {
        do {
            return try await request("ping", nil)
        } catch let error as BackendError where error.code == "unknown_method" {
            return try await request("state.get", nil)
        }
    }

    private func answersWithin(_ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> Any) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await operation()) != nil }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    private func connect() async throws {
        let transport = configuration.transport
        let continuation = continuation
        // Opening may block (starting a daemon, running ssh, installing), so it runs off the caller's thread.
        let stream = try await Task.detached {
            try transport.open(progress: { continuation.yield(.progress($0)) })
        }.value
        locked {
            self.connection = stream
            lastReceived = Date()
        }
        let parser = FrameParser()
        stream.startReading(onData: { [weak self] bytes in
            self?.locked { self?.lastReceived = Date() }
            return parser.append(bytes) { type, body in self?.handle(type: type, body: body) }
        }, onClose: { [weak self, weak stream] reason in
            guard let self, let stream else { return }
            self.connectionClosed(stream, reason: reason)
        })
        if let interval = transport.heartbeatInterval { startHeartbeat(for: stream, every: interval) }

        let reply = try await request("hello", [
            "protocol": Self.protocolVersion,
            "client": configuration.clientName,
            "features": Self.clientHelloFeatures,
        ])
        let hello = try Self.decode(Hello.self, from: reply)
        let resubscribe: [(PaneID, UInt64?, Int?, Size?)] = locked {
            if instance != hello.instance {
                // A fresh holder: new shells, and pane IDs may be reused. Nothing we delivered still applies.
                deliveredSeq.removeAll()
            }
            instance = hello.instance
            lastHello = hello
            continuation.yield(.connected(hello))
            return subscriptions.map { ($0.key, deliveredSeq[$0.key], $0.value.scrollback, $0.value.viewport) }
        }
        configuration.log?("connected to clothod \(hello.version) pid \(hello.pid ?? 0) instance \(hello.instance)")
        // Before any pane is subscribed again, so apps that ask get this client's colours from the start.
        if hello.features.contains(.clientColors), let colors = locked({ terminalColors }) {
            do { _ = try await request("client.colors", ["colors": colors.json]) } catch {
                configuration.log?("client.colors failed: \(error)")
            }
        }
        _ = try await request("events.subscribe", nil)
        for (pane, have, scrollback, viewport) in resubscribe {
            do {
                let subscription = try await subscribe(pane, haveSeq: have, scrollback: scrollback, viewport: viewport)
                configuration.log?("resubscribed pane \(pane) from \(have.map(String.init) ?? "nothing"): \(subscription.mode) at \(subscription.seq)")
            } catch {
                configuration.log?("resubscribing pane \(pane) failed: \(error)")
            }
        }
        // A new connection has no peek subscription: send the app's again. Its lines come as `peek` events.
        if hello.features.contains(.peek),
           let peek = locked({ peekSubscription.map { (panes: $0.panes, lines: $0.lines, generation: peekGeneration) } }) {
            do {
                _ = try await sendPeekSubscription(panes: peek.panes, lines: peek.lines, generation: peek.generation)
            } catch {
                configuration.log?("peek.subscribe after reconnecting failed: \(error)")
            }
        }
    }

    private func connectionClosed(_ closed: ByteStream, reason: String) {
        let (failed, cleared): ([CheckedContinuation<Any, Error>], Bool) = locked {
            guard connection === closed else { return ([], false) }
            connection = nil
            defer {
                pending.removeAll()
                replyHooks.removeAll()
            }
            return (Array(pending.values), true)
        }
        if cleared { writeQueue.clearPending() }
        failed.forEach { $0.resume(throwing: BackendError(code: "disconnected", message: reason)) }
        failFileStreams(BackendError(code: "disconnected", message: reason))
        let shouldReconnect: Bool = locked {
            guard !stopped, !reconnecting else { return false }
            reconnecting = true
            continuation.yield(.disconnected(reason))
            return true
        }
        guard shouldReconnect else { return }
        configuration.log?("disconnected: \(reason)")
        Task { await reconnectLoop() }
    }

    /// Retries with a growing delay, up to the transport's limit; `reconnectNow()` cuts a wait short. With a
    /// `retry` limit, it stops after that many failures in a row and waits for `reconnectNow()`. `failures`:
    /// the attempts that already failed (the first connect's, from `start`).
    private func reconnectLoop(failures startFailures: Int = 0) async {
        let policy = configuration.retry ?? RetryPolicy(limit: nil, firstDelay: 0.1, maxDelay: configuration.transport.maxReconnectDelay)
        var failures = startFailures
        if failures > 0 { _ = await waitBeforeRetry(after: failures, policy: policy, reason: lastFailure) }
        while !locked({ stopped }) {
            do {
                try await connect()
                // A drop between connecting and here was ignored (a reconnect was in progress), so check.
                let droppedMeanwhile: Bool = locked {
                    if connection == nil, !stopped { return true }
                    reconnecting = false
                    return false
                }
                if droppedMeanwhile { continue }
                return
            } catch {
                configuration.log?("reconnect to \(configuration.transport.name) failed: \(error.localizedDescription)")
                locked { connection }?.close()
                continuation.yield(.disconnected(error.localizedDescription))
                failures += 1
                if await !waitBeforeRetry(after: failures, policy: policy, reason: error.localizedDescription) { failures = 0 }
            }
        }
        locked { reconnecting = false }
    }

    /// Waits as `policy` says after `failures` failures in a row, cut short by `reconnectNow()` or `stop()`.
    /// Past the limit it pauses (`retryPaused`) until `reconnectNow()`, spawning nothing meanwhile, and
    /// returns false: the count starts again.
    private func waitBeforeRetry(after failures: Int, policy: RetryPolicy, reason: String) async -> Bool {
        let delay = policy.delay(afterFailures: failures)
        if delay == nil {
            configuration.log?("\(configuration.transport.name): \(failures) attempts failed; waiting to be asked to reconnect")
            continuation.yield(.retryPaused(reason))
        }
        let deadline = delay.map { Date().addingTimeInterval($0) } ?? .distantFuture
        while Date() < deadline, !locked({ skipBackoff || stopped }) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        locked { skipBackoff = false }
        return delay != nil
    }

    // MARK: Commands

    public func getState() async throws -> ModelState {
        try Self.decode(ModelState.self, from: try await request("state.get", nil))
    }

    public func createWorkspace(name: String?, spawn: SpawnOptions) async throws -> CreatedWorkspace {
        var params = Self.spawnParams(spawn)
        params["name"] = name
        return try Self.decode(CreatedWorkspace.self, from: try await request("workspace.create", params))
    }

    public func renameWorkspace(_ workspace: WorkspaceID, name: String) async throws {
        _ = try await request("workspace.rename", ["workspace": workspace, "name": name])
    }

    public func closeWorkspace(_ workspace: WorkspaceID) async throws {
        _ = try await request("workspace.close", ["workspace": workspace])
    }

    public func createTab(in workspace: WorkspaceID, spawn: SpawnOptions) async throws -> CreatedTab {
        var params = Self.spawnParams(spawn)
        params["workspace"] = workspace
        return try Self.decode(CreatedTab.self, from: try await request("tab.create", params))
    }

    /// `cwd` names the repository, so it must be there: checked here, before anything is sent.
    private static func worktreeParams(_ spawn: SpawnOptions, _ worktree: WorktreeRequest) throws -> [String: Any] {
        guard let cwd = spawn.cwd, !cwd.isEmpty else {
            throw BackendError(code: "bad_request", message: "a worktree needs the folder of its repository (cwd)")
        }
        var params = spawnParams(spawn)
        var request: [String: Any] = ["name": worktree.name]
        if let base = worktree.base { request["base"] = base }
        params["worktree"] = request
        return params
    }

    // No timeout on these two: the reply comes when the checkout is done, and git gets two minutes.
    public func createTab(in workspace: WorkspaceID, spawn: SpawnOptions, worktree: WorktreeRequest) async throws -> CreatedTab {
        var params = try Self.worktreeParams(spawn, worktree)
        params["workspace"] = workspace
        return try Self.decode(CreatedTab.self, from: try await request("tab.create", params))
    }

    public func createWorkspace(name: String?, spawn: SpawnOptions, worktree: WorktreeRequest) async throws -> CreatedWorkspace {
        var params = try Self.worktreeParams(spawn, worktree)
        params["name"] = name
        return try Self.decode(CreatedWorkspace.self, from: try await request("workspace.create", params))
    }

    public func gitChanges(_ pane: PaneID, limit: Int?) async throws -> GitChanges {
        var params: [String: Any] = ["pane": pane]
        if let limit { params["limit"] = limit }
        return try Self.decode(GitChanges.self, from: try await request("git.changes", params))
    }

    public func gitDiff(_ pane: PaneID, path: String, group: GitChangeGroup, oldPath: String?, context: Int?) async throws -> GitDiff {
        var params: [String: Any] = ["pane": pane, "path": path, "group": group.rawValue]
        if let oldPath { params["old_path"] = oldPath }
        if let context { params["context"] = context }
        return try Self.decode(GitDiff.self, from: try await request("git.diff", params))
    }

    // MARK: Peek

    /// Sets the one peek subscription. The reply's lines are yielded as `.peek` events as the reply is
    /// read, so they sit in the event stream ahead of every later `peek` event, and are returned too:
    /// apps draw from the events, so a reply can never overwrite a newer event. `lines` is brought into
    /// 1...8 here. Without the feature in the last hello (or before any hello) it throws
    /// `unknown_method`, and nothing is sent or kept. Otherwise the subscription is kept even when
    /// sending fails, and goes out after the next hello.
    public func peekSubscribe(panes: [PaneID]?, lines: Int) async throws -> [PanePeek] {
        let (clamped, generation): (Int, Int) = try locked {
            guard let features = lastHello?.features, features.contains(.peek) else {
                throw BackendError(code: "unknown_method", message: "this clothod can't peek at panes")
            }
            let maxLines = (features.contains(.agentTurns) || features.contains(.searchAll))
                ? PeekLines.maxLines : PeekLines.maxLegacyLines
            let clamped = min(max(lines, 1), maxLines)
            peekGeneration += 1
            peekSubscription = (panes, clamped)
            return (clamped, peekGeneration)
        }
        return try await sendPeekSubscription(panes: panes, lines: clamped, generation: generation)
    }

    /// Forgets the subscription first, so it isn't sent again whatever happens to the request, then
    /// ends it on the daemon. `peek` events still on their way are dropped.
    public func peekUnsubscribe() async throws {
        let (generation, hasPeek): (Int, Bool) = locked {
            peekGeneration += 1
            peekSubscription = nil
            return (peekGeneration, lastHello?.features.contains(.peek) == true)
        }
        guard hasPeek else { return }
        _ = try await request("peek.unsubscribe", nil)
        await settlePeek(after: generation)
    }

    private func sendPeekSubscription(panes: [PaneID]?, lines: Int, generation: Int) async throws -> [PanePeek] {
        var params: [String: Any] = ["lines": lines]
        if let panes { params["panes"] = panes }
        let continuation = continuation
        let reply = try await request("peek.subscribe", params, onReply: { [weak self] result in
            // On the read thread, before any later frame is handled. A reply to a subscription that has
            // been replaced or ended since says nothing the app still wants.
            guard let self, let peeks = try? Self.peeks(in: result) else { return }
            self.locked {
                guard self.peekGeneration == generation else { return }
                for peek in peeks { continuation.yield(.peek(peek.pane, lines: peek.lines)) }
            }
        })
        await settlePeek(after: generation)
        return try Self.peeks(in: reply)
    }

    /// Requests can pass each other on the way out (two callers, or a caller and a reconnect), so the
    /// daemon's last one may not be the latest. After each reply: when the subscription changed since
    /// that request was made, what is kept now is sent once more.
    private func settlePeek(after generation: Int) async {
        let (now, current) = locked { (peekGeneration, peekSubscription) }
        guard now != generation else { return }
        do {
            if let current {
                _ = try await sendPeekSubscription(panes: current.panes, lines: current.lines, generation: now)
            } else {
                _ = try await request("peek.unsubscribe", nil)
                await settlePeek(after: now)
            }
        } catch {
            configuration.log?("sending the peek subscription again failed: \(error)")
        }
    }

    private static func peeks(in reply: Any) throws -> [PanePeek] {
        try decode([PanePeek].self, from: (reply as? [String: Any])?["peeks"] ?? [Any]())
    }

    public func renameTab(_ tab: TabID, title: String?) async throws {
        _ = try await request("tab.rename", ["tab": tab, "title": title ?? NSNull()])
    }

    public func closeTab(_ tab: TabID) async throws {
        _ = try await request("tab.close", ["tab": tab])
    }

    public func split(_ pane: PaneID, direction: Direction, ratio: Double?, spawn: SpawnOptions) async throws -> CreatedSplit {
        var params = Self.spawnParams(spawn)
        params["pane"] = pane
        params["direction"] = direction.rawValue
        params["ratio"] = ratio
        return try Self.decode(CreatedSplit.self, from: try await request("pane.split", params))
    }

    public func closePane(_ pane: PaneID) async throws {
        _ = try await request("pane.close", ["pane": pane])
    }

    public func setRatio(_ split: SplitID, ratio: Double) async throws {
        _ = try await request("split.set_ratio", ["split": split, "ratio": ratio])
    }

    public func focus(_ target: FocusTarget) async throws {
        _ = try await focus(target, clientOnly: false)
    }

    @discardableResult
    public func focus(_ target: FocusTarget, clientOnly: Bool) async throws -> Focus? {
        var params: [String: Any]
        switch target {
        case .pane(let id): params = ["pane": id]
        case .tab(let id): params = ["tab": id]
        case .workspace(let id): params = ["workspace": id]
        }
        if clientOnly { params["client_only"] = true }
        let reply = try await request("focus", params)
        guard clientOnly else { return nil }
        return try? Self.decode(Focus.self, from: reply)
    }

    public func daemonHealth() async throws -> DaemonHealth {
        try Self.decode(DaemonHealth.self, from: try await request("daemon.health", nil))
    }

    public func subscribe(_ pane: PaneID, haveSeq: UInt64?, scrollback: Int?, viewport: Size?) async throws -> Subscription {
        locked { subscriptions[pane] = (scrollback, viewport) }
        var params: [String: Any] = ["pane": pane]
        params["have_seq"] = haveSeq
        params["scrollback"] = scrollback
        if let viewport { params["viewport"] = ["cols": viewport.cols, "rows": viewport.rows] }
        // The reply is turned into a `subscribed` event as it's read, ahead of the pane's first frame.
        return try Self.decode(Subscription.self, from: try await request("pane.subscribe", params, subscribing: pane))
    }

    public func unsubscribe(_ pane: PaneID) async throws {
        locked {
            subscriptions[pane] = nil
            deliveredSeq[pane] = nil
        }
        _ = try await request("pane.unsubscribe", ["pane": pane])
    }

    public func focusPane(_ pane: PaneID) async throws {
        guard locked({ lastHello?.features.contains(.paneFocus) == true }) else { return }
        _ = try await request("pane.focus", ["pane": pane])
    }

    public func clientActive() async throws {
        guard locked({ lastHello?.features.contains(.alerts) == true }) else { return }
        _ = try await request("client.active", nil)
    }

    public func sendPresence(state: PresenceState, focusedPanes: [PaneID] = [], deviceID: String? = nil) async throws {
        guard locked({ lastHello?.features.contains(.presence) == true }) else { return }
        var params: [String: Any] = ["state": state.rawValue, "focused_panes": focusedPanes]
        if let deviceID, !deviceID.isEmpty { params["device_id"] = deviceID }
        _ = try await request("client.presence", params)
    }

    @discardableResult
    public func setNotifyPolicy(scope: NotifyScope, id: UInt64? = nil, mode: NotifyMode?? = nil, watchOnce: Bool? = nil,
                                snoozeUntil: Double?? = nil) async throws -> NotifyPolicyResult {
        var params: [String: Any] = ["scope": scope.rawValue]
        if let id { params["id"] = id }
        if let mode { params["mode"] = mode?.rawValue ?? NSNull() }
        if let watchOnce { params["watch_once"] = watchOnce }
        if let snoozeUntil { params["snooze_until"] = snoozeUntil ?? NSNull() }
        return try Self.decode(NotifyPolicyResult.self, from: try await request("notify.set", params))
    }

    public func pushLog(limit: Int? = nil) async throws -> PushDecisionLog {
        let params: [String: Any]? = limit.map { ["limit": $0] }
        return try Self.decode(PushDecisionLog.self, from: try await request("push.log", params))
    }

    public func hooksStatus() async throws -> [AgentHookStatus] {
        let result = try await request("hooks.status", nil) as? [String: Any]
        return try Self.decode([AgentHookStatus].self, from: result?["agents"] ?? [Any]())
    }

    /// `agents: nil` sends clothod 0.1.38's list (`AgentKind.hookable`, with `antigravity`). Against an
    /// older daemon pass the agents its `hooks.status` named instead. Never pass `gemini`: it is retired
    /// (`AgentKind.retiredHookable`).
    public func hooksInstall(agents: [String]? = nil) async throws -> HooksMutationResult {
        let targets = agents ?? AgentHookStatus.supportedAgents
        return try Self.decode(HooksMutationResult.self, from: try await request("hooks.install", ["agents": targets]))
    }

    /// `agents: nil` sends clothod 0.1.38's list (`AgentKind.hookable`). Against an older daemon pass
    /// the agents its `hooks.status` named instead; `gemini` may be among them, to remove an old hook.
    public func hooksUninstall(agents: [String]? = nil) async throws -> HooksMutationResult {
        let targets = agents ?? AgentHookStatus.supportedAgents
        return try Self.decode(HooksMutationResult.self, from: try await request("hooks.uninstall", ["agents": targets]))
    }

    public func agentTurns(_ pane: PaneID, limit: Int? = nil, sinceTurn: UInt64? = nil) async throws -> AgentTurnsResult {
        var params: [String: Any] = ["pane": pane]
        if let limit { params["limit"] = limit }
        if let sinceTurn { params["since_turn"] = sinceTurn }
        return try Self.decode(AgentTurnsResult.self, from: try await request("agent.turns", params))
    }

    public func paneCommands(_ pane: PaneID, limit: Int? = nil) async throws -> PaneCommandsResult {
        var params: [String: Any] = ["pane": pane]
        if let limit { params["limit"] = limit }
        return try Self.decode(PaneCommandsResult.self, from: try await request("pane.commands", params))
    }

    public func paneCommandOutput(_ pane: PaneID, index: UInt64? = nil) async throws -> CommandOutput {
        var params: [String: Any] = ["pane": pane]
        if let index { params["index"] = index }
        return try Self.decode(CommandOutput.self, from: try await request("pane.command_output", params))
    }

    public func gitCommits(_ pane: PaneID, limit: Int? = nil) async throws -> GitCommitsResult {
        var params: [String: Any] = ["pane": pane]
        if let limit { params["limit"] = limit }
        return try Self.decode(GitCommitsResult.self, from: try await request("git.commits", params))
    }

    public func worktreeList(_ pane: PaneID) async throws -> [WorktreeInfo] {
        let result = try await request("worktree.list", ["pane": pane]) as? [String: Any]
        return try Self.decode([WorktreeInfo].self, from: result?["worktrees"] ?? [Any]())
    }

    public func worktreeRemove(_ pane: PaneID, path: String, force: Bool = false) async throws -> WorktreeRemoveResult {
        var params: [String: Any] = ["pane": pane, "path": path]
        if force { params["force"] = true }
        return try Self.decode(WorktreeRemoveResult.self, from: try await request("worktree.remove", params))
    }

    public func searchAllPanes(query: String, regex: Bool = false, caseSensitive: Bool = false,
                               limit: Int? = nil) async throws -> SearchAllResult {
        var params: [String: Any] = ["query": query, "regex": regex, "case_sensitive": caseSensitive]
        if let limit { params["limit"] = limit }
        return try Self.decode(SearchAllResult.self, from: try await request("pane.search_all", params))
    }

    public func setViewport(_ pane: PaneID, _ size: Size) async throws {
        locked { subscriptions[pane]?.viewport = size }
        _ = try await request("pane.viewport", ["pane": pane, "cols": size.cols, "rows": size.rows])
    }

    public func sendKeys(_ pane: PaneID, text: String?, keys: [String]) async throws {
        var params: [String: Any] = ["pane": pane, "keys": keys]
        params["text"] = text
        _ = try await request("pane.keys", params)
    }

    public func pushRegister(_ r: PushRegistration) async throws {
        var params: [String: Any] = ["device": r.device, "handle": r.handle, "key": r.key,
                                     "label": r.label, "relay": r.relay, "env": r.env]
        if let clearEnabled = r.clearEnabled { params["clear_enabled"] = clearEnabled }
        if let donePush = r.donePush { params["done_push"] = donePush.rawValue }
        _ = try await request("push.register", params)
    }

    public func pushUnregister(device: String) async throws {
        _ = try await request("push.unregister", ["device": device])
    }

    public func pushList() async throws -> [PushDevice] {
        let result = try await request("push.list", nil) as? [String: Any]
        return try Self.decode([PushDevice].self, from: result?["devices"] ?? [Any]())
    }

    public func pushTest(device: String) async throws {
        _ = try await request("push.test", ["device": device])
    }

    public func pushActivity(pane: PaneID, device: String, token: String, env: String?) async throws {
        var params: [String: Any] = ["pane": pane, "device": device, "token": token]
        params["env"] = env
        _ = try await request("push.activity", params)
    }

    public func pushActivityEnd(pane: PaneID, device: String) async throws {
        _ = try await request("push.activity_end", ["pane": pane, "device": device])
    }

    public func pushActivities() async throws -> [PushActivity] {
        let result = try await request("push.list", nil) as? [String: Any]
        return try Self.decode([PushActivity].self, from: result?["activities"] ?? [Any]())
    }

    public func ackAgent(_ pane: PaneID) async throws {
        _ = try await request("agent.ack", ["pane": pane])
    }

    public func move(_ move: MoveRequest) async throws {
        switch move {
        case .workspace(let id, let index):
            _ = try await request("workspace.move", ["workspace": id, "index": index])
        case .tab(let id, let workspace, let index, let focus):
            var params: [String: Any] = ["tab": id, "index": index]
            if let workspace { params["workspace"] = workspace }
            if focus { params["focus"] = true }
            _ = try await request("tab.move", params)
        case let .pane(pane, to, direction, ratio, focus):
            var params: [String: Any] = ["pane": pane, "to_pane": to, "direction": direction.rawValue, "focus": focus]
            if let ratio { params["ratio"] = ratio }
            _ = try await request("pane.move", params)
        case let .tabJoin(tab, to, direction, ratio, focus):
            var params: [String: Any] = ["tab": tab, "to_pane": to, "direction": direction.rawValue, "focus": focus]
            if let ratio { params["ratio"] = ratio }
            _ = try await request("tab.join", params)
        }
    }

    public func dismissRestored(_ pane: PaneID) async throws {
        _ = try await request("pane.dismiss_restored", ["pane": pane])
    }

    public func muteAgent(_ pane: PaneID, muted: Bool) async throws {
        _ = try await request("agent.mute", ["pane": pane, "muted": muted])
    }

    public func paneText(_ pane: PaneID) async throws -> PaneText {
        try Self.decode(PaneText.self, from: try await request("pane.text", ["pane": pane]))
    }

    public func decide(pane: PaneID, request: String, decision: PermissionDecision, message: String?) async throws {
        try await decide(pane: pane, request: request, decision: decision, message: message, answers: nil)
    }

    public func decide(pane: PaneID, request: String, decision: PermissionDecision, message: String?,
                       answers: [String: String]?) async throws {
        var params: [String: Any] = ["pane": pane, "request": request, "decision": decision.rawValue]
        if decision == .deny, let message, !message.isEmpty { params["message"] = String(message.prefix(300)) }
        if let answers, !answers.isEmpty { params["answers"] = answers }
        _ = try await self.request("agent.decide", params)
    }

    public func decidePermission(pane: PaneID, request: String, decision: PermissionDecision,
                                 message: String? = nil, answers: [String: String]? = nil) async throws {
        try await decide(pane: pane, request: request, decision: decision, message: message, answers: answers)
    }

    /// `agent.answer {pane, question, index?, option | options | text | skip}`: exactly one of the four,
    /// and `index` only when given. `options` go out sorted, as the picker numbers them.
    public func answer(pane: PaneID, question: String, index: Int?, _ answer: AgentAnswer) async throws {
        var params: [String: Any] = ["pane": pane, "question": question]
        if let index { params["index"] = index }
        switch answer {
        case .option(let number): params["option"] = number
        case .options(let numbers): params["options"] = numbers.sorted()
        case .text(let text): params["text"] = text
        case .skip: params["skip"] = true
        }
        _ = try await self.request("agent.answer", params)
    }

    public func pasteText(pane: PaneID, text: String, bracketed: Bool? = nil) async throws -> PasteResult {
        guard text.utf8.count <= TerminalPaste.maxPasteTextBytes else {
            throw BackendError(code: "bad_request", message: "paste text exceeds 2 MiB limit")
        }
        var params: [String: Any] = ["pane": pane, "text": text]
        if let bracketed { params["bracketed"] = bracketed }
        return try Self.decode(PasteResult.self, from: try await request("pane.paste", params))
    }

    public func pasteFile(pane: PaneID, name: String, data: Data, pastePath: Bool = true) async throws -> PasteFileResult {
        guard data.count <= TerminalPaste.maxPasteFileBytes else {
            throw BackendError(code: "bad_request", message: "paste file exceeds 4 MiB limit")
        }
        let params: [String: Any] = [
            "pane": pane,
            "name": name,
            "data_base64": data.base64EncodedString(),
            "paste_path": pastePath,
        ]
        return try Self.decode(PasteFileResult.self, from: try await request("pane.paste_file", params))
    }

    public func searchPane(_ pane: PaneID, query: String, options: PaneSearchOptions) async throws -> PaneSearchResult {
        var params: [String: Any] = ["pane": pane, "query": query, "regex": options.regex, "case_sensitive": options.caseSensitive]
        params["limit"] = options.limit
        if let before = options.before { params["before"] = ["line": before.line, "col": before.col] }
        return try Self.decode(PaneSearchResult.self, from: try await request("pane.search", params))
    }

    public func agentHistory(_ pane: PaneID, limit: Int?, since: Double?) async throws -> AgentHistory {
        var params: [String: Any] = ["pane": pane]
        params["limit"] = limit
        params["since"] = since
        return try Self.decode(AgentHistory.self, from: try await request("agent.history", params))
    }

    public func getSettings() async throws -> DaemonSettings {
        try Self.decode(DaemonSettings.self, from: try await request("settings.get", nil))
    }

    public func serviceStatus() async throws -> DaemonService {
        try Self.decode(DaemonService.self, from: try await request("service.status", nil))
    }

    public func installService() async throws -> DaemonService {
        try Self.decode(DaemonService.self, from: try await request("service.install", nil))
    }

    public func uninstallService() async throws -> DaemonService {
        try Self.decode(DaemonService.self, from: try await request("service.uninstall", nil))
    }

    public func setSettings(_ change: DaemonSettings.Change) async throws -> DaemonSettings {
        try Self.decode(DaemonSettings.self, from: try await request("settings.set", change.params))
    }

    public func resize(_ pane: PaneID, _ size: Size) async throws {
        _ = try await request("pane.resize", ["pane": pane, "cols": size.cols, "rows": size.rows])
    }

    public func sendInput(_ pane: PaneID, _ bytes: Data) {
        configuration.trace?("→ INPUT pane \(pane) \(bytes.count)B \(Self.preview(bytes))")
        var body = Data()
        body.appendBigEndian(pane)
        body.append(bytes)
        send(.input, body)
    }

    // MARK: Requests

    private var subscribeRequests: [Int: PaneID] = [:]

    /// Sends a request and waits for its reply. A reply is matched to its request by `id` only, never
    /// by order: the daemon answers a slow request (git, a worktree checkout, a permission decision)
    /// when it is done, and later requests go ahead meanwhile. There is no timeout here.
    func request(_ method: String, _ params: [String: Any]?, subscribing pane: PaneID? = nil,
                 onReply: ((Any) -> Void)? = nil) async throws -> Any {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Any, Error>) in
            let id: Int? = locked {
                guard connection != nil else { return nil }
                let id = nextRequestID
                nextRequestID += 1
                pending[id] = waiter
                if let pane { subscribeRequests[id] = pane }
                if let onReply { replyHooks[id] = onReply }
                return id
            }
            guard let id else {
                return waiter.resume(throwing: BackendError(code: "disconnected", message: "not connected to clothod"))
            }
            var message: [String: Any] = ["id": id, "method": method]
            if let params { message["params"] = params }
            do {
                send(.json, try JSONSerialization.data(withJSONObject: message))
            } catch {
                locked { pending.removeValue(forKey: id) }?.resume(throwing: error)
            }
        }
    }

    /// A message without an id: the daemon doesn't reply (`fs.ack`).
    func notify(_ method: String, _ params: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: ["method": method, "params": params]) else { return }
        send(.json, body)
    }

    func send(_ type: FrameType, _ body: Data) {
        guard let connection = locked({ connection }) else { return }
        var frame = Data(capacity: body.count + 5)
        frame.appendBigEndian(UInt32(body.count + 1))
        frame.append(type.rawValue)
        frame.append(body)
        let lane: PriorityWriteQueue.Lane = (type == .fileData) ? .bulk : .interactive
        writeQueue.enqueue(lane: lane, frame: frame) { data in
            connection.write(data)
        }
    }

    // MARK: Incoming frames (on the connection's read thread, in order)

    private func handle(type: UInt8, body: Data) {
        switch FrameType(rawValue: type) {
        case .json:
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
            if let id = (object["id"] as? NSNumber)?.intValue {
                handleReply(id: id, object)
            } else if let event = object["event"] as? String {
                handleEvent(event, object["data"])
            }
        case .output:
            guard body.count >= 16 else { return }
            let pane = body.readBigEndian(UInt64.self, at: 0), seq = body.readBigEndian(UInt64.self, at: 8)
            let bytes = body.subdata(in: body.startIndex + 16 ..< body.endIndex)
            configuration.trace?("← OUTPUT pane \(pane) seq \(seq) \(bytes.count)B")
            locked {
                deliveredSeq[pane] = seq + UInt64(bytes.count)
                continuation.yield(.output(pane, seq: seq, bytes: bytes))
            }
        case .snapshot:
            guard body.count >= 20 else { return }
            let pane = body.readBigEndian(UInt64.self, at: 0), seq = body.readBigEndian(UInt64.self, at: 8)
            let cols = Int(body.readBigEndian(UInt16.self, at: 16)), rows = Int(body.readBigEndian(UInt16.self, at: 18))
            let bytes = body.subdata(in: body.startIndex + 20 ..< body.endIndex)
            configuration.trace?("← SNAPSHOT pane \(pane) seq \(seq) \(cols)x\(rows) \(bytes.count)B")
            locked {
                deliveredSeq[pane] = seq
                continuation.yield(.snapshot(pane, seq: seq, cols: cols, rows: rows, bytes: bytes))
            }
        case .fileData:
            guard body.count >= 17 else { return }
            let stream = body.readBigEndian(UInt64.self, at: 0), offset = body.readBigEndian(UInt64.self, at: 8)
            let fin = body[body.startIndex + 16] & 1 != 0
            handleFileData(stream: stream, offset: offset, fin: fin, bytes: body.subdata(in: body.startIndex + 17 ..< body.endIndex))
        case .snapshotZstd:
            guard body.count >= 20 else { return }
            let pane = body.readBigEndian(UInt64.self, at: 0), seq = body.readBigEndian(UInt64.self, at: 8)
            let cols = Int(body.readBigEndian(UInt16.self, at: 16)), rows = Int(body.readBigEndian(UInt16.self, at: 18))
            let compressed = body.subdata(in: body.startIndex + 20 ..< body.endIndex)
            do {
                let bytes = try ZstdDecoder.decompress(compressed, maxBytes: Self.maxFrame)
                configuration.trace?("← SNAPSHOT_ZSTD pane \(pane) seq \(seq) \(cols)x\(rows) \(compressed.count)B → \(bytes.count)B")
                locked {
                    _zstdSnapshotCount += 1
                    deliveredSeq[pane] = seq
                    continuation.yield(.snapshot(pane, seq: seq, cols: cols, rows: rows, bytes: bytes))
                }
            } catch {
                configuration.log?("SNAPSHOT_ZSTD decode failed for pane \(pane) (\(compressed.count)B): \(error.localizedDescription); closing connection")
                locked { connection }?.close()
            }
        case .input, nil:
            // Unknown frame types are ignored.
            break
        }
    }

    /// Resumes the caller that sent request `id`, whatever was sent before or after it: replies may
    /// come in any order. A reply for an id nobody waits on (unknown, or already answered) is dropped.
    private func handleReply(id: Int, _ object: [String: Any]) {
        let (waiter, subscribing, hook): (CheckedContinuation<Any, Error>?, PaneID?, ((Any) -> Void)?) = locked {
            (pending.removeValue(forKey: id), subscribeRequests.removeValue(forKey: id), replyHooks.removeValue(forKey: id))
        }
        if let error = object["error"] as? [String: Any] {
            waiter?.resume(throwing: BackendError(code: error["code"] as? String ?? "internal",
                                                  message: error["message"] as? String ?? "clothod error"))
            return
        }
        let result = object["result"] ?? [String: Any]()
        hook?(result)
        if let pane = subscribing, let subscription = try? Self.decode(Subscription.self, from: result) {
            locked {
                deliveredSeq[pane] = subscription.seq
                continuation.yield(.subscribed(pane, subscription))
            }
        }
        waiter?.resume(returning: result)
    }

    private func handleEvent(_ name: String, _ data: Any?) {
        guard let data = data as? [String: Any] else { return }
        let pane = (data["pane"] as? NSNumber)?.uint64Value
        let event: SessionEvent?
        switch name {
        case "state":
            event = (try? Self.decode(ModelState.self, from: data)).map { .state($0) }
        case "focus.changed":
            let rev = (data["rev"] as? NSNumber)?.uint64Value ?? 0
            let focus = Focus(
                workspace: (data["workspace"] as? NSNumber)?.uint64Value,
                tab: (data["tab"] as? NSNumber)?.uint64Value,
                pane: (data["pane"] as? NSNumber)?.uint64Value
            )
            event = .focusChanged(rev: rev, focus: focus)
        case "layout.delta":
            if let rev = (data["rev"] as? NSNumber)?.uint64Value,
               let ws = (data["workspace"] as? NSNumber)?.uint64Value,
               let tab = (data["tab"] as? NSNumber)?.uint64Value,
               let rawLayout = data["layout"],
               let layout = try? Self.decode(Layout.self, from: rawLayout) {
                event = .layoutDelta(rev: rev, workspace: ws, tab: tab, layout: layout)
            } else {
                event = nil
            }
        case "pane":
            let rev = (data["rev"] as? NSNumber)?.uint64Value ?? 0
            event = (try? Self.decode(Pane.self, from: data)).map { .pane($0, rev: rev) }
        case "bell":
            event = pane.map { .bell($0) }
        case "settings":
            event = (try? Self.decode(DaemonSettings.self, from: data)).map { .settings($0) }
        case "service":
            event = (try? Self.decode(DaemonService.self, from: data)).map { .service($0) }
        case "pane.clipboard":
            guard let pane, let text = data["text"] as? String else { return }
            event = .clipboard(pane, text: text, selection: data["target"] as? String == "selection")
        case "pane.resized":
            guard let pane, let cols = (data["cols"] as? NSNumber)?.intValue, let rows = (data["rows"] as? NSNumber)?.intValue,
                  let seq = (data["seq"] as? NSNumber)?.uint64Value else { return }
            event = .resized(pane, cols: cols, rows: rows, seq: seq)
        case "pane.resync":
            event = pane.map { .resync($0) }
        case "peek":
            // One still on its way after `peekUnsubscribe` is dropped.
            guard let pane, let lines = data["lines"] as? [String], locked({ peekSubscription != nil }) else { return }
            event = .peek(pane, lines: lines)
        case "fs.ack", "fs.done", "fs.error":
            handleFileEvent(name, data)
            return
        case "agent":
            // {"pane", "agent": {...} | null}; the shape is a draft until protocol.md has it.
            let info = (data["agent"] as? [String: Any]).flatMap { try? Self.decode(AgentInfo.self, from: $0) }
            event = pane.map { .agent($0, info) }
        case "agent.resolved":
            let attentionId = (data["attention_id"] as? NSNumber)?.uint64Value
            event = pane.map { .agentResolved($0, attentionId: attentionId) }
        case "hooks":
            event = (try? Self.decode(HooksMutationResult.self, from: data)).map { .hooks($0) }
        case "agent.turn":
            if let pane, let raw = data["turn"], let turn = try? Self.decode(AgentTurn.self, from: raw) {
                event = .agentTurn(pane, turn)
            } else {
                event = nil
            }
        default:
            // Unknown events are ignored.
            event = nil
        }
        if let event { locked { _ = continuation.yield(event) } }
    }

    // MARK: Helpers

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    static func preview(_ bytes: Data) -> String {
        bytes.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    static func spawnParams(_ spawn: SpawnOptions) -> [String: Any] {
        var params: [String: Any] = [:]
        params["command"] = spawn.command
        params["cwd"] = spawn.cwd
        params["env"] = spawn.env
        params["cols"] = spawn.cols
        params["rows"] = spawn.rows
        return params
    }

    static func decode<T: Decodable>(_ type: T.Type, from object: Any) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(type, from: data)
    }

}

/// Splits a byte stream into frames: u32 big-endian length, u8 type, body.
final class FrameParser: @unchecked Sendable {
    private var buffer = Data()

    /// Hands each complete frame to `frame`; returns false on a malformed length, which ends the connection.
    func append(_ bytes: UnsafeRawBufferPointer, frame: (UInt8, Data) -> Void) -> Bool {
        buffer.append(contentsOf: bytes)
        var offset = buffer.startIndex
        defer { buffer.removeSubrange(buffer.startIndex ..< offset) }
        while buffer.endIndex - offset >= 4 {
            let length = Int(buffer.readBigEndian(UInt32.self, at: offset - buffer.startIndex))
            guard length >= 1, length <= ClothodBackend.maxFrame else { return false }
            guard buffer.endIndex - offset >= 4 + length else { break }
            frame(buffer[offset + 4], buffer.subdata(in: offset + 5 ..< offset + 4 + length))
            offset += 4 + length
        }
        return true
    }
}

// MARK: - Big-endian helpers

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    /// Reads an integer at `offset` bytes from the start of this data.
    func readBigEndian<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        Swift.withUnsafeMutableBytes(of: &value) { target in
            _ = copyBytes(to: target, from: (startIndex + offset) ..< (startIndex + offset + MemoryLayout<T>.size))
        }
        return T(bigEndian: value)
    }
}

/// When a backend retries a lost or failed connection: after each failure in a row it waits a growing
/// delay, and with a `limit` it stops after that many failures, until asked again.
public struct RetryPolicy: Sendable, Equatable {
    /// Failures in a row before it stops retrying on its own (nil: never).
    public var limit: Int?
    /// The wait after the first failure; each later one doubles it, up to `maxDelay`.
    public var firstDelay: TimeInterval
    public var maxDelay: TimeInterval

    public init(limit: Int?, firstDelay: TimeInterval, maxDelay: TimeInterval) {
        (self.limit, self.firstDelay, self.maxDelay) = (limit, firstDelay, maxDelay)
    }

    /// For machines over SSH: three attempts a second or two apart, then a Reconnect button. Network
    /// changes and wake ask again (`reconnectNow`).
    public static let remote = RetryPolicy(limit: 3, firstDelay: 1, maxDelay: 30)

    /// The wait after `failures` failures in a row (1 or more), or nil to stop retrying.
    public func delay(afterFailures failures: Int) -> TimeInterval? {
        if let limit, failures >= limit { return nil }
        return min(firstDelay * pow(2, Double(max(failures, 1) - 1)), maxDelay)
    }
}
