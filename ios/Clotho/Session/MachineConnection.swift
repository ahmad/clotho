import ClothoKit
import Combine
import Foundation
import Network
import SwiftUI
import WidgetKit

/// Per-machine live peek output store (`peek.subscribe` + `PeekLines.pick`) shared by visible `Working` rows
/// (2-line tails), `PaneBriefingView` (6-line live preview), and `AgentTriageDeck` (6-line preview).
/// Isolated from `MachineConnection` so rapid peek ticks only redraw observers of `PeekStore`, never
/// recomputing the entire cross-machine agent list.
@MainActor
final class PeekStore: ObservableObject {
    @Published private(set) var tails: [PaneID: [String]] = [:]
    @Published private(set) var rawLines: [PaneID: [String]] = [:]
    private var refCounts: [PaneID: Int] = [:]
    private var syncTask: Task<Void, Never>?
    private weak var store: ModelStore?

    init(store: ModelStore) {
        self.store = store
    }

    func update(pane: PaneID, rawLines lines: [String]) {
        guard (refCounts[pane] ?? 0) > 0 else { return }
        if rawLines[pane] != lines {
            rawLines[pane] = lines
        }
        let picked = PeekLines.pick(lines, count: 2)
        if tails[pane] != picked {
            tails[pane] = picked
        }
    }

    /// Returns up to `count` sanitized-ready content lines (`PeekLines.pick`) for detail cards (Briefing, Triage Deck).
    func detailLines(for pane: PaneID, count: Int = 6) -> [String] {
        guard let lines = rawLines[pane] else { return [] }
        return PeekLines.pick(lines, count: count)
    }

    func retain(pane: PaneID) {
        let prev = refCounts[pane] ?? 0
        refCounts[pane] = prev + 1
        guard prev == 0 else { return }
        scheduleSync()
    }

    func release(pane: PaneID) {
        guard let prev = refCounts[pane] else { return }
        if prev <= 1 {
            refCounts.removeValue(forKey: pane)
            tails.removeValue(forKey: pane)
            rawLines.removeValue(forKey: pane)
            scheduleSync()
        } else {
            refCounts[pane] = prev - 1
        }
    }

    func resubscribeAll() {
        guard !refCounts.isEmpty else { return }
        scheduleSync()
    }

    func clear() {
        syncTask?.cancel()
        syncTask = nil
        tails.removeAll()
        rawLines.removeAll()
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            // Coalesce burst of visible rows appearing/disappearing in the same SwiftUI layout pass.
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled, let self,
                  let store = self.store, store.isConnected, !store.isSaved, store.features.contains(.peek) else { return }
            let panes = Array(self.refCounts.keys).sorted()
            let backend = store.backend
            let lineCount = store.features.contains(.agentTurns) ? PeekLines.detailRequested : PeekLines.requested
            if panes.isEmpty {
                try? await backend.peekUnsubscribe()
            } else {
                do {
                    let snapshots = try await backend.peekSubscribe(panes: panes, lines: lineCount)
                    guard !Task.isCancelled else { return }
                    for snapshot in snapshots {
                        self.update(pane: snapshot.pane, rawLines: snapshot.lines)
                    }
                } catch {
                    // Non-fatal: pane may have closed or daemon doesn't support peek.
                }
            }
        }
    }
}

/// Serializes `client.presence` RPCs per machine with latest-wins coalescing so rapid pane switches or
/// foreground/background transitions never deliver an older presence state after a newer one.
@MainActor
final class PresenceSender {
    private struct Payload {
        var state: PresenceState
        var panes: [PaneID]
        var perform: @MainActor (PresenceState, [PaneID]) async -> Void
    }
    private var pending: [UUID: Payload] = [:]
    private var inFlight: [UUID: (id: UInt64, task: Task<Void, Never>)] = [:]
    private var nextID: UInt64 = 0

    func send(to id: UUID, state: PresenceState, panes: [PaneID],
              perform: @escaping @MainActor (PresenceState, [PaneID]) async -> Void) {
        pending[id] = Payload(state: state, panes: panes, perform: perform)
        guard inFlight[id] == nil else { return }
        nextID &+= 1
        let runID = nextID
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.inFlight[id]?.id == runID { self?.inFlight[id] = nil }
            }
            while let self, !Task.isCancelled, self.inFlight[id]?.id == runID,
                  let next = self.pending.removeValue(forKey: id) {
                await next.perform(next.state, next.panes)
            }
        }
        inFlight[id] = (runID, task)
    }

    func cancel(id: UUID) {
        pending.removeValue(forKey: id)
        inFlight.removeValue(forKey: id)?.task.cancel()
    }

    func cancelAll() {
        pending.removeAll()
        for entry in inFlight.values { entry.task.cancel() }
        inFlight.removeAll()
    }
}

