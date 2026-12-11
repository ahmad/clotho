import ClothoKit
import SwiftUI

/// Pure helpers for displaying and summarizing remote agent hook status (`hooks.status`, clothod 0.1.34).
enum RemoteHooksHelper {
    static func displayName(for agent: String) -> String {
        AgentKind.of(agent).name
    }

    static func statusLabel(for hook: AgentHookStatus) -> (text: String, color: Color) {
        switch hook.status {
        case .installed:
            return (hook.upToDate ? "Installed" : "Update Available", hook.upToDate ? .green : .orange)
        case .outdated:
            return ("Update Available", .orange)
        case .notInstalled:
            return ("Not Installed", .secondary)
        case .conflict:
            return ("Conflict", .red)
        case .invalid:
            return ("Invalid Config", .red)
        case .unknown:
            return ("Unknown", .secondary)
        }
    }

    /// Agents that can be cleanly installed or updated (excluding conflict/invalid entries).
    static func installableTargets(from hooks: [AgentHookStatus]) -> [AgentHookStatus] {
        hooks.filter { $0.status == .notInstalled || $0.status == .outdated || ($0.installed && !$0.upToDate) }
    }

    /// Compact summary line for Settings rows ("2 of 4 installed", "All up to date", "Not set up").
    static func summary(_ hooks: [AgentHookStatus]?) -> String {
        guard let hooks, !hooks.isEmpty else { return "Check status" }
        let installed = hooks.filter { $0.installed && $0.upToDate }.count
        let outdated = hooks.filter { $0.status == .outdated || ($0.installed && !$0.upToDate) }.count
        if outdated > 0 { return "\(outdated) update\(outdated == 1 ? "" : "s") available" }
        if installed == 0 { return "Not set up" }
        if installed == hooks.count { return "All installed" }
        return "\(installed) of \(hooks.count) installed"
    }

    /// True when the machine supports hooks, status has loaded, and at least one detected/local agent directory
    /// exists with zero hooks installed yet (used for the calm contextual Inbox card).
    static func shouldSuggestSetup(_ hooks: [AgentHookStatus]?) -> Bool {
        guard let hooks, !hooks.isEmpty else { return false }
        let anyInstalled = hooks.contains { $0.installed }
        let anyPresentDir = hooks.contains { $0.dirExists && $0.status == .notInstalled }
        return !anyInstalled && anyPresentDir
    }
}

/// Pending user-confirmed hook mutation. `hooks.install` / `hooks.uninstall` MUST NEVER run without showing
/// `HookConfirmSheet` naming the exact remote config files first (CLAUDE.md:65,84).
struct HookConfirmAction: Identifiable, Equatable {
    enum Operation: Equatable {
        case install
        case uninstall
    }

    let id = UUID()
    let operation: Operation
    let targets: [AgentHookStatus]

    var agents: [String] { targets.map(\.agent) }
    var files: [String] { targets.map(\.file).filter { !$0.isEmpty } }

    var buttonTitle: String {
        switch operation {
        case .install:
            let allUpdates = !targets.isEmpty && targets.allSatisfy { $0.installed }
            return allUpdates ? "Update Hooks" : "Install Hooks"
        case .uninstall:
            return "Uninstall Hooks"
        }
    }
}

/// Remote agent hook inspection and user-confirmed installation (`hooks.status` / `hooks.install` / `hooks.uninstall`).
struct RemoteHooksView: View {
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    @State private var loading = false
    @State private var mutating = false
    @State private var error: String?
    @State private var lastResults: [HookInstallResult] = []
    @State private var confirming: HookConfirmAction?

    init(connection: MachineConnection) {
        self.connection = connection
        self.store = connection.store
    }

    private var name: String { connection.machine.displayName }
    private var supported: Bool { store.features.contains(.hooks) }
    private var hooks: [AgentHookStatus] { store.hooks ?? [] }

