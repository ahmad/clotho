import ClothoKit
import SwiftUI
import UIKit

/// The iPhone's tabs: the agents (and their panes), the machines (and theirs), and the app's settings.
enum AppTab: String, Hashable, CaseIterable {
    case agents, machines, settings
}

/// What one window shows. Defaults cleanly to `Agents` without any jarring 8-second auto-tab-flip (PLAN.md:549-551).
@MainActor
final class Navigator: ObservableObject {
    @Published var tab: AppTab = .agents {
        didSet { if tab != oldValue { UserDefaults.standard.set(tab.rawValue, forKey: Self.lastTabKey) } }
    }
    @Published var agentsPath: [Route] = [] {
        didSet { if agentsPath.isEmpty { interactiveRoute = nil } }
    }
    @Published var machinesPath: [Route] = [] {
        didSet { if machinesPath.isEmpty { interactiveRoute = nil } }
    }
    /// The stack of the tab on screen (Machines' while Settings shows).
    var path: [Route] {
        get { tab == .agents ? agentsPath : machinesPath }
        set {
            if tab == .settings, !newValue.isEmpty { tab = .machines }
            if tab == .agents { agentsPath = newValue } else { machinesPath = newValue }
        }
    }
    static let lastTabKey = "LastTab"

    /// The route explicitly opened interactively (brand-new Workspace / Tab / Split); existing panes default
    /// to Read/Glance Mode. Non-published so `RouteDestination` can read it purely inside `body`.
    private var interactiveRoute: Route?
    /// The iPad sidebar selection explicitly opened interactively (brand-new Workspace / Tab).
    private var interactiveSelection: SidebarItem?

    init() {
        let defaults = UserDefaults.standard
        tab = Self.defaultTab(
            uiTesting: Self.uiTesting,
            startTab: defaults.string(forKey: "StartTab"),
            savedTab: defaults.string(forKey: Self.lastTabKey)
        )
    }

    nonisolated static func defaultTab(uiTesting: Bool, startTab: String?, savedTab: String?) -> AppTab {
        if uiTesting {
            return startTab.flatMap(AppTab.init) ?? .machines
        }
        return savedTab.flatMap(AppTab.init) ?? .agents
    }

    private static var uiTesting: Bool { ProcessInfo.processInfo.arguments.contains("-UITesting") }

    /// The sidebar's selection on regular widths.
    @Published var selection: SidebarItem? {
        didSet {
            if selection != interactiveSelection { interactiveSelection = nil }
        }
    }
    /// The pane to show first when a tab opens (from an agent or a notification).
    var initialPane: PaneID?
    /// The welcome guide, or only its machine setup (the + button).
    @Published var guide: OnboardingView.Mode?
    /// Optional `PairingInvite` opened via `clotho://pair?...` deep link to pre-fill `OnboardingView`.
    @Published var pendingInvite: PairingInvite?
    /// The welcome guide on first launch.
    @Published var firstRun = false
    /// Quick open (⌘P, or the search button).
    @Published var quickOpen = false
    var regular = false

    var focusedMachine: UUID? {
        if regular {
            switch selection {
            case .machine(let id), .tab(let id, _): return id
            case nil: return nil
            }
        }
        switch path.last {
        case .machine(let id), .pane(let id, _, _): return id
        case nil: return nil
        }
    }

    var focusedTab: TabID? {
        if regular {
            if case .tab(_, let tab) = selection { return tab }
            return nil
        }
        if case .pane(_, let tab, _) = path.last { return tab }
        return nil
    }

    func isInteractiveOpen(_ route: Route) -> Bool {
        interactiveRoute == route
    }

    func isInteractiveSelection(_ item: SidebarItem) -> Bool {
        interactiveSelection == item
    }

    func open(_ route: Route, interactive: Bool = false) {
        interactiveRoute = interactive ? route : nil
        switch route {
        case .machine(let id):
            interactiveSelection = nil
            initialPane = nil
            if regular { selection = .machine(id) } else { path = [route] }
        case .pane(let id, let tab, let pane):
            let item = SidebarItem.tab(id, tab)
            interactiveSelection = interactive ? item : nil
            initialPane = (pane == 0) ? nil : pane
            if regular { selection = item } else { path = [route] }
        }
    }

