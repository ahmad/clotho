import AppKit
import ClothoKit
import CoreGraphics

// Whether the user is really at this Mac, for clothod's alerts (`alerts` 0.1.31 and `presence` 0.1.34):
// while they are, the daemon holds phone pushes back or routes them by presence (`focused`, `present`, `away`).
// Two parts: `UserAction` answers "is there a key or mouse event behind what's happening now", and
// `UserPresence` sends `client.presence` (or legacy `client.active` on older daemons) on state transitions
// and periodically while active, plus an immediate `away` on screen lock or sleep.

/// Whether what the app is doing right now has the user's hand behind it.
@MainActor
enum UserAction {
    /// Tests answer for the event queue (nil: ask AppKit).
    static var recentOverride: Bool?
    /// When the app last became active or its window key (system uptime), which the user did too, or when
    /// the user last did something that reaches the app with no event (`acted`).
    static var cameForwardAt: TimeInterval?

    private static let types: Set<NSEvent.EventType> = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                                        .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel,
                                                        .mouseMoved, .otherMouseDragged, .rightMouseDragged]

    /// The event being handled (or the last one handled) is a key or mouse event younger than `limit`.
    static func isRecent(within limit: TimeInterval) -> Bool {
        if let recentOverride { return recentOverride }
        guard let event = NSApp.currentEvent, types.contains(event.type) else { return false }
        return ProcessInfo.processInfo.systemUptime - event.timestamp < limit
    }

    /// A key or mouse event, or the app or window coming forward, in the last `limit` seconds.
    static func isRecentOrCameForward(within limit: TimeInterval) -> Bool {
        if let recentOverride { return recentOverride }
        if isRecent(within: limit) { return true }
        guard let cameForwardAt else { return false }
        return ProcessInfo.processInfo.systemUptime - cameForwardAt < limit
    }

    static func cameForward() { cameForwardAt = ProcessInfo.processInfo.systemUptime }

    /// The user did something that reaches the app with no key or mouse event of its own: a click on a
    /// notification banner (the system delivers the response, and with Clotho already in front nothing
    /// comes forward either). What the app does next is theirs.
    static func acted() { cameForwardAt = ProcessInfo.processInfo.systemUptime }
}

/// Sends structured `client.presence` (`focused` / `present` / `away`) to daemons with `.presence`,
/// and falls back to legacy `client.active` for older daemons with `.alerts` only.
@MainActor
final class UserPresence {
    /// A machine as the rule sees it.
    struct Target {
        var key: MachineKey
        var connected: Bool
        var features: Set<Hello.Feature>
    }

    /// How often the timer checks presence.
    static let interval: TimeInterval = 60
    /// Keyboard and mouse quiet for this long while Clotho is frontmost: no longer `focused`.
    static let idleLimit: TimeInterval = 60
    /// Keyboard and mouse quiet for this long while unlocked in another app: `away`.
    static let presentIdleLimit: TimeInterval = 90
    /// The least time between two identical heartbeats to one machine (under `interval`, so every tick sends).
    static let minGap: TimeInterval = 55

    /// The one the app runs, kept here (see `installPaneFocusReporting`).
    static var shared: UserPresence?

    var now: () -> Date = Date.init
    /// The app is active and its main window is key.
    var isFront: () -> Bool
    /// Seconds since the last keyboard or mouse event.
    var idleSeconds: () -> TimeInterval
    /// Whether the macOS login session screen is locked.
    var isScreenLocked: () -> Bool
    /// Panes currently visible/focused on `machine` when Clotho is frontmost.
    var focusedPanes: (MachineKey) -> [PaneID]
    var machines: () -> [Target]
    /// Sends legacy `client.active` to a machine without `.presence`.
    var send: (MachineKey) -> Void
    /// Sends structured `client.presence` to a machine with `.presence`.
    var sendPresence: (MachineKey, PresenceState, [PaneID]) -> Void
    /// Optional hook invoked when `stop()` runs (e.g. to cancel in-flight presence sends).
    var onStop: (() -> Void)?