/// One machine's live connection: a ClothodBackend over the machine's transport, the ModelStore that
/// mirrors its model, and one terminal per pane the user has looked at.
///
/// Terminals are kept while their pane exists, so switching back to a pane resubscribes from the seq it
/// already applied (live or replay) instead of reloading a snapshot.
@MainActor
final class MachineConnection: ObservableObject, Identifiable {
    /// Updated in place when edits don't change the endpoint (a rename, the alerts switch).
    private(set) var machine: Machine
    let store: ModelStore
    let peeks: PeekStore
    private let backend: ClothodBackend
    private var started = false
    /// True while the app is in the background and the connection is deliberately closed.
    @Published private(set) var suspended = false
    /// Why the last connect or command failed, for an alert.
    @Published var lastError: String?

    /// The machine's clothod against the app's bundled one; updating is the user's call.
    @Published private(set) var versionStatus = RemoteInstaller.VersionStatus.current
    @Published private(set) var updating = false
    @Published private(set) var restarting = false

    var updateAvailable: Bool { if case .updateAvailable = shownVersionStatus { return true } else { return false } }

    /// The machine's sessions run under a legacy holder: updating needs a one-time restart that ends them.
    var holderOutdated: Bool { store.hello?.holderOutdated == true || needsSessionRestart || Self.previewRows != nil }

    /// What the machine screen shows. Debug builds can force the upgrade rows for a look at them
    /// (`-PreviewVersionRows update|app`).
    var shownVersionStatus: RemoteInstaller.VersionStatus {
        switch Self.previewRows {
        case "update": return .updateAvailable(running: "0.1.0-ec24760b269d")
        case "app": return .appOutdated(running: "0.9.0-0123456789ab")
        default: return versionStatus
        }
    }