    func switchLayout(regular: Bool) {
        guard regular != self.regular else { return }
        self.regular = regular
        if regular {
            switch path.last {
            case .machine(let id): selection = .machine(id)
            case .pane(let id, let tab, let pane): initialPane = pane; selection = .tab(id, tab)
            case nil: break
            }
        } else {
            switch selection {
            case .machine(let id): path = [.machine(id)]
            case .tab(let id, let tab): path = [.pane(id, tab, initialPane ?? 0)]
            case nil: path = []
            }
        }
    }
}

enum SidebarItem: Hashable {
    case machine(UUID)
    case tab(UUID, TabID)
}

enum Route: Hashable {
    case machine(UUID)
    case pane(UUID, TabID, PaneID)
}

/// Target for resilient deep-link staging when tapping a push notification or widget while SSH/Tailnet
/// reconnects (no 5-second silent drop).
struct DeepLinkTarget: Identifiable, Equatable {
    let id = UUID()
    let machineID: UUID
    let machineName: String
    let pane: PaneID
    let preview: AlertPreview?
}

extension OnboardingView.Mode: Identifiable {
    var id: Self { self }
}

struct RootView: View {
    @EnvironmentObject private var machines: MachineList
    @EnvironmentObject private var connections: Connections
    @Environment(\.horizontalSizeClass) private var sizeClass
    @StateObject private var navigator = Navigator()
    @ObservedObject private var intentRouter = ClothoIntentRouter.shared
    @State private var staging: DeepLinkTarget?
    @State private var questionTarget: DeepLinkTarget?

    var body: some View {
        Group {
            if navigator.firstRun {
                guide(.firstRun)
            } else if sizeClass == .regular { SplitRootView() } else { PhoneTabs() }
        }
        .environmentObject(navigator)
        .onAppear { navigator.switchLayout(regular: sizeClass == .regular) }
        .onChange(of: sizeClass) { _, size in navigator.switchLayout(regular: size == .regular) }
        .onAppear {
            AgentNotifier.shared.onOpen = { machine, pane, preview in
                openPane(machine: machine, pane: pane, preview: preview)
            }
            AgentNotifier.shared.isLive = { [connections] id in connections.existing(id)?.store.isConnected == true }
            AgentNotifier.shared.onAction = { [machines, connections] action in
                await AlertActionRunner.run(action, machines: machines, connections: connections)
            }
        }
        .fullScreenCover(item: $navigator.guide) { mode in guide(mode) }
        .sheet(item: $staging) { target in
            if let machine = machines.machine(target.machineID) {
                DeepLinkStagingSheet(
                    target: target,
                    connection: connections.connection(for: machine),
                    onOpenPane: { tab in
                        staging = nil
                        navigator.open(.pane(target.machineID, tab, target.pane))
                    },
                    onOpenMachine: {
                        staging = nil
                        navigator.open(.machine(target.machineID))
                    }
                )
            }
        }
        .sheet(item: $questionTarget) { target in
            if let machine = machines.machine(target.machineID) {
                QuestionAnswerSheet(
                    target: target,
                    connection: connections.connection(for: machine),
                    onOpenPane: { tab in
                        questionTarget = nil
                        navigator.open(.pane(target.machineID, tab, target.pane))
                    }
                )
            }
        }
        .sheet(isPresented: $navigator.quickOpen) {
            QuickOpenView(focusedMachine: navigator.focusedMachine, focusedTab: navigator.focusedTab, open: { route in
                navigator.quickOpen = false
                navigator.open(route)
            }, home: {
                navigator.quickOpen = false
                if navigator.regular {
                    if let machine = navigator.focusedMachine { navigator.selection = .machine(machine) }
                } else {
                    navigator.path = []
                }
            })
            .environmentObject(machines)
            .environmentObject(connections)
        }
        .background {
            Button("Quick Open") { navigator.quickOpen = true }
                .keyboardShortcut("p", modifiers: .command)
                .hidden()
        }
        // From the widget, Siri/Action Button intents, or URL links (`clotho://pane/...`, `resolve/...`, `agents`, `pinned`).
        .onOpenURL { url in
            if let action = ClothoAppAction.parse(url: url) {
                handleAppAction(action)
            } else {
                navigator.path = []
            }
        }
        .onReceive(intentRouter.$pending.compactMap { $0 }) { _ in
            if let action = intentRouter.consume() {
                handleAppAction(action)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("clotho.pendingWidgetResolve"))) { _ in
            drainPendingWidgetResolves()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            drainPendingWidgetResolves()
        }
        .onAppear {
            if let action = intentRouter.consume() {
                handleAppAction(action)
            }
            drainPendingWidgetResolves()
        }
        .task {
            log("launch: guide done \(Onboarding.isDone), \(machines.machines.count) saved machines")
            if navigator.guide == nil, Onboarding.showsAtLaunch(savedMachines: machines.machines.count) {
                AgentNotifier.shared.deferPrompt = true
                navigator.firstRun = true
            }
        }
    }

