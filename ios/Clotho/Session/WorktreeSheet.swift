import ClothoKit
import SwiftUI

/// Helper for validating worktree branch names and mapping known coding agents to safe launch commands.
enum WorktreeLaunchOption: String, CaseIterable, Identifiable {
    case shell = ""
    case claude
    case codex
    case opencode
    case gemini
    case copilot
    case aider
    case amp
    case cursor

    var id: String { rawValue }

    var title: String {
        if self == .shell { return "Shell only" }
        return AgentKind.of(rawValue).name
    }

    var symbolName: String {
        if self == .shell { return "terminal" }
        return AgentKind.of(rawValue).symbolName
    }

    /// The CLI command typed into the new worktree's login shell after creation, or nil for plain shell.
    var command: String? {
        switch self {
        case .shell: return nil
        case .claude: return "claude"
        case .codex: return "codex"
        case .opencode: return "opencode"
        case .gemini: return "gemini"
        case .copilot: return "gh copilot"
        case .aider: return "aider"
        case .amp: return "amp"
        case .cursor: return "cursor-agent"
        }
    }

    /// Preview of the worktree folder name as clothod creates it: `<repo>-<name with / as ->`.
    static func folderPreview(repo: String, branchName: String) -> String {
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return "\(repo)-\(trimmed.replacingOccurrences(of: "/", with: "-"))"
    }

    /// Client-side quick sanity check matching `GitText.worktreeError` (daemon remains authoritative).
    static func isValidBranchName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 100, !trimmed.hasPrefix("-"), !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/"), !trimmed.contains(".."), !trimmed.contains("//") else { return false }
        return trimmed.unicodeScalars.allSatisfy { s in
            (0x30...0x39).contains(s.value) || (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value)
                || s == "." || s == "_" || s == "-" || s == "/"
        }
    }
}

/// Sheet for creating a new git worktree on a new branch in a fresh Tab (or Workspace) and optionally launching
/// a coding agent inside it (`Hello.Feature.worktree`).
struct NewWorktreeAgentSheet: View {
    @ObservedObject var connection: MachineConnection
    let workspaceID: WorkspaceID?
    let workspaceName: String?
    let sourceCwd: String
    let repoName: String
    let currentBranch: String?
    let onCreated: (TabID, PaneID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var branchName = ""
    @State private var baseRef = ""
    @State private var createInNewWorkspace: Bool
    @State private var launchOption: WorktreeLaunchOption = .claude
    @State private var creating = false
    @State private var errorMessage: String?
    @FocusState private var nameFocused: Bool

    init(
        connection: MachineConnection,
        workspaceID: WorkspaceID?,
        workspaceName: String?,
        sourceCwd: String,
        repoName: String,
        currentBranch: String?,
        onCreated: @escaping (TabID, PaneID) -> Void
    ) {
        self.connection = connection
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.sourceCwd = sourceCwd
        self.repoName = repoName
        self.currentBranch = currentBranch
        self.onCreated = onCreated
        _createInNewWorkspace = State(initialValue: workspaceID == nil)
    }

    private var trimmedName: String { branchName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBase: String? {
        let b = baseRef.trimmingCharacters(in: .whitespacesAndNewlines)
        return b.isEmpty ? nil : b
    }
    private var canSubmit: Bool {
        !creating && WorktreeLaunchOption.isValidBranchName(trimmedName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Branch name (e.g. feat/auth)", text: $branchName)
                        .focused($nameFocused)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("worktreeNameField")

                    TextField("Base ref (default: \(currentBranch ?? "HEAD"))", text: $baseRef)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("worktreeBaseField")
                } header: {
                    Text("Worktree Branch")
                } footer: {
                    let folder = WorktreeLaunchOption.folderPreview(repo: repoName, branchName: trimmedName)
                    if !folder.isEmpty {
                        Text("Creates folder \(DiffText.display(folder)) beside \(DiffText.display(repoName)) on a new branch.")
                    } else {
                        Text("Each agent gets its own isolated checkout beside \(DiffText.display(repoName)) so parallel agents never edit the same files.")
                    }
                }

                Section("Agent") {
                    Picker("Launch", selection: $launchOption) {
                        ForEach(WorktreeLaunchOption.allCases) { option in
                            Label(option.title, systemImage: option.symbolName).tag(option)
                        }
                    }
                    .accessibilityIdentifier("worktreeAgentPicker")
                }

                if let workspaceName {
                    Section("Destination") {
                        Picker("Open in", selection: $createInNewWorkspace) {
                            Text("New Tab in \(workspaceName)").tag(false)
                            Text("New Workspace").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("worktreeErrorText")
                    }
                }
            }
            .navigationTitle("New Agent in Worktree")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(creating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "Creating…" : "Create") { createWorktree() }
                        .disabled(!canSubmit)
                        .accessibilityIdentifier("worktreeCreateButton")
                }
            }
            .onAppear {
                nameFocused = true
            }
        }
    }

    private func createWorktree() {
        guard canSubmit else { return }
        creating = true
        errorMessage = nil
        let request = WorktreeRequest(name: trimmedName, base: trimmedBase)
        let spawn = SpawnOptions(cwd: sourceCwd)
        let backend = connection.store.backend
        let machineName = connection.machine.displayName
        let launchCommand = launchOption.command
        let canReply = connection.canReply
        let targetWorkspace = createInNewWorkspace ? nil : workspaceID
        let newWorkspaceTitle = trimmedName

        Task { @MainActor in
            do {
                let tabID: TabID
                let paneID: PaneID
                if let targetWorkspace {
                    let created = try await backend.createTab(in: targetWorkspace, spawn: spawn, worktree: request)
                    tabID = created.tab
                    paneID = created.pane
                } else {
                    let created = try await backend.createWorkspace(name: newWorkspaceTitle, spawn: spawn, worktree: request)
                    tabID = created.tab
                    paneID = created.pane
                }
                if let launchCommand, canReply {
                    Task {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        try? await backend.sendKeys(paneID, text: launchCommand, keys: ["enter"])
                    }
                }
                creating = false
                onCreated(tabID, paneID)
                dismiss()
            } catch {
                creating = false
                if (error as? BackendError)?.code == "disconnected", !error.worktreeLeftBehind {
                    errorMessage = "The connection to \(machineName) dropped. The worktree may still have been created."
                } else {
                    errorMessage = GitText.worktreeError(error, machine: machineName)
                }
            }
        }
    }
}