    var body: some View {
        List {
            if !store.isConnected {
                Section {
                    Text("Connect to \(name) to inspect or manage its agent hooks.")
                        .foregroundStyle(.secondary)
                }
            } else if !supported {
                Section {
                    Text("Update clothod on \(name) to manage agent hooks from this device, or run `clothod hooks install claude` on the machine.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if loading && hooks.isEmpty {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Checking hooks on \(name)…").foregroundStyle(.secondary)
                    }
                }
            } else {
                let installable = RemoteHooksHelper.installableTargets(from: hooks)
                if !installable.isEmpty {
                    Section {
                        Button {
                            confirming = HookConfirmAction(operation: .install, targets: installable)
                        } label: {
                            Label(installable.allSatisfy(\.installed) ? "Update All Hooks…" : "Install Missing Hooks…",
                                  systemImage: "wrench.and.screwdriver")
                        }
                        .disabled(mutating)
                        .accessibilityIdentifier("installAllHooks")
                    } footer: {
                        Text("You will review the exact config files on \(name) before anything is written.")
                    }
                }

                Section {
                    ForEach(hooks) { hook in
                        hookRow(hook)
                    }
                } header: {
                    Text("Agents on \(name)")
                } footer: {
                    Text("Hooks report working, waiting, permission prompts, and finished turns directly from each coding agent. Clotho creates a backup before editing any config file.")
                }

                if !lastResults.isEmpty {
                    Section("Last Change") {
                        ForEach(Array(lastResults.enumerated()), id: \.offset) { _, result in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(RemoteHooksHelper.displayName(for: result.agent)): \(result.message)")
                                    .font(.footnote.weight(.medium))
                                if !result.file.isEmpty {
                                    Text(result.file)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                if let backup = result.backup, !backup.isEmpty {
                                    Text("Backup: \(backup)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if let error {
                    Section {
                        Text(error).font(.callout).foregroundStyle(.red)
                    }
                }
            }
        }
        .navigationTitle("Agent Status · \(name)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(loading || mutating || !store.isConnected)
            }
        }
        .refreshable { await refresh() }
        .task(id: store.hello?.instance) { await refresh() }
        .sheet(item: $confirming) { action in
            HookConfirmSheet(machineName: name, action: action, busy: mutating) {
                Task { await execute(action) }
            }
        }
    }

    @ViewBuilder
    private func hookRow(_ hook: AgentHookStatus) -> some View {
        let badge = RemoteHooksHelper.statusLabel(for: hook)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(RemoteHooksHelper.displayName(for: hook.agent), systemImage: AgentKind.of(hook.agent).symbolName)
                    .font(.body.weight(.medium))
                Spacer()
                Text(badge.text)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(badge.color)
            }
            if !hook.file.isEmpty {
                Text(hook.file)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            if let hookError = hook.error, !hookError.isEmpty {
                Text(hookError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack(spacing: 12) {
                if hook.status == .notInstalled || hook.status == .outdated || (hook.installed && !hook.upToDate) {
                    Button(hook.installed ? "Update…" : "Install…") {
                        confirming = HookConfirmAction(operation: .install, targets: [hook])
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(mutating)
                    .accessibilityIdentifier("hookInstall-\(hook.agent)")
                }
                if hook.installed {
                    Button("Uninstall…", role: .destructive) {
                        confirming = HookConfirmAction(operation: .uninstall, targets: [hook])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(mutating)
                    .accessibilityIdentifier("hookUninstall-\(hook.agent)")
                }
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }

    private func refresh() async {
        guard store.isConnected, supported else { return }
        loading = true
        error = nil
        do {
            _ = try await store.loadHooks()
        } catch {
            self.error = (error as? BackendError)?.message ?? error.localizedDescription
        }
        loading = false
    }

    private func execute(_ action: HookConfirmAction) async {
        mutating = true
        error = nil
        do {
            let result: HooksMutationResult
            switch action.operation {
            case .install:
                result = try await store.installHooks(agents: action.agents)
            case .uninstall:
                result = try await store.uninstallHooks(agents: action.agents)
            }
            lastResults = result.results
            confirming = nil
        } catch {
            self.error = (error as? BackendError)?.message ?? error.localizedDescription
            confirming = nil
        }
        mutating = false
    }
}

/// Explicit confirmation sheet naming the exact config files on the remote machine before calling
/// `hooks.install` or `hooks.uninstall` (CLAUDE.md:65,84).
struct HookConfirmSheet: View {
    let machineName: String
    let action: HookConfirmAction
    let busy: Bool
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(action.operation == .install
                         ? "Clotho will update the following configuration file(s) on \(machineName) so agents report status to clothod. A timestamped .bak backup is saved beside each file before editing."
                         : "Clotho will remove Clotho's hook entries from the following configuration file(s) on \(machineName). A timestamped .bak backup is saved first.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Section("Files on \(machineName)") {
                    ForEach(action.targets) { hook in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(RemoteHooksHelper.displayName(for: hook.agent))
                                .font(.subheadline.weight(.semibold))
                            Text(hook.file.isEmpty ? "(path reported by clothod)" : hook.file)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("hookConfirmFile-\(hook.agent)")
                            Text(hook.exists ? "Existing file will be backed up and updated atomically." : "File will be created.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Divider()
                    Button(role: action.operation == .uninstall ? .destructive : nil, action: confirm) {
                        HStack {
                            Spacer()
                            if busy { ProgressView() } else { Text(action.buttonTitle).font(.headline) }
                            Spacer()
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .accessibilityIdentifier("confirmHooksAction")
                }
                .background(.bar)
            }
            .navigationTitle(action.operation == .install ? "Confirm Hook Install" : "Confirm Hook Uninstall")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(busy)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