    private func guide(_ mode: OnboardingView.Mode) -> some View {
        OnboardingView(mode: mode, initialInvite: navigator.pendingInvite) { opened in
            navigator.guide = nil
            navigator.pendingInvite = nil
            navigator.firstRun = false
            AgentNotifier.shared.deferPrompt = false
            if let opened, navigator.regular { navigator.open(.machine(opened)) }
        }
        .environmentObject(machines)
        .environmentObject(connections)
        .onAppear { AgentNotifier.shared.deferPrompt = true }
    }

    /// Handles Siri / Action Button `AppIntents` and `clotho://` URL actions cleanly.
    private func handleAppAction(_ action: ClothoAppAction) {
        switch action {
        case .checkAgents:
            if navigator.regular {
                navigator.selection = nil
            } else {
                navigator.tab = .agents
                navigator.agentsPath = []
            }
        case .openPinnedAgent:
            let rows = connections.agentRows
            let split = AgentPins.shared.split(rows)
            if let target = split.pinned.first ?? AgentRow.groups(rows).needsYou.first ?? rows.first {
                navigator.open(.pane(target.machineID, target.tab, target.pane))
            } else if let cached = AgentsSummary.load().agents.first {
                let preview = Self.cachedPreview(machine: cached.machine, pane: cached.pane)
                openPane(machine: cached.machine, pane: cached.pane, preview: preview)
            } else {
                handleAppAction(.checkAgents)
            }
        case let .openPane(machine, pane):
            let preview = Self.cachedPreview(machine: machine, pane: pane)
            openPane(machine: machine, pane: pane, preview: preview)
        case let .resolveAgent(machine, pane):
            let action = AlertAction(machine: machine, pane: pane, request: nil, kind: .resolve)
            Task { await AlertActionRunner.run(action, machines: machines, connections: connections) }
        case let .pair(invite):
            navigator.pendingInvite = invite
            navigator.guide = .addMachine
        }
    }

    private func drainPendingWidgetResolves() {
        let entries = PendingWidgetResolve.takeAll()
        guard !entries.isEmpty else { return }
        for entry in entries {
            let action = AlertAction(machine: entry.machine, pane: entry.pane, request: nil, kind: .resolve)
            Task { await AlertActionRunner.run(action, machines: machines, connections: connections) }
        }
    }

    /// Opens an instant `QuestionAnswerSheet` immediately when tapping a question notification (even before
    /// SSH connects!). Otherwise opens the pane directly if live, or opens `DeepLinkStagingSheet` immediately
    /// with the cached/decrypted alert summary while SSH/Tailnet reconnects. Opening never resolves the agent.
    private func openPane(machine id: UUID, pane: PaneID, preview: AlertPreview?) {
        guard let machine = machines.machine(id) else { return }
        let connection = connections.connection(for: machine)
        let resolvedPreview = preview ?? Self.cachedPreview(machine: id, pane: pane, connection: connection)
        if resolvedPreview?.isStructuredQuestion == true {
            staging = nil
            connection.connect()
            if connection.cantReach { connection.reconnect("question-deep-link") }
            questionTarget = DeepLinkTarget(machineID: id, machineName: machine.displayName, pane: pane, preview: resolvedPreview)
            return
        }
        if connection.store.isConnected, !connection.store.isSaved,
           let tab = connection.store.state.location(of: pane)?.tab {
            staging = nil
            questionTarget = nil
            navigator.open(.pane(id, tab.id, pane))
            return
        }
        connection.connect()
        if connection.cantReach { connection.reconnect("deep-link") }
        staging = DeepLinkTarget(machineID: id, machineName: machine.displayName, pane: pane, preview: resolvedPreview)
    }