/// Manages git worktrees (`worktree.list` / `worktree.remove`, feature `git.v2`, clothod 0.1.35).
/// Always asks for confirmation before removing a worktree, and only passes `force: true` after a second
/// explicit confirmation if git reports uncommitted changes.
struct WorktreesManagerSheet: View {
    @ObservedObject var connection: MachineConnection
    let paneID: PaneID
    var onCreateNew: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var worktrees: [WorktreeInfo] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var confirmingRemove: WorktreeInfo?
    @State private var confirmingForceRemove: (worktree: WorktreeInfo, reason: String)?
    @State private var busyPath: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading && worktrees.isEmpty {
                    ProgressView("Loading worktrees…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if worktrees.isEmpty {
                    ContentUnavailableView(
                        "No Worktrees",
                        systemImage: "arrow.triangle.branch",
                        description: Text(errorMessage ?? "No worktrees were reported for this repository.")
                    )
                } else {
                    List {
                        if let errorMessage {
                            Section {
                                Text(errorMessage).font(.footnote).foregroundStyle(.red)
                            }
                        }
                        Section {
                            ForEach(worktrees) { wt in
                                worktreeRow(wt)
                            }
                        } header: {
                            Text("Worktrees (\(worktrees.count))")
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { await load() }
                }
            }
            .navigationTitle("Worktrees")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if let onCreateNew, connection.store.features.contains(.worktree) {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            dismiss()
                            onCreateNew()
                        } label: {
                            Label("New Worktree", systemImage: "plus")
                        }
                    }
                }
            }
            .task { await load() }
            .confirmationDialog(
                "Remove worktree?",
                isPresented: Binding(get: { confirmingRemove != nil }, set: { if !$0 { confirmingRemove = nil } }),
                titleVisibility: .visible
            ) {
                if let wt = confirmingRemove {
                    Button("Remove Worktree", role: .destructive) {
                        confirmingRemove = nil
                        Task { await remove(wt, force: false) }
                    }
                }
            } message: {
                if let wt = confirmingRemove {
                    Text("Removes \(DiffText.display(wt.path)) if it has no uncommitted changes.")
                }
            }
            .confirmationDialog(
                "Force remove worktree?",
                isPresented: Binding(get: { confirmingForceRemove != nil }, set: { if !$0 { confirmingForceRemove = nil } }),
                titleVisibility: .visible
            ) {
                if let item = confirmingForceRemove {
                    Button("Force Remove (Discard Changes)", role: .destructive) {
                        confirmingForceRemove = nil
                        Task { await remove(item.worktree, force: true) }
                    }
                }
            } message: {
                if let item = confirmingForceRemove {
                    Text("\(item.reason)\n\nForce removing \(DiffText.display(item.worktree.path)) permanently discards any uncommitted files in that checkout.")
                }
            }
        }
    }

    private func worktreeRow(_ wt: WorktreeInfo) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(DiffText.display(wt.branch ?? (wt.detached ? "@\(wt.head ?? "detached")" : "bare")))
                        .font(.subheadline.weight(.semibold))
                    if wt.isMain {
                        Text("Main")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    if wt.locked {
                        Text("Locked")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    if wt.prunable {
                        Text("Prunable")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(DiffText.display(wt.path))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if busyPath == wt.path {
                ProgressView()
            } else if !wt.isMain && !wt.locked {
                Button(role: .destructive) {
                    confirmingRemove = wt
                } label: {
                    Image(systemName: "trash")
                        .frame(minWidth: 36, minHeight: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(wt.branch ?? wt.path)")
            }
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        loading = true
        errorMessage = nil
        do {
            worktrees = try await connection.store.worktreeList(paneID)
        } catch {
            errorMessage = GitText.diffError(error, machine: connection.machine.displayName)
        }
        loading = false
    }

    private func remove(_ wt: WorktreeInfo, force: Bool) async {
        busyPath = wt.path
        errorMessage = nil
        do {
            _ = try await connection.store.worktreeRemove(paneID, path: wt.path, force: force)
            worktrees.removeAll { $0.path == wt.path }
        } catch {
            let reason = DiffText.display((error as? BackendError)?.message ?? error.localizedDescription)
            if !force && (reason.lowercased().contains("modified") || reason.lowercased().contains("untracked") || reason.lowercased().contains("force") || (error as? BackendError)?.code == "git_failed") {
                confirmingForceRemove = (wt, reason)
            } else {
                errorMessage = "Couldn't remove worktree: \(reason)"
            }
        }
        busyPath = nil
    }
}