    private static var previewRows: String? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "PreviewVersionRows")
        #else
        return nil
        #endif
    }

    /// The machine presented a different host key than the one trusted on first use.
    @Published var hostKeyChange: (trusted: String, presented: String)?

    /// Fake agents (see `FakeAgents`) the user acknowledged.
    var fakeAcked: Set<PaneID> = []
    /// Permission requests answered from this phone, per pane, until the agent moves on.
    var answered: [PaneID: PermissionDecision] = [:]
    /// Notification actions being carried out on this machine; the app going to the background leaves the
    /// connection open until they finish (AlertActionRunner suspends it after).
    var answeringActions = 0
    var fakeMuted: Set<PaneID> = []
    #if DEBUG
    /// Made-up picker agents (`FakeAgents.answerScenario`) whose question was answered from here: their
    /// `question` is gone, as after a real `agent.answer`.
    var fakeAnswered: Set<PaneID> = []
    /// What the made-up sender was last told, and how many times it was called (`fakeAnswerLog`).
    var fakeAnswerLog: String?
    var fakeAnswerCount = 0
    /// Which question of the call each made-up picker shows (`question.step.index`) in a `steps`
    /// scenario; 0 is no `step` (the picker is moving on). A Pane not listed shows the scenario's first.
    var fakeStep: [PaneID: Int] = [:]
    /// How many sends each question of a made-up call took, for the `steps-busy` scenarios.
    var fakeBusyCounts: [AgentAnswerTarget: Int] = [:]
    /// Made-up picker agents whose question has ended (the `ends` scenario, `FakeAgents.stepGap` after its
    /// answer): the agent runs on, asking nothing.
    var fakeEnded: Set<PaneID> = []
    #endif

    /// What is known about answering each Pane's picker question (`agent.answer`): every surface that
    /// shows the question draws from it and sends through it.
    let answers: AgentAnswerCenter

    /// Fired when this machine becomes live so `Connections` can immediately sync `client.presence`.
    var onBecameConnected: (() -> Void)?
    /// Live `agent.turn` events for `PaneBriefingView` subscribers.
    let agentTurnEvents = PassthroughSubject<(pane: PaneID, turn: AgentTurn), Never>()

    private var panes: [PaneID: PaneHostView] = [:]
    private var hostKeyObserver: NSObjectProtocol?
    private var pushObserver: NSObjectProtocol?
    /// What this machine was last told about alerts (instance, on/off, handle, label, donePush, clearEnabled).
    private var pushSynced: String?
    private var lastConnectedInstance: String?
    private var lastAttention: Set<PaneID>?
    private let transport: ClothodTransport

    var id: UUID { machine.id }

    init(machine: Machine, transport: ClothodTransport) {
        self.machine = machine
        self.transport = transport
        var configuration = ClothodBackend.Configuration(transport: transport, clientName: "clotho-ios/0.1",
                                                         log: { log("[\(machine.displayName)] \($0)") })
        if machine.kind == .ssh { configuration.retry = .remote }
        backend = ClothodBackend(configuration: configuration)
        store = ModelStore(backend: backend)
        peeks = PeekStore(store: store)
        // The center's closures reach this connection through a link set once `self` exists.
        let link = AnswerLink()
        answers = AgentAnswerCenter(
            send: { pane, target, answer in
                guard let connection = link.connection else {
                    throw BackendError(code: "not_found", message: "The machine is gone.")
                }
                try await connection.sendAnswer(pane: pane, target: target, answer)
            },
            agent: { link.connection?.answerAgent($0) },
            canAnswer: { link.connection?.canAnswerQuestions ?? false },
            steps: { link.connection?.canAnswerSteps ?? false }
        )
        link.connection = self
        if let cached = SavedState.shared.load(machine.id) {
            store.restore(cached)
            lastSeen = cached.lastSeen
        }
        store.onChange = { [weak self] in
            guard let self else { return }
            self.pruneTerminals()
            self.savedChanged()
            self.scheduleSave()
            self.fetchPreviews()
            let status = (self.transport as? SSHTransport)?.versionStatus ?? .current
            if status != self.versionStatus { self.versionStatus = status }
            self.syncPush()
            self.clearStaleAlerts()
            if self.store.isConnected, !self.store.isSaved {
                let instance = self.store.hello?.instance ?? "connected"
                if self.lastConnectedInstance != instance {
                    self.lastConnectedInstance = instance
                    self.peeks.resubscribeAll()
                    self.loadRemoteMetadataIfNeeded()
                    self.onBecameConnected?()
                }
            } else if !self.store.isConnected {
                self.lastConnectedInstance = nil
            }
            // A resync or a closed Pane brings no `agent` event: what is known about its question goes here.
            // A question already up at connect or resync gets its tracker here too, so which question of
            // the call showed last is known before any press.
            var asking = Set(self.answers.trackers.keys)
            for pane in self.store.state.panes where self.shownAgent(pane)?.holdsPickerQuestion == true {
                asking.insert(pane.id)
            }
            for pane in asking {
                self.answers.sync(pane, with: self.answerAgent(pane))
            }
        }
        store.onAgentChange = { [weak self] pane, before, after in
            guard let self else { return }
            if after?.state != .waiting || after?.pendingRequests.isEmpty == false { self.answered[pane] = nil }
            self.answers.sync(pane, with: after ?? self.answerAgent(pane))
            let location = self.store.state.location(of: pane)
            let paneModel = self.store.state.pane(pane)
            let place = AgentNotifier.Place(
                workspace: location?.workspace.name,
                workspaceID: location?.workspace.id,
                tab: location.map { self.store.displayTitle(of: $0.tab) } ?? "",
                cwd: paneModel?.cwd,
                gitChanges: AgentRow.changes(of: paneModel?.git, features: self.store.hello?.features)
            )
            AgentNotifier.shared.agentChanged(
                machine: self.machine, pane: pane, place: place, before: before, after: after,
                paneModel: paneModel, workspace: location?.workspace, settings: self.store.settings
            )
        }
        store.onAgentResolved = { [weak self] pane, _ in
            guard let self else { return }
            AgentNotifier.shared.agentResolved(machine: self.machine, pane: pane)
        }
        store.onPeek = { [weak self] pane, lines in
            self?.peeks.update(pane: pane, rawLines: lines)
        }
        store.onAgentTurn = { [weak self] pane, turn in
            self?.agentTurnEvents.send((pane: pane, turn: turn))
        }
        let id = machine.id
        hostKeyObserver = NotificationCenter.default.addObserver(forName: .hostKeyChanged, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?["machine"] as? UUID == id,
                  let trusted = note.userInfo?["trusted"] as? String, let presented = note.userInfo?["presented"] as? String else { return }
            MainActor.assumeIsolated { self?.hostKeyChange = (trusted, presented) }
        }
        pushObserver = NotificationCenter.default.addObserver(forName: .pushHandleChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncPush() }
        }
    }

    deinit {
        if let hostKeyObserver { NotificationCenter.default.removeObserver(hostKeyObserver) }
        if let pushObserver { NotificationCenter.default.removeObserver(pushObserver) }
    }

    /// The saved machine changed without changing how to reach it.
    func update(_ machine: Machine) {
        guard machine != self.machine else { return }
        self.machine = machine
        syncPush()
    }

    /// Loads settings and hook status lazily after connecting so policy/contextual Inbox prompts have live state.
    private func loadRemoteMetadataIfNeeded() {
        let features = store.features
        Task { [weak self] in
            guard let self else { return }
            if features.contains(.settings), self.store.settings == nil {
                _ = try? await self.store.loadSettings()
            }
            if features.contains(.hooks), self.store.hooks == nil {
                _ = try? await self.store.loadHooks()
            }
        }
    }

    // MARK: Push alerts

    var supportsPush: Bool { store.hello?.features.contains(.push) ?? false }
    var alertsOn: Bool { machine.alerts ?? true }

    /// Registers this phone with the machine's clothod for alerts & encrypted `/v1/clear` clears while the app
    /// is closed, or unregisters it when the user turned them off.
    private func syncPush() {
        guard store.isConnected, supportsPush, let hello = store.hello else { return }
        let registrar = PushRegistrar.shared
        let registration = alertsOn ? registrar.registration(for: machine) : nil
        if alertsOn && registration == nil { return }
        let key = [
            hello.instance,
            String(alertsOn),
            registration?.handle ?? "",
            registration?.label ?? "",
            registration?.donePush?.rawValue ?? "",
            String(registration?.clearEnabled ?? false),
        ].joined(separator: "|")
        guard key != pushSynced else { return }
        pushSynced = key
        let backend = store.backend, device = registrar.device, name = machine.displayName
        Task {
            do {
                if let registration { try await backend.pushRegister(registration) } else { try await backend.pushUnregister(device: device) }
                log("[\(name)] push: \(registration == nil ? "unregistered" : "registered")")
            } catch {
                log("[\(name)] push: \(registration == nil ? "unregister" : "register") failed: \(error.localizedDescription)")
                if self.pushSynced == key { self.pushSynced = nil }
            }
        }
    }

    /// Asks the machine to send this phone a test alert through the relay.
    func sendTestAlert() {
        let device = PushRegistrar.shared.device
        run("Test alert") { try await $0.pushTest(device: device) }
    }

    /// Removes delivered alerts for panes that no longer need the user (answered here or on another device).
    private func clearStaleAlerts() {
        guard store.isConnected else { return }
        let attention = Set(store.state.panes.filter { $0.agent?.needsAttention == true }.map(\.id))
        guard attention != lastAttention else { return }
        lastAttention = attention
        AgentNotifier.shared.removeDelivered(machine: machine.id, except: attention)
    }

    /// The user accepted the new host key after the warning.
    func trustPresentedHostKey() {
        guard let change = hostKeyChange else { return }
        TrustedHostKeys.shared.set(change.presented, for: machine.id)
        hostKeyChange = nil
        backend.reconnectNow()
    }

    /// Runs the machine's `upgrade` to the bundled clothod (after the user confirmed), then reconnects.
    func updateClothod() {
        guard let ssh = transport as? SSHTransport, !updating else { return }
        updating = true
        backend.stop()
        Task.detached {
            var failure: String?
            do { try ssh.updateClothod() } catch { failure = error.localizedDescription }
            await MainActor.run {
                if let failure { self.lastError = failure }
                self.updating = false
                self.versionStatus = ssh.versionStatus
                self.started = false
                self.connect()
            }
        }
    }

    /// The running holder is too old for the bundled clothod (bridge exit 3).
    var needsSessionRestart: Bool {
        if case .reconnecting(let reason) = store.connection { return reason.contains("needs its sessions restarted") }
        return false
    }

    /// Ends every shell on the machine so a current holder can take over, then reconnects.
    func restartSessions() {
        guard let ssh = transport as? SSHTransport, !restarting else { return }
        restarting = true
        backend.stop()
        Task.detached {
            var failure: String?
            do { try ssh.restartSessions() } catch { failure = error.localizedDescription }
            await MainActor.run {
                if let failure { self.lastError = "Restarting clothod failed: \(failure)" }
                self.restarting = false
                self.started = false
                self.connect()
            }
        }
    }

    func connect() {
        guard !started else { return }
        started = true
        suspended = false
        Task {
            #if DEBUG
            let hold = UserDefaults.standard.double(forKey: "HoldConnections")
            if hold > 0 { try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000)) }
            #endif
            do {
                try await store.start()
            } catch {
                log("[\(machine.displayName)] connect failed: \(error.localizedDescription)")
            }
        }
    }

    /// Closes the connection when the app goes to the background. Terminals keep their seqs.
    func suspend() {
        saveNow()
        guard started else { return }
        started = false
        suspended = true
        lastConnectedInstance = nil
        backend.stop()
    }

    /// Reconnects after `suspend`.
    func resume() {
        guard suspended else { return }
        connect()
    }

    func disconnect() {
        saveNow()
        started = false
        lastConnectedInstance = nil
        peeks.clear()
        store.stop()
        panes.values.forEach { $0.detach() }
        panes.removeAll()
        if let ssh = transport as? SSHTransport, machine.devDirs == true {
            let name = machine.displayName
            Task.detached {
                do { try ssh.removeDevDaemon() } catch { log("[\(name)] \(error.localizedDescription)") }
            }
        }
    }

    var cantReach: Bool { store.retryPaused && !suspended && started }

    var cantReachReason: String {
        if case .reconnecting(let reason) = store.connection, !reason.isEmpty { return reason }
        return "The last attempts failed."
    }

    func reconnect(_ why: String = "asked") {
        guard started, !store.isConnected else { return }
        log("[\(machine.displayName)] reconnecting (\(why))")
        backend.reconnectNow()
    }

    var connectionLabel: String {
        if cantReach { return "Can't reach \(machine.displayName)" }
        if store.isSaved { return savedLabel }
        if suspended { return "Paused" }
        switch store.connection {
        case .idle: return "Not connected"
        case .connecting(let step): return step
        case .connected: return "Connected"
        case .reconnecting(let reason): return "Reconnecting: \(reason)"
        }
    }

    // MARK: Terminals

    func terminal(for pane: Pane) -> PaneHostView {
        if let host = panes[pane.id] { return host }
        let host = PaneHostView(pane: pane, store: store)
        host.terminal.onImagePaste = { [weak self, weak host] rawData in
            guard let self, let host else { return }
            self.pasteImage(rawData, into: host)
        }
        host.onSmartTextPaste = { [weak self, weak host] text in
            guard let self, let host else { return }
            self.pasteTextSmart(text, into: host)
        }
        host.onLeave = { [weak self] host in self?.saveScreen(of: host) }
        host.readOnly = store.isSaved
        if let screen = SavedState.shared.screen(pane.id, on: machine.id) { host.showSaved(screen) }
        panes[pane.id] = host
        return host
    }

    // MARK: Saved state

    var isSaved: Bool { store.isSaved }
    @Published private(set) var lastSeen: Date?

    private var saveScheduled = false

    var savedLabel: String {
        let state = suspended ? "Paused" : "Connecting…"
        guard let lastSeen else { return state }
        return "Last seen \(Self.ago(lastSeen)) · \(state)"
    }

    static func ago(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(seconds / 60)m ago"
        case ..<86400: return "\(seconds / 3600)h ago"
        default: return "\(seconds / 86400)d ago"
        }
    }

    func hasSavedScreen(_ pane: PaneID) -> Bool {
        SavedState.shared.hasScreen(pane, on: machine.id)
    }

    private func savedChanged() {
        let readOnly = store.isSaved
        panes.values.forEach { $0.readOnly = readOnly }
    }

    private func scheduleSave() {
        guard !store.isSaved, !saveScheduled else { return }
        saveScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.saveScheduled = false
            self.saveModel()
        }
    }

    private func saveModel() {
        guard !store.isSaved, store.hello != nil || !store.state.workspaces.isEmpty else { return }
        let snapshot = store.cacheSnapshot()
        SavedState.shared.save(snapshot, for: machine.id)
        if lastSeen != snapshot.lastSeen { lastSeen = snapshot.lastSeen }
    }

    private var previewedInstance: String?

    private func fetchPreviews() {
        guard SavedState.shared.keepPreviews, store.isConnected, !store.isSaved, let instance = store.hello?.instance,
              previewedInstance != instance, !store.state.panes.isEmpty else { return }
        previewedInstance = instance
        let shown = Set(panes.filter { $0.value.haveSeq != nil }.map(\.key))
        let wanted = store.state.panes.map(\.id).filter { !shown.contains($0) }.prefix(SavedState.maxScreens)
        let backend = store.backend, id = machine.id, name = machine.displayName
        Task { [weak self] in
            var failures = 0
            for pane in wanted {
                do {
                    let text = try await backend.paneText(pane)
                    guard self?.panes[pane]?.haveSeq == nil else { continue }
                    SavedState.shared.saveScreen(ScreenCapture.plain(text), pane: pane, on: id)
                } catch {
                    failures += 1
                    if failures == 1 { log("[\(name)] pane previews: \(error.localizedDescription)") }
                    if failures >= 3 { return }
                }
            }
        }
    }

    private func saveScreen(of host: PaneHostView) {
        guard !store.isSaved, let screen = host.capture() else { return }
        SavedState.shared.saveScreen(screen, pane: host.paneID, on: machine.id)
    }

    func saveNow() {
        saveModel()
        panes.values.forEach(saveScreen(of:))
    }

    func setFont(_ font: UIFont) {
        panes.values.forEach { $0.setFont(font) }
    }

    private func pruneTerminals() {
        let live = Set(store.state.panes.map(\.id))
        for (id, host) in panes where !live.contains(id) {
            host.detach()
            panes[id] = nil
        }
    }

    // MARK: Answering a picker question

    /// Whether `agent.answer` can go to this machine now: it is connected, and its daemon said so in this
    /// connection's hello (never a remembered feature list, and never its version). What `answers.answer`
    /// itself requires, so a surface shows a button only where a press can send.
    var canAnswerQuestions: Bool {
        #if DEBUG
        if let scenario = FakeAgents.answerScenario { return FakeAgents.canAnswer(scenario) }
        #endif
        return store.isConnected && !store.isSaved && store.hello?.features.contains(.agentAnswer) == true
    }

    /// Whether this machine's daemon answers a picker question a step at a time (`agent.answer.steps`,
    /// clothod 0.1.41): it is connected, and its hello in this connection says so. Without it every
    /// surface is as with 0.1.40.
    var canAnswerSteps: Bool {
        #if DEBUG
        if let scenario = FakeAgents.answerScenario { return FakeAgents.canAnswer(scenario) && FakeAgents.answersSteps(scenario) }
        #endif
        return Self.canAnswerSteps(connected: store.isConnected, saved: store.isSaved, features: store.hello?.features)
    }

    /// `canAnswerSteps` from what it is made of: a live connection (not a saved model) whose hello lists
    /// `agent.answer.steps`.
    static func canAnswerSteps(connected: Bool, saved: Bool, features: Set<Hello.Feature>?) -> Bool {
        connected && !saved && features?.contains(.agentAnswerSteps) == true
    }

    /// The agent a surface shows for `pane`: its own, or the made-up picker agent under
    /// `-FakeAgentAnswer` (DEBUG) when it has none.
    func shownAgent(_ pane: Pane) -> AgentInfo? {
        pane.agent ?? (FakeAgents.answerScenario != nil ? fakeAgent(for: pane) : nil)
    }

    /// `shownAgent` by id, nil when the Pane is gone: what the answer trackers are kept up to date with.
    func answerAgent(_ pane: PaneID) -> AgentInfo? {
        store.state.pane(pane).flatMap { shownAgent($0) }
    }

    /// One `agent.answer` for `target`, with its `index` when it has one (the made-up sender under
    /// `-FakeAgentAnswer`). One send: the retry after `busy` is `AgentAnswerCenter`'s.
    fileprivate func sendAnswer(pane: PaneID, target: AgentAnswerTarget, _ answer: AgentAnswer) async throws {
        #if DEBUG
        if let scenario = FakeAgents.answerScenario {
            return try await fakeAnswer(scenario, pane: pane, target: target, answer)
        }
        #endif
        try await store.backend.answer(pane: pane, target: target, answer)
    }

    /// `reply` with its outcome: nil when the text and keys went, or why they didn't (`question_pending`
    /// when the agent asks with its picker, in the user's words). Nothing is retried, and `lastError`
    /// stays as it was: the caller shows the outcome.
    func sendReply(to pane: PaneID, text: String?, keys: [String]) async -> AgentAnswerFailure? {
        guard canReply else { return .other("This machine's clothod can't take a reply.") }
        do {
            try await store.backend.sendKeys(pane, text: text?.isEmpty == true ? nil : text, keys: keys)
            return nil
        } catch {
            log("[\(machine.displayName)] Reply failed: \(error.localizedDescription)")
            return AgentAnswerFailure(error)
        }
    }

    /// The Pane the screen shows and focuses on this machine (`PaneScreen`'s Pane, kept by
    /// `Connections.setActivePane`), nil while it shows none of this machine's: the only Pane whose terminal a
    /// field of its bar gives the keyboard to (`returnKeyboard`).
    var screenPane: PaneID?

    /// Gives the keyboard back to the Pane's terminal after a field in its bar had it (the Write-in), on the next
    /// turn of the main queue: never inside a SwiftUI update, where a first-responder change crashed the iPad app
    /// (see `SplitPaneHostView.update`), so it may be called from anywhere, a field leaving its window included.
    /// Only to the Pane the screen shows and focuses when it runs (`screenPane`, and in a split the Pane the split
    /// focuses), on screen, interactive and not read-only. Anything else gets nothing: the keyboard goes down with
    /// the field, or stays where the screen put it (another split Pane's terminal).
    func returnKeyboard(to pane: PaneID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.screenPane == pane, let host = self.panes[pane], host.window != nil,
                  !host.glanceMode, !host.readOnly, SplitPaneHostView.focuses(host) else { return }
            _ = host.terminal.becomeFirstResponder()
        }
    }

    // MARK: Commands

    func run(_ what: String, _ body: @escaping (SessionBackend) async throws -> Void) {
        let backend = store.backend
        Task {
            do {
                try await body(backend)
            } catch {
                log("[\(machine.displayName)] \(what) failed: \(error.localizedDescription)")
                lastError = "\(what) failed: \(error.localizedDescription)"
            }
        }
    }
}