    /// Builds a fallback preview from Keychain `AgentsSummary` or the saved model when tapped from the widget.
    static func cachedPreview(machine id: UUID, pane: PaneID, connection: MachineConnection? = nil) -> AlertPreview? {
        if let conn = connection, let p = conn.store.state.pane(pane), let agent = p.agent {
            let loc = conn.store.state.location(of: pane)
            let place = [loc?.workspace.name, loc.map { conn.store.displayTitle(of: $0.tab) }].compactMap { $0 }.joined(separator: " › ")
            let title = place.isEmpty ? "\(agent.shortKindName) on \(conn.machine.displayName)" : place
            let head = agent.pendingRequests.first
            let body = head?.question ?? agent.headline ?? ""
            // An idle agent (the daemon's `idle`) has nothing to resolve: no state, so the staging sheet offers
            // no Resolve. A muted or resolved wait keeps its state: its prompt is still there to resolve.
            return AlertPreview(title: title, subtitle: conn.machine.displayName, body: body,
                                kind: agent.kind, state: agent.isIdle ? nil : agent.state.rawValue,
                                machineName: conn.machine.displayName,
                                requestID: head?.id, reqKind: head?.reqKind,
                                questions: agent.pendingQuestions, choices: agent.pendingChoices)
        }
        if let item = AgentsSummary.load().agents.first(where: { $0.machine == id && $0.pane == pane }) {
            let state = AgentInfo.State(rawValue: item.state) ?? .unknown
            let what = "\(AgentInfo.shortName(ofKind: item.kind)) \(state.alertVerb(needsUser: item.needsUser))"
            let subtitle = [item.workspace, item.machineName].compactMap { $0 }.joined(separator: " · ")
            return AlertPreview(title: what, subtitle: subtitle, body: "", kind: item.kind, state: item.state,
                                machineName: item.machineName)
        }
        return nil
    }
}

/// Immediate staging sheet shown when tapping a push notification or widget while SSH/Tailnet is reconnecting.
/// Shows the decrypted/cached alert summary, live connection status, quick actions, and transitions smoothly
/// straight into the live Pane the instant it arrives.
struct DeepLinkStagingSheet: View {
    let target: DeepLinkTarget
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    let onOpenPane: (TabID) -> Void
    let onOpenMachine: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var handoffTriggered = false
    @State private var queuedAction: String?
    @State private var actionBusy = false
    @State private var actionNote: String?
    @StateObject private var guardModel = DecisionGuardModel()

    init(target: DeepLinkTarget, connection: MachineConnection,
         onOpenPane: @escaping (TabID) -> Void, onOpenMachine: @escaping () -> Void) {
        self.target = target
        self.connection = connection
        self.store = connection.store
        self.onOpenPane = onOpenPane
        self.onOpenMachine = onOpenMachine
    }

    private var liveTab: TabID? {
        guard store.isConnected, !store.isSaved else { return nil }
        return store.state.location(of: target.pane)?.tab.id
    }

    private var savedTab: TabID? {
        guard store.isSaved else { return nil }
        return store.state.location(of: target.pane)?.tab.id
    }

