import ClothoKit
import SwiftUI
import UserNotifications

/// The iPhone's (and any narrow window's) three tabs: Agents, Machines and Settings (PLAN.md:549-551).
/// Defaults calmly to Agents without any 8-second auto-tab-flip. Agents carries a Tier-1 badge counting only
/// agents that need action (`AlertCoordinator.countsForBadge`).
struct PhoneTabs: View {
    @EnvironmentObject private var machines: MachineList
    @EnvironmentObject private var connections: Connections
    @EnvironmentObject private var navigator: Navigator

    /// The badge: Tier-1 `needsYou` only (plain Done never inflates the badge).
    private var needingYou: Int { AgentRow.needsYouCount(connections.agentRows) }

    var body: some View {
        TabView(selection: $navigator.tab) {
            AgentsTab()
                .tabItem { Label("Agents", systemImage: "sparkles") }
                .tag(AppTab.agents)
                .badge(needingYou)
            HomeView()
                .tabItem { Label("Machines", systemImage: "server.rack") }
                .tag(AppTab.machines)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        // Every machine connects at launch, whichever tab shows first, so its agents (and the badge) are there.
        .onAppear { machines.all.forEach { connections.connection(for: $0).connect() } }
    }
}

/// The Agents tab: calm contextual inbox cards (notification permission / remote hook setup, never auto-popping
/// modals on connect), followed by Needs you, Done, and Working across every connected machine.
struct AgentsTab: View {
    @EnvironmentObject private var machines: MachineList
    @EnvironmentObject private var connections: Connections
    @EnvironmentObject private var navigator: Navigator
    @State private var replying: AgentRow?
    @State private var history: AgentRow?
    @State private var notifStatus: UNAuthorizationStatus = .authorized
    @AppStorage("InboxNotifCardDismissed") private var notifCardDismissed = false
    @AppStorage("InboxHooksCardDismissed") private var hooksCardDismissed = false
    @State private var hooksSetupMachine: MachineConnection?
    @State private var showingTriageDeck = false

    private var needsYouCount: Int { AgentRow.needsYouCount(connections.agentRows) }

    private var showContextualPrompts: Bool {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-UITesting") && !UserDefaults.standard.bool(forKey: "ShowInboxPrompts") { return false }
        return true
    }

    private var machineNeedingHooks: MachineConnection? {
        guard showContextualPrompts, !hooksCardDismissed else { return nil }
        return machines.all
            .compactMap { connections.existing($0.id) }
            .first { $0.store.isConnected && $0.store.features.contains(.hooks) && RemoteHooksHelper.shouldSuggestSetup($0.store.hooks) }
    }

    private var showNotifCard: Bool {
        showContextualPrompts && !notifCardDismissed && !machines.all.isEmpty && notifStatus == .notDetermined
    }

    var body: some View {
        NavigationStack(path: $navigator.agentsPath) {
            List {
                if showNotifCard {
                    Section {
                        InboxPromptCard(
                            symbol: "bell.badge",
                            title: "Get notified when an agent needs you",
                            bodyText: "Receive Time Sensitive alerts for permission prompts and questions while Clotho is closed.",
                            actionTitle: "Enable Alerts",
                            action: {
                                Task {
                                    _ = await AgentNotifier.shared.requestPermission()
                                    await refreshNotifStatus()
                                }
                            },
                            dismiss: { notifCardDismissed = true }
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
                if let target = machineNeedingHooks {
                    Section {
                        InboxPromptCard(
                            symbol: "bolt.badge.checkmark",
                            title: "Set up agent status on \(target.machine.displayName)",
                            bodyText: "Install hooks so Claude Code, Codex, Antigravity and Copilot report their turns live, and Claude Code its permission prompts.",
                            actionTitle: "Review & Install…",
                            action: { hooksSetupMachine = target },
                            dismiss: { hooksCardDismissed = true }
                        )
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
                AgentsSection(rows: connections.agentRows, connections: connections, open: { row in
                    navigator.open(.pane(row.machineID, row.tab, row.pane))
                }, replying: $replying, history: $history)
            }
            .agentSheets(replying: $replying, history: $history, connections: connections)
            .sheet(item: $hooksSetupMachine) { conn in
                NavigationStack {
                    RemoteHooksView(connection: conn)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { hooksSetupMachine = nil }
                            }
                        }
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 0)
            .refreshable { await connections.refresh(machines.all) }
            .overlay {
                if connections.agentRows.isEmpty && !showNotifCard && machineNeedingHooks == nil {
                    ContentUnavailableView {
                        Label("No agents", systemImage: "sparkles")
                    } description: {
                        Text(machines.all.isEmpty
                             ? "Add a machine, then run a coding agent in one of its panes."
                             : "Coding agents, and any program that reports its status, show here while they run in a pane, and come to the top when they need you.")
                    }
                }
            }
            .navigationTitle("Agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if needsYouCount >= 2 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showingTriageDeck = true } label: {
                            Label("Triage \(needsYouCount)", systemImage: "rectangle.stack.fill")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.orange.opacity(0.18), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("triageDeckButton")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { navigator.quickOpen = true } label: { Label("Quick Open", systemImage: "magnifyingglass") }
                }
            }
            .fullScreenCover(isPresented: $showingTriageDeck) {
                AgentTriageDeckSheet(connections: connections) { row in
                    navigator.open(.pane(row.machineID, row.tab, row.pane))
                }
            }
            .navigationDestination(for: Route.self) { RouteDestination(route: $0) }
            .task { await refreshNotifStatus() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                Task { await refreshNotifStatus() }
            }
        }
    }

    private func refreshNotifStatus() async {
        notifStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

/// Calm, dismissible contextual card in the Agents Inbox (replaces jarring first-connect system modals).
private struct InboxPromptCard: View {
    let symbol: String
    let title: String
    let bodyText: String
    let actionTitle: String
    let action: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(bodyText).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            HStack(spacing: 10) {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Not Now", action: dismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// A machine or a pane, pushed on the Agents or Machines stack.
struct RouteDestination: View {
    let route: Route
    @EnvironmentObject private var machines: MachineList
    @EnvironmentObject private var connections: Connections
    @EnvironmentObject private var navigator: Navigator

    var body: some View {
        switch route {
        case .machine(let id):
            if let machine = machines.machine(id) {
                MachineView(connection: connections.connection(for: machine))
            }
        case .pane(let id, let tab, let pane):
            if let machine = machines.machine(id) {
                let interactive = navigator.isInteractiveOpen(route)
                PaneScreen(connection: connections.connection(for: machine), initialTab: tab, initialPane: pane,
                           startInteractive: interactive)
                    .toolbar(.hidden, for: .tabBar)
            }
        }
    }
}