/// How a connection's `AgentAnswerCenter` reaches it: its closures are made before `self` exists.
@MainActor
private final class AnswerLink {
    weak var connection: MachineConnection?
}

/// Every machine's connection, created on first use and kept for the app's life.
@MainActor
final class Connections: ObservableObject {
    private var connections: [UUID: MachineConnection] = [:]
    private var watchers: [UUID: [AnyCancellable]] = [:]
    private let presenceSender = PresenceSender()
    /// Agents on every connected machine, waiting first.
    @Published private(set) var agentRows: [AgentRow] = []
    /// The pane currently shown in `PaneScreen`, if any (used for `client.presence` & banner suppression).
    private(set) var activePane: (machine: UUID, pane: PaneID)?
    private var activePaneOwner: UUID?
    /// Fires after any machine's model or connection changed (on the next turn, once the change has landed).
    let modelChanged = PassthroughSubject<Void, Never>()
    private var recomputeScheduled = false

    init() { watchNetwork() }

    func connection(for machine: Machine) -> MachineConnection {
        if let existing = connections[machine.id], existing.machine.endpoint == machine.endpoint {
            existing.update(machine)
            return existing
        }
        connections[machine.id]?.disconnect()
        let connection = MachineConnection(machine: machine, transport: Self.transport(for: machine))
        connection.onBecameConnected = { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.sendPresence(to: connection)
        }
        connections[machine.id] = connection
        if let activePane, activePane.machine == machine.id { connection.screenPane = activePane.pane }
        watchers[machine.id] = [
            connection.store.objectWillChange.sink { [weak self] in self?.scheduleRecompute() },
            connection.objectWillChange.sink { [weak self] in self?.scheduleRecompute() },
        ]
        return connection
    }

