import ClothoKit
import SwiftUI
import UIKit
import UserNotifications

/// The Settings tab (a sheet on the iPad): notifications, done-turn push preference, alert decision log,
/// each machine's summaries, remote agent status hooks (behind explicit confirmation), display preferences,
/// machine settings, welcome guide, and versions.
struct SettingsView: View {
    @EnvironmentObject private var machines: MachineList
    @EnvironmentObject private var connections: Connections
    @EnvironmentObject private var navigator: Navigator
    @ObservedObject private var push = PushRegistrar.shared
    @AppStorage(AppearanceChoice.storageKey) private var appearance = AppearanceChoice.system
    @AppStorage(ThemeChoice.storageKey) private var terminalTheme = ThemeChoice.followAppearance
    @AppStorage(TerminalPreferences.useMetalKey) private var useMetalRenderer = true
    @State private var notifications: UNAuthorizationStatus?

    var body: some View {
        Form {
            notificationsSection
            summariesSection
            agentStatusSection
            Section("Display") {
                Picker(selection: $appearance) {
                    ForEach(AppearanceChoice.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Appearance", systemImage: "circle.lefthalf.filled")
                }
                .accessibilityIdentifier("appearancePicker")
                KeepPreviewsToggle()
            }
            Section {
                Picker(selection: $terminalTheme) {
                    ForEach(ThemeChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                } label: {
                    Label("Terminal Theme", systemImage: "paintpalette")
                }
                .accessibilityIdentifier("themePicker")
                Toggle(isOn: $useMetalRenderer) {
                    Label("GPU Acceleration (Metal)", systemImage: "cpu")
                }
                .accessibilityIdentifier("metalRendererToggle")
            } header: {
                Text("Terminal")
            } footer: {
                Text("Uses Metal for smooth 120Hz terminal rendering, falling back to CoreGraphics automatically when unavailable.")
            }
            if !machines.all.isEmpty {
                Section {
                    ForEach(machines.all) { machine in
                        NavigationLink {
                            MachineSettingsView(connection: connections.connection(for: machine))
                        } label: {
                            Label(machine.displayName, systemImage: machine.kind == .localSocket ? "laptopcomputer" : "server.rack")
                        }
                    }
                } header: {
                    Text("Machines")
                } footer: {
                    Text("Each machine's scrollback, notification policy, and start at login. They live on the machine, so every device sees the same.")
                }
            }
            Section {
                Button { navigator.guide = .firstRun } label: { Label("Welcome Guide", systemImage: "questionmark.circle") }
            }
            aboutSection
            #if CLOTHO_TAILNET
            Section("Developer") {
                NavigationLink {
                    TailnetTestView()
                } label: {
                    Label("Tailnet Test", systemImage: "network")
                }
            }
            #endif
        }
        .navigationTitle("Settings")
        .onChange(of: appearance) { AppearanceChoice.applyToAllWindows() }
        .onChange(of: terminalTheme) { ThemeChoice.notifyChanged() }
        .onChange(of: useMetalRenderer) { TerminalPreferences.notifyMetalChanged() }
        .task { await readNotifications() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await readNotifications() }
        }
    }

    private func readNotifications() async {
        notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    // MARK: Notifications

    private var notificationsSection: some View {
        Section {
            switch notifications {
            case .authorized, .provisional, .ephemeral:
                Label("Notifications are on", systemImage: "bell.badge")
            case .denied:
                Button { openSystemSettings() } label: { Label("Turn On in Settings", systemImage: "bell.slash") }
            case .notDetermined:
                Button {
                    Task { _ = await AgentNotifier.shared.requestPermission(); await readNotifications() }
                } label: { Label("Allow Notifications", systemImage: "bell") }
            default:
                ProgressView()
            }
            Picker(selection: $push.donePush) {
                Text("Auto").tag(DonePushPreference.auto)
                Text("Always").tag(DonePushPreference.always)
                Text("Never").tag(DonePushPreference.never)
            } label: {
                Label("Finished Turns", systemImage: "checkmark.circle")
            }
            .accessibilityIdentifier("donePushPicker")
            ForEach(machines.all.filter { $0.kind == .ssh }) { machine in
                Toggle(isOn: Binding(get: { machine.alerts ?? true }, set: { on in
                    var changed = machine
                    changed.alerts = on
                    machines.save(changed)
                })) {
                    Text("Alerts from \(machine.displayName)")
                }
            }
            if !machines.all.isEmpty {
                NavigationLink {
                    PushLogView(connections: connections, machines: machines.all)
                } label: {
                    Label("Why Didn't It Alert?", systemImage: "questionmark.bubble")
                }
                .accessibilityIdentifier("whyDidntItAlert")
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Urgent prompts (permissions, questions, errors) break through as Time Sensitive alerts. Finished turns follow your choice above: Auto respects each machine's mode and minimum turn time.")
        }
    }

    // MARK: Summaries

    private var connected: [MachineConnection] {
        machines.all.map { connections.connection(for: $0) }.filter { $0.store.isConnected }
    }

    @ViewBuilder private var summariesSection: some View {
        let live = connected
        Section {
            if live.isEmpty {
                Text("Connect to a machine to change this.").foregroundStyle(.secondary)
            }
            ForEach(live, id: \.machine.id) { connection in
                SummaryToggle(connection: connection)
            }
        } header: {
            Text("Summarize Agent Messages")
        } footer: {
            Text("Claude Haiku, on each machine with its own Claude login, rewrites what an agent said into a sentence or two for notifications and the Agents list. Off: the message itself, without Markdown. A permission request always shows its exact command too.")
        }
    }

    // MARK: Agent status

    private var agentStatusSection: some View {
        let live = connected
        return Section {
            if live.isEmpty {
                Text("Connect to a machine to check or install Claude Code, Codex, Antigravity, and Copilot hooks.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(live, id: \.machine.id) { connection in
                    NavigationLink {
                        RemoteHooksView(connection: connection)
                    } label: {
                        AgentHooksSummaryRow(connection: connection)
                    }
                    .accessibilityIdentifier("agentHooks-\(connection.machine.displayName)")
                }
            }
        } header: {
            Text("Agent Status")
        } footer: {
            Text("Inspect and install agent status hooks on each machine. Clotho always asks you to confirm the exact config files before writing anything.")
        }
    }

    // MARK: About

    private var aboutSection: some View {
        Section("About") {
            LabeledContent("Clotho", value: Self.appVersion)
            if let clothod = Self.bundledClothod {
                LabeledContent("clothod in this app", value: clothod)
            }
        }
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    /// The clothod version this app installs on machines (its packed dist's manifest).
    static var bundledClothod: String? {
        guard let url = Bundle.main.url(forResource: "dist", withExtension: nil)?.appendingPathComponent("manifest.json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["version"] as? String
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}

/// One machine's row inside Settings › Agent Status.
private struct AgentHooksSummaryRow: View {
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore

    init(connection: MachineConnection) {
        self.connection = connection
        self.store = connection.store
    }

    var body: some View {
        LabeledContent {
            if !store.features.contains(.hooks) {
                Text("Update clothod").foregroundStyle(.secondary)
            } else {
                Text(RemoteHooksHelper.summary(store.hooks)).foregroundStyle(.secondary)
            }
        } label: {
            Label(connection.machine.displayName, systemImage: "bolt.badge.checkmark")
        }
        .task(id: store.hello?.instance) {
            guard store.isConnected, store.features.contains(.hooks), store.hooks == nil else { return }
            _ = try? await store.loadHooks()
        }
    }
}

extension SettingsView {
    static func healthCaption(_ health: DaemonSettings.RewriteHealth?, alerts: Bool) -> (text: String, failing: Bool)? {
        guard alerts, let health else { return nil }
        return health.problemCaption
    }
}

/// One machine's "Summarize agent messages" switch (`notification_rewrite`, clothod 0.1.29).
private struct SummaryToggle: View {
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    @State private var busy = false
    @State private var error: String?

    init(connection: MachineConnection) {
        self.connection = connection
        store = connection.store
    }

    private var name: String { connection.machine.displayName }

    private var health: (text: String, failing: Bool)? {
        SettingsView.healthCaption(store.settings?.notificationRewriteHealth, alerts: store.hello?.features.contains(.alerts) == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if store.hello?.features.contains(.summary) != true {
                LabeledContent(name, value: "Update clothod")
                    .foregroundStyle(.secondary)
            } else if let on = store.settings?.notificationRewrite {
                Toggle(name, isOn: Binding(get: { on }, set: { change($0) }))
                    .disabled(busy)
                    .accessibilityIdentifier("summarize-\(name)")
                if let health {
                    Text(health.text)
                        .font(.caption)
                        .foregroundStyle(health.failing ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("summarizeHealth-\(name)")
                }
            } else {
                LabeledContent(name) { ProgressView() }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .task(id: store.hello?.instance) {
            guard store.hello?.features.contains(.settings) == true else { return }
            do { _ = try await store.loadSettings() } catch { self.error = error.localizedDescription }
        }
    }

    private func change(_ on: Bool) {
        busy = true
        error = nil
        Task {
            do { _ = try await store.changeSettings(.init(notificationRewrite: on)) } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}