    private var lastSent: [MachineKey: Date] = [:]
    private var lastPresenceSent: [MachineKey: (state: PresenceState, panes: [PaneID], at: Date)] = [:]
    private(set) var sent = 0
    private(set) var presenceSent = 0
    private var timer: Timer?
    private var distributedObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    init(isFront: @escaping () -> Bool,
         idleSeconds: @escaping () -> TimeInterval = UserPresence.systemIdleSeconds,
         isScreenLocked: @escaping () -> Bool = UserPresence.systemScreenIsLocked,
         focusedPanes: @escaping (MachineKey) -> [PaneID] = { _ in [] },
         machines: @escaping () -> [Target],
         send: @escaping (MachineKey) -> Void,
         sendPresence: @escaping (MachineKey, PresenceState, [PaneID]) -> Void = { _, _, _ in }) {
        self.isFront = isFront
        self.idleSeconds = idleSeconds
        self.isScreenLocked = isScreenLocked
        self.focusedPanes = focusedPanes
        self.machines = machines
        self.send = send
        self.sendPresence = sendPresence
    }

    /// Evaluates the current presence state from screen lock, app frontmost status, and system idle time.
    func currentState() -> PresenceState {
        if isScreenLocked() { return .away }
        let idle = idleSeconds()
        if isFront(), idle < Self.idleLimit { return .focused }
        if idle < Self.presentIdleLimit { return .present }
        return .away
    }

    /// The timer fired, or focus / active / unlock state changed: notify connected daemons.
    func check() {
        let connected = machines().filter(\.connected)
        let presenceTargets = connected.filter { $0.features.contains(.presence) }
        let legacyTargets = connected.filter { !$0.features.contains(.presence) && $0.features.contains(.alerts) }

        // A machine that dropped starts fresh when it reconnects.
        lastPresenceSent = lastPresenceSent.filter { key, _ in presenceTargets.contains { $0.key == key } }
        lastSent = lastSent.filter { key, _ in legacyTargets.contains { $0.key == key } }

        let at = now()
        let state = currentState()

        for target in presenceTargets {
            let panes = state == .focused ? focusedPanes(target.key) : []
            if let last = lastPresenceSent[target.key],
               last.state == state, last.panes == panes,
               at.timeIntervalSince(last.at) < Self.minGap {
                continue
            }
            lastPresenceSent[target.key] = (state, panes, at)
            presenceSent += 1
            sendPresence(target.key, state, panes)
        }

        // Legacy `client.active` for daemons without `.presence`: only when frontmost, unlocked, and active.
        guard state == .focused else { return }
        for target in legacyTargets {
            if let last = lastSent[target.key], at.timeIntervalSince(last) < Self.minGap { continue }
            lastSent[target.key] = at
            sent += 1
            send(target.key)
        }
    }

    /// Immediately reports `away` to all connected `.presence` daemons (screen lock or sleep).
    func reportAway() {
        let targets = machines().filter { $0.connected && $0.features.contains(.presence) }
        let at = now()
        for target in targets {
            if let last = lastPresenceSent[target.key], last.state == .away, last.panes.isEmpty,
               at.timeIntervalSince(last.at) < Self.minGap {
                continue
            }
            lastPresenceSent[target.key] = (.away, [], at)
            presenceSent += 1
            sendPresence(target.key, .away, [])
        }
    }

    func start(observeSystem: Bool = true) {
        if timer == nil {
            let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    self.check()
                }
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        guard observeSystem, distributedObservers.isEmpty, workspaceObservers.isEmpty else { return }
        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportAway() }
        })
        distributedObservers.append(dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        })
        let wnc = NSWorkspace.shared.notificationCenter
        for awayNote in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            workspaceObservers.append(wnc.addObserver(forName: awayNote, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportAway() }
            })
        }
        for wakeNote in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            workspaceObservers.append(wnc.addObserver(forName: wakeNote, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            })
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        let dnc = DistributedNotificationCenter.default()
        distributedObservers.forEach { dnc.removeObserver($0) }
        distributedObservers.removeAll()
        let wnc = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { wnc.removeObserver($0) }
        workspaceObservers.removeAll()
        onStop?()
    }

    /// Seconds since the user last pressed a key, clicked, scrolled or moved the mouse, in any app. The
    /// window server keeps these, so it takes no event monitor and no permission.
    nonisolated static func systemIdleSeconds() -> TimeInterval {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved]
        return types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
    }

    /// Whether the macOS login session screen is locked (`CGSSessionScreenIsLocked`).
    nonisolated static func systemScreenIsLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber { return num.boolValue }
        return false
    }

    /// Stable, privacy-safe random device identifier persisted for `client.presence`.
    static var deviceID: String {
        let key = "PresenceDeviceID"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty { return existing }
        let created = "mac-" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: key)
        return created
    }
}