    /// Updates the currently visible pane in `PaneScreen`, suppresses foreground banners for it, and reports
    /// `client.presence` (never clears `agent.attention`). Tracks an owner token so an outgoing `PaneScreen`'s
    /// `onDisappear` can never wipe a newly-appeared `PaneScreen`'s active pane (for example on iPad detail
    /// switches or Quick Open / deep-link replacement).
    func setActivePane(machine: UUID?, pane: PaneID?, owner: UUID) {
        if let machine, let pane {
            activePaneOwner = owner
            let changed = activePane?.machine != machine || activePane?.pane != pane
            activePane = (machine, pane)
            for (id, connection) in connections { connection.screenPane = id == machine ? pane : nil }
            AgentNotifier.shared.activePane = activePane
            if changed { syncPresenceAll() }
        } else {
            clearActivePane(owner: owner)
        }
    }

    /// Clears `activePane` only if `owner` still owns it.
    func clearActivePane(owner: UUID) {
        guard activePaneOwner == owner else { return }
        activePaneOwner = nil
        for connection in connections.values { connection.screenPane = nil }
        guard activePane != nil else { return }
        activePane = nil
        AgentNotifier.shared.activePane = nil
        syncPresenceAll()
    }

    /// Sends serialized `client.presence` (`focused` when foregrounded, `away` when backgrounded) with this
    /// device's stable `deviceID` to every connected machine supporting `.presence`.
    func syncPresenceAll() {
        for connection in connections.values {
            sendPresence(to: connection)
        }
    }

