import ClothoKit
import SwiftUI

/// One machine's clothod settings (protocol.md "Settings", "Start at login", "3-tier alerts and policy",
/// and "Hooks RPC"): scrollback, notification policy, minimum turn time, alert decision log, hooks, and login item.
struct MachineSettingsView: View {
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    @State private var error: String?
    @State private var serviceError: String?
    @State private var healthError: String?
    @State private var loadingHealth = false
    @State private var busy = false

    init(connection: MachineConnection) {
        self.connection = connection
        store = connection.store
    }

    private var features: Set<Hello.Feature> { store.hello?.features ?? [] }
    private var name: String { connection.machine.displayName }

    var body: some View {
        List {
            if !store.isConnected {
                Section { Text("Connect to \(name) to see its settings.").foregroundStyle(.secondary) }
            } else {
                notificationPolicySection
                daemonHealthSection
                scrollbackSection
                loginSection
                hooksSection
                alertsSection
            }
            if let error {
                Section { Text(error).font(.callout).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: store.hello?.instance) { await load() }
    }

    private func load() async {
        guard store.isConnected else { return }
        do {
            if features.contains(.settings) { try await store.loadSettings() }
        } catch {
            self.error = error.localizedDescription
        }
        if features.contains(.hooks) {
            _ = try? await store.loadHooks()
        }
        if features.contains(.daemonHealth) {
            await refreshHealth()
        }
        guard features.contains(.service), !connection.machine.isTestInstall else { return }
        do {
            try await store.loadService()
            serviceError = nil
        } catch {
            serviceError = error.localizedDescription
        }
    }

    private func perform(_ work: @escaping () async throws -> Void) {
        busy = true
        error = nil
        Task {
            do { try await work() } catch { self.error = error.localizedDescription }
            busy = false
        }
    }

    private func refreshHealth() async {
        guard store.isConnected, features.contains(.daemonHealth), !loadingHealth else { return }
        loadingHealth = true
        healthError = nil
        do {
            _ = try await store.loadHealth()
        } catch {
            healthError = error.localizedDescription
        }
        loadingHealth = false
    }

    // MARK: Daemon Health (`daemon.health`, clothod 0.1.36)

    @ViewBuilder private var daemonHealthSection: some View {
        if features.contains(.daemonHealth) {
            Section {
                if let health = store.health {
                    LabeledContent("Version", value: DaemonHealthFormatter.versionText(health))
                    LabeledContent("Uptime", value: DaemonHealthFormatter.uptime(health.uptimeSecs))
                    LabeledContent("Panes / Clients", value: "\(health.panes) / \(health.clients)")
                    if let serve = DaemonHealthFormatter.memory(health.serveRssBytes) {
                        LabeledContent("Server Memory", value: serve)
                    }
                    if let holder = DaemonHealthFormatter.memory(health.holderRssBytes) {
                        LabeledContent("Holder Memory", value: holder)
                    }
                    LabeledContent("Push Devices", value: "\(health.pushDevices)")
                    if let rewrite = health.rewriteHealth {
                        LabeledContent("Summaries", value: DaemonHealthFormatter.rewriteSummary(rewrite))
                    }
                } else if loadingHealth {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Checking daemon health…").font(.callout).foregroundStyle(.secondary)
                    }
                } else if let healthError {
                    Text(healthError).font(.callout).foregroundStyle(.secondary)
                }
                Button {
                    Task { await refreshHealth() }
                } label: {
                    Label(loadingHealth ? "Refreshing…" : "Refresh Health", systemImage: "arrow.clockwise")
                }
                .disabled(loadingHealth)
                .accessibilityIdentifier("refreshDaemonHealth")
            } header: {
                Text("Daemon Health")
            } footer: {
                Text("Live process telemetry from clothod on \(name) (privacy-safe: no file paths or error strings).")
            }
            .accessibilityIdentifier("daemonHealthSection")
        }
    }

    // MARK: Notification Policy (`alerts.v2`)

    @ViewBuilder private var notificationPolicySection: some View {
        if features.contains(.alertsV2) {
            Section {
                if let settings = store.settings {
                    Picker("Default Mode", selection: Binding(
                        get: { settings.notifyMode ?? .smart },
                        set: { mode in perform { _ = try await store.setNotifyPolicy(scope: .machine, mode: .some(mode)) } }
                    )) {
                        ForEach(NotifyMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("machineNotifyModePicker")

                    if let minSecs = settings.minTurnSecs, let range = settings.limits.minTurnSecs {
                        Picker("Quiet Short Turns Under", selection: Binding(
                            get: { minSecs },
                            set: { secs in perform { _ = try await store.changeSettings(.init(minTurnSecs: secs)) } }
                        )) {
                            ForEach(MinTurnChoices.values(current: minSecs, range: range), id: \.self) { secs in
                                Text(MinTurnChoices.label(secs, default: range.default)).tag(secs)
                            }
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("minTurnSecsPicker")
                    }

                    Toggle("Watch Next Finished Turn", isOn: Binding(
                        get: { settings.watchOnce == true },
                        set: { on in perform { _ = try await store.setNotifyPolicy(scope: .machine, watchOnce: on) } }
                    ))
                    .disabled(busy)
                    .accessibilityIdentifier("machineWatchOnceToggle")

                    if let until = settings.snoozeUntil, until > Date().timeIntervalSince1970 {
                        HStack {
                            Label {
                                Text("Snoozed until \(Date(timeIntervalSince1970: until), format: .dateTime.hour().minute())")
                            } icon: {
                                Image(systemName: "moon.zzz.fill").foregroundStyle(.indigo)
                            }
                            Spacer()
                            Button("Cancel") {
                                perform { _ = try await store.setNotifyPolicy(scope: .machine, snoozeUntil: .some(nil)) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(busy)
                        }
                    } else {
                        HStack(spacing: 10) {
                            Button("Snooze 15m") { snoozeMachine(minutes: 15) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            Button("Snooze 1h") { snoozeMachine(minutes: 60) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .disabled(busy)
                    }
                } else {
                    ProgressView()
                }
                NavigationLink {
                    PushLogView(connection: connection)
                } label: {
                    Label("Why Didn't It Alert?", systemImage: "questionmark.bubble")
                }
            } header: {
                Text("Notification Policy")
            } footer: {
                Text("Smart notifies on permissions, questions, errors, and substantive finished turns (or any turn with git changes). Workspaces and Panes can override this mode.")
            }
        }
    }

    private func snoozeMachine(minutes: Int) {
        let until = Date().timeIntervalSince1970 + Double(minutes * 60)
        perform { _ = try await store.setNotifyPolicy(scope: .machine, snoozeUntil: .some(until)) }
    }

    // MARK: Hooks

    @ViewBuilder private var hooksSection: some View {
        if features.contains(.hooks) {
            Section("Agent Status Hooks") {
                NavigationLink {
                    RemoteHooksView(connection: connection)
                } label: {
                    LabeledContent("Manage Hooks", value: RemoteHooksHelper.summary(store.hooks))
                }
            }
        }
    }

    // MARK: Alerts test

    @ViewBuilder private var alertsSection: some View {
        if connection.supportsPush, connection.alertsOn, PushRegistrar.shared.handle != nil {
            Section {
                Button("Send test alert") { connection.sendTestAlert() }
            } header: {
                Text("Alerts")
            } footer: {
                Text("\(name) sends this iPhone an encrypted alert through the relay, the way it does when an agent needs you while Clotho is closed.")
            }
        }
    }

    // MARK: Scrollback

    @ViewBuilder private var scrollbackSection: some View {
        Section {
            if !features.contains(.settings) {
                Text("Update clothod on \(name) to change its scrollback here.").foregroundStyle(.secondary)
            } else if let settings = store.settings {
                Picker("Scrollback", selection: Binding(get: { settings.scrollbackLines }, set: { lines in
                    perform { _ = try await store.changeSettings(.init(scrollbackLines: lines)) }
                })) {
                    ForEach(ScrollbackChoices.values(current: settings.scrollbackLines, range: settings.limits.scrollbackLines), id: \.self) { lines in
                        Text(ScrollbackChoices.label(lines, default: settings.limits.scrollbackLines.default)).tag(lines)
                    }
                }
                .disabled(busy)
                .accessibilityIdentifier("scrollbackPicker")
            } else {
                ProgressView()
            }
        } header: {
            Text("Scrollback")
        } footer: {
            if let settings = store.settings, features.contains(.settings) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("History each pane keeps on \(name). It costs about 3 MB per 1,000 lines for every pane that fills it (at 120 columns): \(ScrollbackChoices.memory(settings.scrollbackLines)) per pane now. Lowering it drops older history at once.")
                    if let config = settings.config {
                        Text(config).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    // MARK: Start at login

    @ViewBuilder private var loginSection: some View {
        if features.contains(.service) && connection.machine.isTestInstall {
            Section {
                Toggle("Start clothod at login", isOn: .constant(false))
                    .disabled(true)
                    .accessibilityIdentifier("startAtLogin")
            } header: {
                Text("Login")
            } footer: {
                Text("\(name) uses this app's test install of clothod, which never starts at login.")
            }
        } else if features.contains(.service) {
            Section {
                if let serviceError, store.service == nil {
                    Text(serviceError).font(.callout).foregroundStyle(.secondary)
                } else if let service = store.service {
                    Toggle("Start clothod at login", isOn: Binding(get: { service.installed }, set: { on in
                        perform { _ = try await store.setStartsAtLogin(on) }
                    }))
                    .disabled(busy || !LoginService.canToggle(service, testInstall: connection.machine.isTestInstall))
                    .accessibilityIdentifier("startAtLogin")
                    if service.installed && !service.upToDate {
                        Button("Refresh Login Item") { perform { _ = try await store.setStartsAtLogin(true) } }
                            .disabled(busy)
                    }
                } else {
                    ProgressView()
                }
            } header: {
                Text("Login")
            } footer: {
                if let service = store.service {
                    Text(LoginService.footer(service, machine: name, testInstall: connection.machine.isTestInstall))
                }
            }
        } else {
            Section("Login") {
                Text("Update clothod on \(name) to start it at login from here.").foregroundStyle(.secondary)
            }
        }
    }
}

/// Privacy-safe formatting helpers for `ClothoKit.DaemonHealth` (`daemon.health`, clothod 0.1.36).
enum DaemonHealthFormatter {
    static func versionText(_ health: DaemonHealth) -> String {
        let base = DiffText.display(health.version)
        if let build = health.buildId, !build.isEmpty, build != health.version {
            return DiffText.display(build)
        }
        return base.isEmpty ? "unknown" : base
    }

    static func uptime(_ seconds: UInt64) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remMin = minutes % 60
        if hours < 24 { return remMin > 0 ? "\(hours)h \(remMin)m" : "\(hours)h" }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }

    static func memory(_ bytes: UInt64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .memory)
    }

    static func rewriteSummary(_ health: DaemonHealth.SanitizedRewriteHealth, now: Date = Date()) -> String {
        let label: String
        switch health.state {
        case .ok: label = "OK"
        case .failing: label = "Failing"
        case .unknown: label = "Idle"
        case .off: label = "Off"
        case .unavailable: label = "Unavailable"
        }
        if let at = health.at, at > 0 {
            return "\(label) · \(RelativeTime.ago(since: at, now: now))"
        }
        return label
    }
}

/// Choices for `min_turn_secs` (`alerts.v2`, clothod 0.1.34).
enum MinTurnChoices {
    static func values(current: Int, range: DaemonSettings.Range) -> [Int] {
        let presets = [0, 10, 15, 30, 60, 120, 300, range.default, current]
        return Array(Set(presets.filter { $0 >= range.min && $0 <= range.max })).sorted()
    }

    static func label(_ seconds: Int, default: Int) -> String {
        let text: String
        if seconds == 0 {
            text = "Off (alert all)"
        } else if seconds < 60 {
            text = "\(seconds)s"
        } else if seconds % 60 == 0 {
            text = "\(seconds / 60)m"
        } else {
            text = "\(seconds)s"
        }
        return seconds == `default` ? text + " (default)" : text
    }
}

/// The scrollback picker's values: round sizes within the daemon's limits, plus the current value.
enum ScrollbackChoices {
    static func values(current: Int, range: DaemonSettings.Range) -> [Int] {
        let presets = [0, 1000, 2000, 5000, 10000, 20000, 50000, range.default, current]
        return Array(Set(presets.filter { $0 >= range.min && $0 <= range.max })).sorted()
    }

    static func label(_ lines: Int, default: Int) -> String {
        let text = lines == 0 ? "None" : "\(lines.formatted()) lines"
        return lines == `default` ? text + " (default)" : text
    }

    /// clothod's measurement: about 8 MB at 2,000 lines, 31 MB at 10,000, 142 MB at 50,000, per full pane.
    static func memory(_ lines: Int) -> String {
        let mb = max(1, Int((Double(lines) * 0.0029).rounded()))
        return lines == 0 ? "almost nothing" : "about \(mb) MB"
    }
}

/// When the toggle works, and what to say under it.
enum LoginService {
    static func canToggle(_ service: DaemonService, testInstall: Bool) -> Bool {
        service.supported && !testInstall && (service.installed || service.needs.isEmpty)
    }

    static func footer(_ service: DaemonService, machine: String, testInstall: Bool) -> String {
        if testInstall {
            return "\(machine) uses this app's test install of clothod, which never starts at login."
        }
        if let message = service.message, !message.isEmpty, !service.supported || !service.needs.isEmpty {
            return message
        }
        let manager = service.manager == "systemd" ? "a systemd user service" : service.manager == "launchd" ? "a launchd agent" : "a login item"
        if service.installed && !service.upToDate {
            return "clothod starts at login on \(machine) through \(manager), which points at an older clothod. Refresh it to use the current one."
        }
        return service.installed
            ? "clothod starts at login on \(machine) through \(manager), so agents and shells are up before any app connects. Turning it off never stops clothod."
            : "Otherwise clothod starts when an app connects to \(machine)."
    }
}

extension Machine {
    /// A daemon this app started for testing (the dev install dirs, or the simulator's "Local Mac (dev)"),
    /// which must never become a login item.
    var isTestInstall: Bool { devDirs == true || kind == .localSocket }
}