    private var paneGoneOnLiveDaemon: Bool {
        store.isConnected && !store.isSaved && store.state != ModelState() && liveTab == nil
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                // Live connection state header
                HStack(spacing: 10) {
                    ConnectionDot(connection: connection)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(target.machineName).font(.headline)
                        Text(paneGoneOnLiveDaemon ? "Connected" : connection.connectionLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !store.isConnected && !connection.cantReach {
                        ProgressView()
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))

                // Cached / decrypted alert summary card
                if let preview = target.preview {
                    VStack(alignment: .leading, spacing: 6) {
                        if !preview.title.isEmpty {
                            Text(DiffText.display(preview.title)).font(.headline)
                        }
                        if !preview.subtitle.isEmpty {
                            Text(DiffText.display(preview.subtitle)).font(.footnote).foregroundStyle(.secondary)
                        }
                        if !preview.body.isEmpty {
                            Text(DiffText.display(preview.body))
                                .font(preview.requestID != nil && preview.reqKind == .permission ? .callout.monospaced() : .callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 2)
                        }
                        if let policy = Self.pickerPolicy(for: preview) {
                            // Antigravity's picker question, to read only: nothing here answers. The sheet
                            // hands off to the Pane once connected, where the answer bar is.
                            VStack(alignment: .leading, spacing: 6) {
                                AgentAnswerOptionsList(policy: policy)
                                if let text = policy.viewOnlyText {
                                    Text(text)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .accessibilityIdentifier("answerNote")
                                }
                            }
                            .padding(.top, 4)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("stagingAnswerOptions")
                        }
                        stagingQuickActions(for: preview)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("stagingAlertPreview")
                }

                if let actionNote {
                    Text(actionNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if paneGoneOnLiveDaemon {
                    Label("This pane is no longer open on \(target.machineName).", systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Open \(target.machineName)", action: onOpenMachine)
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                } else if connection.cantReach {
                    Text(connection.cantReachReason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        connection.reconnect("staging-retry")
                    } label: {
                        Label("Reconnect to \(target.machineName)", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("stagingReconnect")
                } else {
                    Text("Opening Pane \(target.pane) as soon as \(target.machineName) connects…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let savedTab, !paneGoneOnLiveDaemon {
                    Button {
                        onOpenPane(savedTab)
                    } label: {
                        Label("View Cached Preview Now", systemImage: "clock.arrow.circlepath")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("stagingOpenSaved")
                }

                Spacer()
            }
            .padding(16)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Opening Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear {
                guardModel.sync(requestID: target.preview?.requestID, scopeKey: "\(target.machineID.uuidString)/\(target.pane)")
                checkHandoff()
            }
            .onChange(of: store.state) { _, _ in checkHandoff() }
            .onChange(of: store.isConnected) { _, _ in checkHandoff() }
            .onChange(of: store.phase) { _, _ in checkHandoff() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                guardModel.becameActive()
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// The first question of an Antigravity picker question in `preview`, as a view-only policy
    /// (`.notOffered`: "Answer in the terminal"); nil for anything else. A preview has no `question` id,
    /// so nothing can be sent for it from here, whatever the daemon offers.
    static func pickerPolicy(for preview: AlertPreview) -> AgentAnswerPolicy? {
        guard (preview.requestID ?? "").isEmpty, preview.kind == "antigravity", !preview.questions.isEmpty else { return nil }
        return AgentInfo(kind: "antigravity", state: .waiting, source: "hook", questions: preview.questions)
            .answerPolicy(canAnswer: true)
    }

    @ViewBuilder
    private func stagingQuickActions(for preview: AlertPreview) -> some View {
        if let requestID = preview.requestID, !requestID.isEmpty {
            if preview.reqKind == .plan {
                PlanDecisionView(
                    requestKey: "\(target.machineID.uuidString)/\(target.pane)/\(requestID)",
                    requestID: requestID,
                    guardModel: guardModel,
                    compact: false,
                    allowImmediateSubmit: !actionBusy && store.isConnected && !store.isSaved,
                    onApprove: { runStagingDecision(requestID: requestID, decision: .allow) },
                    onRequestChanges: { reason in runStagingDecision(requestID: requestID, decision: .deny, reason: reason) }
                )
                .padding(.top, 6)
            } else {
                HStack(spacing: 8) {
                    Button {
                        runStagingDecision(requestID: requestID, decision: .allow)
                    } label: {
                        Label(queuedAction == "allow" ? "Allowing…" : "Allow", systemImage: "checkmark")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(TriageActionButtonStyle(fill: .green, text: .white))
                    .disabled(actionBusy || !store.isConnected || store.isSaved || !guardModel.canDecide(requestID: requestID))
                    .accessibilityIdentifier("stagingAllow")

                    Button(role: .destructive) {
                        runStagingDecision(requestID: requestID, decision: .deny)
                    } label: {
                        Label(queuedAction == "deny" ? "Denying…" : "Deny", systemImage: "xmark")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .red))
                    .disabled(actionBusy || !store.isConnected || store.isSaved || !guardModel.canDecide(requestID: requestID))
                    .accessibilityIdentifier("stagingDeny")
                }
                .padding(.top, 6)
            }
        } else if ["waiting", "done", "error"].contains(preview.state ?? "") {
            Button {
                actionBusy = true
                queuedAction = "resolve"
                connection.ackAgent(target.pane)
                actionNote = "Resolve sent."
                actionBusy = false
            } label: {
                Label("Resolve", systemImage: "checkmark")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
            .disabled(actionBusy || !store.isConnected || store.isSaved)
            .padding(.top, 6)
            .accessibilityIdentifier("stagingResolve")
        }
    }

    private func runStagingDecision(requestID: String, decision: PermissionDecision, reason: String? = nil) {
        guard guardModel.begin(requestID: requestID, decision: decision) else { return }
        actionBusy = true
        queuedAction = decision.rawValue
        actionNote = nil
        Task {
            switch await connection.decide(target.pane, request: requestID, decision: decision, message: reason) {
            case .done:
                guardModel.finish(requestID: requestID, error: nil)
                actionNote = decision == .allow ? "Allowed." : "Denied."
            case .alreadyAnswered:
                guardModel.finish(requestID: requestID, error: BackendError(code: "stale", message: "Already answered"))
                actionNote = "Already answered."
            case .failed(let msg):
                guardModel.finish(requestID: requestID, error: BackendError(code: "failed", message: msg))
                actionNote = "Couldn't answer: \(msg)"
            }
            actionBusy = false
            queuedAction = nil
        }
    }

    private func checkHandoff() {
        guard !handoffTriggered, let tab = liveTab else { return }
        handoffTriggered = true
        onOpenPane(tab)
    }
}

/// The regular-width layout: machines with their workspaces and tabs (and the agents) in a sidebar, the
/// selected machine or tab beside it.
struct SplitRootView: View {
    @EnvironmentObject private var machines: MachineList
    @EnvironmentObject private var connections: Connections
    @EnvironmentObject private var navigator: Navigator
    @State private var editing: Machine?
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var replying: AgentRow?
    @State private var history: AgentRow?
    @State private var showingSettings = false
    @State private var showingTriageDeck = false

    private var needsYouCount: Int { AgentRow.needsYouCount(connections.agentRows) }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $navigator.selection) {
                AgentsSection(rows: connections.agentRows, connections: connections, open: { row in
                    navigator.open(.pane(row.machineID, row.tab, row.pane))
                }, replying: $replying, history: $history)
                ForEach(machines.all) { machine in
                    SidebarMachine(machine: machine, connection: connections.connection(for: machine), editing: $editing)
                }
            }
            .listStyle(.sidebar)
            .agentSheets(replying: $replying, history: $history, connections: connections)
            .refreshable { await connections.refresh(machines.all) }
            .navigationTitle("Clotho")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if needsYouCount >= 2 {
                        Button { showingTriageDeck = true } label: {
                            Label("Triage \(needsYouCount)", systemImage: "rectangle.stack.fill")
                        }
                        .tint(.orange)
                        .accessibilityIdentifier("triageDeckButton")
                    }
                    Button { navigator.quickOpen = true } label: { Label("Quick Open", systemImage: "magnifyingglass") }
                    Button { navigator.guide = .addMachine } label: { Label("Add machine", systemImage: "plus") }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { showingSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                        Button { navigator.guide = .firstRun } label: { Label("Welcome Guide", systemImage: "questionmark.circle") }
                        AppearancePicker()
                        KeepPreviewsToggle()
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
        } detail: {
            NavigationStack {
                detail
            }
            .id(navigator.selection)
        }
        .sheet(item: $editing) { machine in
            MachineEditor(machine: machine) { machines.save($0) }
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SettingsView()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingSettings = false } } }
            }
        }
        .fullScreenCover(isPresented: $showingTriageDeck) {
            AgentTriageDeckSheet(connections: connections) { row in
                navigator.open(.pane(row.machineID, row.tab, row.pane))
            }
        }
        .background {
            Button("Toggle Sidebar") {
                withAnimation { columns = columns == .detailOnly ? .all : .detailOnly }
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .hidden()
        }
    }

    @ViewBuilder private var detail: some View {
        switch navigator.selection {
        case .machine(let id):
            if let machine = machines.machine(id) {
                MachineView(connection: connections.connection(for: machine)) { tab, interactive in
                    navigator.open(.pane(id, tab, 0), interactive: interactive)
                }
            }
        case .tab(let id, let tab):
            if let machine = machines.machine(id) {
                let connection = connections.connection(for: machine)
                PaneScreen(connection: connection, initialTab: tab, initialPane: navigator.initialPane,
                           startInteractive: navigator.isInteractiveSelection(.tab(id, tab)),
                           onTabChange: {
                               navigator.initialPane = nil
                               navigator.selection = .tab(id, $0)
                           },
                           onTabGone: { navigator.selection = .machine(id) })
                    .onAppear { connection.connect() }
            }
        case nil:
            ContentUnavailableView {
                Label("Choose a tab", systemImage: "sidebar.left")
            } description: {
                Text(machines.all.isEmpty ? "Add a machine to start." : "Pick a machine or one of its tabs in the sidebar, or press ⌘P to find one.")
            } actions: {
                if machines.all.isEmpty { Button("Add a Machine") { navigator.guide = .addMachine }.buttonStyle(.borderedProminent) }
            }
        }
    }
}

/// One machine in the sidebar: its row (selects the machine), then each workspace's tabs once connected.
private struct SidebarMachine: View {
    let machine: Machine
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    @Binding var editing: Machine?
    @EnvironmentObject private var machines: MachineList
    @EnvironmentObject private var connections: Connections
    @SceneStorage private var expanded: Bool

    init(machine: Machine, connection: MachineConnection, editing: Binding<Machine?>) {
        self.machine = machine
        self.connection = connection
        store = connection.store
        _editing = editing
        _expanded = SceneStorage(wrappedValue: true, "SidebarExpanded-\(machine.id)")
    }

    var body: some View {
        Section(isExpanded: $expanded) {
            NavigationLink(value: SidebarItem.machine(machine.id)) {
                Label {
                    HStack {
                        Text("Overview")
                        Spacer()
                        ConnectionDot(connection: connection)
                    }
                } icon: {
                    Image(systemName: machine.kind == .localSocket ? "laptopcomputer" : "server.rack")
                }
            }
            .contextMenu { machineMenu }
            ForEach(store.state.workspaces) { workspace in
                let current = workspace.id == store.focusedWorkspace?.id
                Text(workspace.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(current ? Color.selection : .secondary)
                    .padding(.top, 4)
                    .selectionDisabled()
                    .accessibilityLabel(current ? "\(workspace.name), current" : workspace.name)
                ForEach(workspace.tabs) { tab in
                    NavigationLink(value: SidebarItem.tab(machine.id, tab.id)) {
                        Label(store.displayTitle(of: tab),
                              systemImage: tab.layout.panes.count > 1 ? "rectangle.split.2x1" : "terminal")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(alignment: .bottom) {
                                if let progress = store.tabProgress(tab) {
                                    ProgressStrip(progress: progress).offset(y: 5).accessibilityHidden(true)
                                }
                            }
                    }
                    .accessibilityValue(store.tabProgress(tab)?.spokenText ?? "")
                    .contextMenu {
                        Button(role: .destructive) { connection.run("Close tab") { try await $0.closeTab(tab.id) } } label: {
                            Label("Close Tab", systemImage: "xmark")
                        }
                    }
                }
            }
        } header: {
            Text(machine.displayName)
                .contextMenu { machineMenu }
        }
        .onAppear { connection.connect() }
    }

    @ViewBuilder private var machineMenu: some View {
        if machine.kind == .ssh {
            Button { editing = machine } label: { Label("Edit", systemImage: "pencil") }
            Button { connections.disconnect(machine) } label: {
                Label(machine.devDirs == true ? "Disconnect and remove test clothod" : "Disconnect", systemImage: "bolt.horizontal.circle")
            }
            Button(role: .destructive) {
                connections.forget(machine.id)
                machines.delete(machine.id)
            } label: { Label("Delete", systemImage: "trash") }
        }
    }
}