    private func sendPresence(to connection: MachineConnection) {
        guard connection.store.isConnected, !connection.store.isSaved,
              connection.store.features.contains(.presence) else { return }
        let state: PresenceState = inBackground ? .away : .focused
        let focusedPanes: [PaneID]
        if !inBackground, let active = activePane, active.machine == connection.id {
            focusedPanes = [active.pane]
        } else {
            focusedPanes = []
        }
        let deviceID = PushRegistrar.shared.device
        let store = connection.store
        presenceSender.send(to: connection.id, state: state, panes: focusedPanes) { nextState, nextPanes in
            try? await store.sendPresence(state: nextState, focusedPanes: nextPanes, deviceID: deviceID)
        }
    }

    /// Connects every machine (events only, until a pane is opened) and waits a few seconds for their models.
    func refresh(_ machines: [Machine]) async {
        let all = machines.map { connection(for: $0) }
        all.forEach { $0.connect() }
        for _ in 0..<60 {
            if all.allSatisfy({ $0.store.isConnected || { if case .reconnecting = $0.store.connection { return true } else { return false } }($0) }) { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        recompute()
    }

    private func scheduleRecompute() {
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in self?.recompute() }
    }

    private func recompute() {
        recomputeScheduled = false
        let rows = AgentRow.sorted(connections.values.flatMap(\.agentRows))
        if rows != agentRows { agentRows = rows }
        for connection in connections.values
        where connection.store.isConnected && !connection.store.isSaved && connection.store.state != ModelState() {
            AgentPins.shared.prune(machine: connection.id, agentPanes: Set(connection.agentRows.map(\.pane)))
        }
        updateWidgetAndBadge(rows)
        modelChanged.send()
    }

    /// Updates Keychain `AgentsSummary` (for `NeedsYouWidget`) and syncs the app icon badge to Tier-1
    /// (`needsYou`) count across connected and offline machines.
    private func updateWidgetAndBadge(_ rows: [AgentRow]) {
        let live = Set(connections.values.filter { $0.store.isConnected && !$0.store.isSaved }.map(\.id))
        let existing = AgentsSummary.load()
        let kept = existing.agents.filter { !live.contains($0.machine) }
        let now = Date().timeIntervalSince1970
        let current = rows.filter { $0.wantsAttention && live.contains($0.machineID) }.map { row -> AgentsSummary.Agent in
            let headline = row.summary.map { String(DiffText.display($0).prefix(120)) }
            return AgentsSummary.Agent(
                machine: row.machineID,
                machineName: row.machineName,
                pane: row.pane,
                workspace: row.workspace,
                kind: row.info.kind,
                state: row.info.state.rawValue,
                since: row.info.since ?? now,
                needsUser: row.info.needsUser,
                headline: headline,
                tabTitle: row.title.isEmpty ? nil : row.title,
                changes: ChangeCountText.compact(row.changes)
            )
        }
        // Keep authoritative counts for offline machines; compute exact Tier-1 counts for live machines.
        var counts = existing.machineCounts ?? [:]
        for machineID in live {
            let tier1 = rows.filter { $0.machineID == machineID && AlertCoordinator.countsForBadge($0.info) }.count
            counts[machineID.uuidString] = tier1
        }
        let summary = AgentsSummary(updated: now, agents: kept + current,
                                    machineCounts: counts.isEmpty ? nil : counts).normalized()
        if summary.save() { WidgetCenter.shared.reloadAllTimelines() }
        AgentNotifier.shared.syncBadgeCount(summary.totalBadgeCount)
    }

    func existing(_ id: UUID) -> MachineConnection? { connections[id] }

    func disconnect(_ machine: Machine) {
        if connections[machine.id] != nil {
            forget(machine.id)
        } else if machine.devDirs == true, machine.kind == .ssh {
            let ssh = SSHTransport(machine: machine)
            Task.detached {
                do { try ssh.removeDevDaemon() } catch { log("[\(machine.displayName)] \(error.localizedDescription)") }
            }
        }
    }

    func forget(_ id: UUID) {
        presenceSender.cancel(id: id)
        connections.removeValue(forKey: id)?.disconnect()
        watchers[id] = nil
        scheduleRecompute()
    }

    private var inBackground = false

    /// Reports `.away` presence to connected machines, then closes idle connections.
    func suspendAll() {
        inBackground = true
        AgentNotifier.shared.activePane = nil
        // Report `away` to every connected machine supporting `.presence` (important for connections kept open
        // by active transfers, and clean shutdown before suspend).
        syncPresenceAll()
        connections.values.filter { !TransferCenter.shared.isActive(on: $0.id) && $0.answeringActions == 0 }.forEach { $0.suspend() }
        TransferCenter.shared.onIdle = { [weak self] id in
            guard let self, self.inBackground else { return }
            self.connections[id]?.suspend()
        }
    }

    func resumeAll() {
        inBackground = false
        AgentNotifier.shared.activePane = activePane
        let gaveUp = connections.values.filter(\.cantReach)
        connections.values.forEach { $0.resume() }
        gaveUp.forEach { $0.reconnect("foreground") }
        syncPresenceAll()
    }

    private var networkMonitor: NWPathMonitor?
    private var lastNetworkRetry = Date.distantPast

    func watchNetwork() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let last = LastPath()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let previous = last.swap(path), path.status == .satisfied else { return }
            let interfaces = { (p: NWPath) in Set(p.availableInterfaces.map(\.name)) }
            guard previous.status != .satisfied || interfaces(previous) != interfaces(path) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.networkChanged() } }
        }
        monitor.start(queue: DispatchQueue(label: "clotho.network"))
        networkMonitor = monitor
    }

    private func networkChanged() {
        guard !inBackground, Date().timeIntervalSince(lastNetworkRetry) > 2 else { return }
        lastNetworkRetry = Date()
        connections.values.forEach { $0.reconnect("network change") }
    }

    static func transport(for machine: Machine) -> ClothodTransport {
        switch machine.kind {
        case .localSocket:
            return UnixSocketTransport(socketPath: machine.socketPath ?? "")
        case .ssh:
            return SSHTransport(machine: machine)
        }
    }
}

/// The network path the monitor saw last (its handler runs on one serial queue).
private final class LastPath: @unchecked Sendable {
    private var path: NWPath?

    func swap(_ new: NWPath) -> NWPath? {
        defer { path = new }
        return path
    }
}
