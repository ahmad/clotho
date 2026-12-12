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

    /// Agents whose hook can be installed or updated: never a retired kind (an older daemon's `gemini`), and
    /// never a conflict or invalid file.
    static func installableTargets(from hooks: [AgentHookStatus]) -> [AgentHookStatus] {
        AgentHookStatus.listed(hooks).filter(\.offersInstall)
    }

    /// Compact summary line for Settings rows ("2 of 4 installed", "All installed", "Not set up"). It counts the
    /// listed rows only, so an older daemon's `gemini` that isn't installed is not one of them.
    static func summary(_ hooks: [AgentHookStatus]?) -> String {
        let listed = AgentHookStatus.listed(hooks ?? [])
        guard !listed.isEmpty else { return "Check status" }
        let installed = listed.filter { $0.isThere && $0.upToDate && $0.status != .outdated }.count
        let outdated = listed.filter { !$0.isRetired && $0.isThere && ($0.status == .outdated || !$0.upToDate) }.count
        if outdated > 0 { return "\(outdated) update\(outdated == 1 ? "" : "s") available" }
        if installed == 0 { return "Not set up" }
        if installed == listed.count { return "All installed" }
        return "\(installed) of \(listed.count) installed"
    }

    /// True when status has loaded, none of the current agents has Clotho's hook, and at least one of them is on
    /// the machine and can take it (used for the calm contextual Inbox card). Retired kinds don't count either
    /// way: a `gemini` an older daemon reports never raises the card.
    static func shouldSuggestSetup(_ hooks: [AgentHookStatus]?) -> Bool {
        let current = (hooks ?? []).filter { !$0.isRetired }
        guard !current.isEmpty, !current.contains(where: \.isThere) else { return false }
        return current.contains { $0.dirExists && $0.offersInstall }
    }

    /// A line under the agent's file: what its hook adds, or that the kind is retired.
    static func note(for agent: String) -> String? {
        switch agent {
        case "antigravity":
            return "Without the hook Clotho still shows running, waiting and done; the hook adds the prompt, the tool and the conversation to resume."
        case "gemini":
            return "Gemini CLI hooks are retired; Antigravity replaced it."
        default:
            return nil
        }
    }

    /// Why a conflict or invalid file can't take the hook, in the Mac's words (mac/Sources/Clotho/AgentHooks.swift).
    static func problem(for hook: AgentHookStatus) -> String? {
        let file = hook.file.isEmpty ? "its settings file" : hook.file
        switch hook.status {
        case .conflict:
            return "Can\u{2019}t install: another hook named \u{201C}clotho\u{201D} is already in \(file)"
        case .invalid:
            return "Can\u{2019}t install: \(file) isn\u{2019}t valid \(file.hasSuffix(".toml") ? "TOML" : "JSON")"
        default:
            return nil
        }
    }

    /// Debug builds can show canned statuses in place of the machine's (`-PreviewHooks older|conflict|invalid`),
    /// for UI tests and screenshots. Nothing is installed or removed while one is on.
    static var preview: [AgentHookStatus]? {
        #if DEBUG
        func line(_ agent: String, _ status: AgentHookStatus.Status, _ file: String, error: String? = nil) -> AgentHookStatus {
            let there = status == .installed || status == .outdated
            return AgentHookStatus(agent: agent, status: status, installed: there, upToDate: status == .installed,
                                   file: file, exists: status != .notInstalled, dirExists: true, error: error)
        }
        let claude = line("claude", .installed, "~/.claude/settings.json")
        let copilot = line("copilot", .notInstalled, "~/.copilot/hooks/clotho.json")
        let antigravityFile = "~/.gemini/config/hooks.json"
        switch UserDefaults.standard.string(forKey: "PreviewHooks") {
        case "older":
            return [claude, line("codex", .outdated, "~/.codex/config.toml"),
                    line("gemini", .installed, "~/.gemini/settings.json"), copilot]
        case "conflict":
            return [claude, line("codex", .installed, "~/.codex/config.toml"),
                    line("antigravity", .conflict, antigravityFile, error: "hooks.json has a clotho key that isn't clotho's"),
                    copilot]
        case "invalid":
            return [claude, line("codex", .installed, "~/.codex/config.toml"),
                    line("antigravity", .invalid, antigravityFile, error: "expected value at line 1 column 1"),
                    copilot]
        default:
            return nil
        }
        #else
        return nil
        #endif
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

    /// The targets the operation acts on. An install never takes a retired kind (`gemini`) or a conflict or
    /// invalid file, whatever it was given; an uninstall takes them all.
    var acted: [AgentHookStatus] {
        switch operation {
        case .install: return targets.filter(\.offersInstall)
        case .uninstall: return targets
        }
    }

    /// Always named one by one: `hooks.install` without agents would mean every agent the daemon knows.
    var agents: [String] { acted.map(\.agent) }
    var files: [String] { acted.map(\.file).filter { !$0.isEmpty } }

    var buttonTitle: String {
        switch operation {
        case .install:
            let allUpdates = !acted.isEmpty && acted.allSatisfy(\.isThere)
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
    /// The lines to show: the machine's, without a retired kind that isn't there (or a debug preview's).
    private var hooks: [AgentHookStatus] { AgentHookStatus.listed(RemoteHooksHelper.preview ?? store.hooks ?? []) }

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
                            Label(installable.allSatisfy(\.isThere) ? "Update All Hooks…" : "Install Missing Hooks…",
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
                    Text("Hooks report working, waiting and finished turns from each coding agent, and Claude Code's permission prompts. Clotho creates a backup before editing any config file.")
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
        // A conflict or invalid file gets Clotho's own sentence; any other status keeps what the daemon said.
        let trouble = RemoteHooksHelper.problem(for: hook) ?? hook.error
        VStack(alignment: .leading, spacing: 6) {
            // One VoiceOver element: the agent's name, its status, its file, the note and what's wrong.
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
                if let note = RemoteHooksHelper.note(for: hook.agent) {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let trouble, !trouble.isEmpty {
                    Text(trouble)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            if hook.offersInstall || hook.isThere {
                HStack(spacing: 12) {
                    if hook.offersInstall {
                        Button(hook.isThere ? "Update…" : "Install…") {
                            confirming = HookConfirmAction(operation: .install, targets: [hook])
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(mutating)
                        .accessibilityIdentifier("hookInstall-\(hook.agent)")
                    }
                    if hook.isThere {
                        Button("Uninstall…", role: .destructive) {
                            confirming = HookConfirmAction(operation: .uninstall, targets: [hook])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(mutating)
                        .accessibilityIdentifier("hookUninstall-\(hook.agent)")
                    }
                }
                .frame(minHeight: 44)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hookRow-\(hook.agent)")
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
        // A preview's lines aren't the machine's: nothing is sent. Nor is an install with nothing left to install
        // (an empty list must never reach the daemon, where no agents means all of them).
        guard RemoteHooksHelper.preview == nil, !action.agents.isEmpty else {
            confirming = nil
            return
        }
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
                    ForEach(action.acted) { hook in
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