/// Snapshot of focus & connection state used to trigger immediate `client.presence` updates on transitions.
struct PresenceSyncState: Equatable {
    var focusedMachine: MachineKey
    var focusedPane: PaneID?
    var connected: Set<MachineKey>
}

/// Serializes `client.presence` RPCs per machine with latest-wins coalescing so rapid pane/tab/
/// machine switches never deliver an older presence state after a newer one.
@MainActor
final class PresenceSender {
    private struct Payload {
        var state: PresenceState
        var panes: [PaneID]
        var perform: @MainActor (PresenceState, [PaneID]) async -> Void
    }
    private var pending: [MachineKey: Payload] = [:]
    private var inFlight: [MachineKey: (id: UInt64, task: Task<Void, Never>)] = [:]
    private var nextID: UInt64 = 0

    func send(to key: MachineKey, state: PresenceState, panes: [PaneID],
              perform: @escaping @MainActor (PresenceState, [PaneID]) async -> Void) {
        pending[key] = Payload(state: state, panes: panes, perform: perform)
        guard inFlight[key] == nil else { return }
        nextID &+= 1
        let runID = nextID
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.inFlight[key]?.id == runID { self?.inFlight[key] = nil }
            }
            while let self, !Task.isCancelled, self.inFlight[key]?.id == runID,
                  let next = self.pending.removeValue(forKey: key) {
                await next.perform(next.state, next.panes)
            }
        }
        inFlight[key] = (runID, task)
    }

    func cancelAll() {
        pending.removeAll()
        for entry in inFlight.values { entry.task.cancel() }
        inFlight.removeAll()
    }
}

extension AppDelegate {
    /// Starts telling the daemons the user's presence state (called from `installPaneFocusReporting`).
    func installUserPresence() {
        UserPresence.shared?.stop()
        presenceSender.cancelAll()
        lastPresenceSync = nil
        let deviceID = UserPresence.deviceID
        let presence = UserPresence(
            isFront: { [weak self] in NSApp.isActive && self?.window.isKeyWindow == true },
            focusedPanes: { [weak self] key in
                guard let self, key == focusedMachine,
                      let pane = (connections[focusedMachine] ?? connections[Self.localKey])?.store.focusedPane?.id else { return [] }
                return [pane]
            },
            machines: { [weak self] in
                (self?.connections ?? [:]).map { key, session in
                    UserPresence.Target(key: key, connected: session.store.isConnected, features: session.store.hello?.features ?? [])
                }
            },
            send: { [weak self] key in
                guard let store = self?.connections[key]?.store else { return }
                let logging = UserDefaults.standard.bool(forKey: "LogModel")
                if logging { log("client.active to \(key)") }
                Task { @MainActor in
                    do { try await store.backend.clientActive() } catch { if logging { log("client.active to \(key) failed: \(error)") } }
                }
            },
            sendPresence: { [weak self] key, state, panes in
                guard let self else { return }
                presenceSender.send(to: key, state: state, panes: panes) { [weak self] nextState, nextPanes in
                    guard let store = self?.connections[key]?.store else { return }
                    let logging = UserDefaults.standard.bool(forKey: "LogModel")
                    if logging { log("client.presence \(nextState.rawValue) panes=\(nextPanes) to \(key)") }
                    do {
                        try await store.sendPresence(state: nextState, focusedPanes: nextPanes, deviceID: deviceID)
                    } catch {
                        if logging { log("client.presence to \(key) failed: \(error)") }
                    }
                }
            })
        presence.onStop = { [weak self] in self?.presenceSender.cancelAll() }
        UserPresence.shared = presence
        presence.start()
        syncUserPresenceIfNeeded()
    }

    /// Re-checks `UserPresence` whenever focused pane, focused machine, or connected machines change,
    /// so `clothod`'s `focused_panes` updates immediately on split/tab/workspace/machine switches and
    /// reconnects instead of waiting up to 60 s for the periodic timer.
    func syncUserPresenceIfNeeded() {
        guard let presence = UserPresence.shared else { return }
        let focusedStore = (connections[focusedMachine] ?? connections[Self.localKey])?.store
        let snapshot = PresenceSyncState(
            focusedMachine: focusedMachine,
            focusedPane: focusedStore?.focusedPane?.id,
            connected: Set(connections.compactMap { $0.value.store.isConnected ? $0.key : nil })
        )
        guard snapshot != lastPresenceSync else { return }
        lastPresenceSync = snapshot
        presence.check()
    }
}
