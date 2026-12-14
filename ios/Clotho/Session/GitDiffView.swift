import ClothoKit
import SwiftUI
import UIKit

// MARK: - Syntax & Word-Diff Line Attribution

/// Shared syntax-tinted & intra-line word-diff formatter operating strictly on `DiffText.display`-sanitized lines.
/// Used by `GitDiffView`, `PaneBriefingView`, and read-only `FileViewer`.
enum DiffLineFormatter {
    static func attributed(
        line: String,
        path: String? = nil,
        wordHighlight: NSRange? = nil,
        highlightColor: Color? = nil
    ) -> AttributedString {
        let safe = DiffText.display(line)
        var out = AttributedString(safe)
        let spans = DiffSyntaxTokenizer.tokenize(safe, path: path)
        for span in spans {
            guard let swiftRange = Range(span.range, in: safe),
                  let lower = AttributedString.Index(swiftRange.lowerBound, within: out),
                  let upper = AttributedString.Index(swiftRange.upperBound, within: out) else { continue }
            out[lower..<upper].foregroundColor = color(for: span.kind)
            if span.kind == .comment {
                out[lower..<upper].font = .system(size: 12, design: .monospaced).italic()
            }
        }
        if let wordHighlight, let highlightColor,
           let swiftRange = Range(wordHighlight, in: safe),
           let lower = AttributedString.Index(swiftRange.lowerBound, within: out),
           let upper = AttributedString.Index(swiftRange.upperBound, within: out) {
            out[lower..<upper].backgroundColor = highlightColor
        }
        return out
    }

    static func color(for kind: DiffSyntaxTokenizer.TokenKind) -> Color {
        switch kind {
        case .keyword: return .purple
        case .string: return .red
        case .comment: return .secondary
        case .number: return .blue
        case .type: return .teal
        }
    }

    /// Computes paired intra-line word-diff highlights for unified diff runs (consecutive removed lines
    /// followed by consecutive added lines, paired index-by-index matching `Hunk.sideBySideRows`).
    static func unifiedWordHighlights(for lines: [GitDiff.Line]) -> [Int: NSRange] {
        var result: [Int: NSRange] = [:]
        var i = 0
        while i < lines.count {
            if lines[i].kind != .removed {
                i += 1
                continue
            }
            let remStart = i
            while i < lines.count, lines[i].kind == .removed { i += 1 }
            let remEnd = i
            let addStart = i
            while i < lines.count, lines[i].kind == .added { i += 1 }
            let addEnd = i
            let pairs = min(remEnd - remStart, addEnd - addStart)
            for p in 0..<pairs {
                let pair = DiffWordDiff.highlight(removed: lines[remStart + p].text, added: lines[addStart + p].text)
                if let r = pair.removedRange { result[remStart + p] = r }
                if let a = pair.addedRange { result[addStart + p] = a }
            }
        }
        return result
    }
}

// MARK: - Diff-to-Agent Comment Target & Sheet

struct DiffCommentTarget: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let startLine: Int?
    let endLine: Int?
    let preview: String?

    var referenceBadge: String {
        DiffCommentFormatter.format(path: path, startLine: startLine, endLine: endLine, note: "")
    }
}

/// Inline sheet that formats `@path:L42-L50: <note>` via `ClothoKit.DiffCommentFormatter` and sends it
/// directly to the Pane's agent (`pane.keys`).
struct DiffCommentSheet: View {
    let target: DiffCommentTarget
    let onSend: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @FocusState private var focused: Bool

    static let quickSuggestions = ["Explain this change", "Add a unit test", "Check edge cases"]

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(target.referenceBadge)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(2)
                        .accessibilityIdentifier("diffCommentBadge")
                    if let preview = target.preview, !preview.isEmpty {
                        Text(DiffText.display(preview))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Self.quickSuggestions, id: \.self) { suggestion in
                            Button(suggestion) {
                                note = suggestion
                                focused = true
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.primary)
                        }
                    }
                }

                TextField("Comment for agent…", text: $note, axis: .vertical)
                    .focused($focused)
                    .lineLimit(2...6)
                    .padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("diffCommentField")

                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle("Comment to Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        let formatted = DiffCommentFormatter.format(
                            path: target.path,
                            startLine: target.startLine,
                            endLine: target.endLine,
                            note: note
                        )
                        onSend(formatted)
                        dismiss()
                    }
                    .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("diffCommentSend")
                }
            }
            .onAppear {
                focused = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focused = true }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Changes & Diff Sheet / Drawer

/// Full Changes & Diff sheet presented from `GitStrip` (and reusable in iPad's side-by-side Diff drawer).
struct GitDiffSheet: View {
    @ObservedObject var connection: MachineConnection
    let paneID: PaneID
    var onOpenWorktreeSheet: (() -> Void)? = nil
    var onOpenWorktreesManager: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GitDiffView(
                connection: connection,
                paneID: paneID,
                onOpenWorktreeSheet: onOpenWorktreeSheet,
                onOpenWorktreesManager: onOpenWorktreesManager
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// Native Git Changes, Unified / Side-by-Side Diff, Branch Commits, and Diff-to-Agent Commenting view backed
/// by `ClothoKit.ChangesStore`.
struct GitDiffView: View {
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    let paneID: PaneID
    var embeddedDrawer: Bool = false
    var onOpenWorktreeSheet: (() -> Void)? = nil
    var onOpenWorktreesManager: (() -> Void)? = nil

    @StateObject private var changesStore = ChangesStore()
    @State private var section: SectionTab = .uncommitted
    @State private var commitsState: CommitsState = .idle
    @State private var showingDetail = false
    @State private var commentTarget: DiffCommentTarget?
    @State private var sentToast: String?
    @Environment(\.horizontalSizeClass) private var sizeClass

    enum SectionTab: String, CaseIterable, Identifiable {
        case uncommitted = "Uncommitted"
        case branch = "Branch"
        case commits = "Commits"
        var id: String { rawValue }
    }

    enum CommitsState: Equatable {
        case idle
        case loading
        case loaded(GitCommitsResult)
        case failed(String)
    }

    init(
        connection: MachineConnection,
        paneID: PaneID,
        embeddedDrawer: Bool = false,
        onOpenWorktreeSheet: (() -> Void)? = nil,
        onOpenWorktreesManager: (() -> Void)? = nil
    ) {
        self.connection = connection
        self.store = connection.store
        self.paneID = paneID
        self.embeddedDrawer = embeddedDrawer
        self.onOpenWorktreeSheet = onOpenWorktreeSheet
        self.onOpenWorktreesManager = onOpenWorktreesManager
    }

    private var pane: Pane? { store.state.pane(paneID) }

    private var hasCommitsFeature: Bool { store.features.contains(.gitV2) }

    private var availableTabs: [SectionTab] {
        var tabs: [SectionTab] = [.uncommitted]
        if hasBranchTab { tabs.append(.branch) }
        if hasCommitsFeature { tabs.append(.commits) }
        return tabs
    }

    private var hasBranchTab: Bool {
        if case let .loaded(changes) = changesStore.list {
            return changes.branchChanges != nil || GitText.branchReason(changes.branchReason) != nil
        }
        return pane?.git?.changes?.branch != nil || GitText.branchReason(pane?.git?.changes?.reason) != nil
    }

    private var currentTarget: ChangesStore.Target {
        ChangesStore.Target(
            machine: connection.id.uuidString,
            machineName: connection.machine.displayName,
            pane: paneID,
            git: pane?.git,
            featureOn: store.features.contains(.gitChanges),
            connected: store.isConnected && !store.isSaved,
            tokenOn: store.features.contains(.gitChangesToken)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if let git = pane?.git {
                headerBar(git: git)
            }
            if availableTabs.count > 1 {
                Picker("Changes section", selection: $section) {
                    ForEach(availableTabs) { tab in
                        Text(tabLabel(tab)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .accessibilityIdentifier("changesSectionPicker")
            }

            Divider()

            Group {
                switch section {
                case .uncommitted, .branch:
                    changesBody
                case .commits:
                    commitsBody
                }
            }
        }
        .navigationTitle("Changes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if onOpenWorktreeSheet != nil || onOpenWorktreesManager != nil {
                    Menu {
                        if let onOpenWorktreeSheet, store.features.contains(.worktree) {
                            Button { onOpenWorktreeSheet() } label: {
                                Label("New Agent in Worktree…", systemImage: "arrow.triangle.branch")
                            }
                        }
                        if let onOpenWorktreesManager, store.features.contains(.gitV2) {
                            Button { onOpenWorktreesManager() } label: {
                                Label("Manage Worktrees…", systemImage: "square.stack.3d.up")
                            }
                        }
                    } label: {
                        Label("Worktrees", systemImage: "arrow.triangle.branch")
                    }
                    .accessibilityIdentifier("changesWorktreeMenu")
                }
                Button {
                    if section == .commits {
                        Task { await loadCommits() }
                    } else {
                        changesStore.refresh()
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("changesRefresh")
            }
        }
        .overlay(alignment: .bottom) {
            if let sentToast {
                Text(sentToast)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .multilineTextAlignment(.center)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 18))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: $commentTarget) { target in
            DiffCommentSheet(target: target) { formatted in
                sendCommentToAgent(formatted)
            }
        }
        .navigationDestination(isPresented: $showingDetail) {
            diffDetailDestination
        }
        .onAppear {
            configureStore()
            changesStore.setFocused(currentTarget)
            changesStore.isVisible = true
            if section == .commits { Task { await loadCommits() } }
        }
        .onDisappear {
            changesStore.isVisible = false
        }
        .onChange(of: currentTarget) { _, target in
            changesStore.setFocused(target)
        }
        .onChange(of: section) { _, newSection in
            if newSection == .commits {
                Task { await loadCommits() }
            }
        }
        .onChange(of: availableTabs) { _, tabs in
            if !tabs.contains(section) { section = .uncommitted }
        }
    }

    private func configureStore() {
        changesStore.backend = { [weak connection] _ in connection?.store.backend }
        changesStore.paneGit = { [weak connection] _, id in
            guard let store = connection?.store else { return (false, nil) }
            let found = store.state.pane(id)
            return (found != nil, found?.git)
        }
        changesStore.isAppActive = { UIApplication.shared.applicationState == .active }
        changesStore.keepsSelection = embeddedDrawer
    }

    private func tabLabel(_ tab: SectionTab) -> String {
        switch tab {
        case .uncommitted:
            if case let .loaded(changes) = changesStore.list {
                return "Uncommitted (\(changes.uncommitted.total))"
            }
            if let n = pane?.git?.changes?.uncommitted.files {
                return "Uncommitted (\(n))"
            }
            return "Uncommitted"
        case .branch:
            if case let .loaded(changes) = changesStore.list, let b = changes.branchChanges {
                return "Branch (\(b.total))"
            }
            if let n = pane?.git?.changes?.branch?.files {
                return "Branch (\(n))"
            }
            return "Branch"
        case .commits:
            if case let .loaded(result) = commitsState {
                return "Commits (\(result.commits.count))"
            }
            return "Commits"
        }
    }

    private func headerBar(git: PaneGit) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(DiffText.display(git.summary))
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if let changes = git.changes, let summary = ChangeCountText.compact(changes) {
                Text(summary)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground))
        .accessibilityIdentifier("changesHeaderBar")
    }

    // MARK: Changes List

    @ViewBuilder
    private var changesBody: some View {
        switch changesStore.list {
        case .none:
            ContentUnavailableView(
                "Changes unavailable",
                systemImage: "doc.text.magnifyingglass",
                description: Text("Update clothod on \(connection.machine.displayName) to view diffs here.")
            )
        case .notARepo:
            ContentUnavailableView(
                "Not a Git Repository",
                systemImage: "folder",
                description: Text("This pane isn't inside a git work tree.")
            )
        case .unknown(let reason, let pending):
            VStack(spacing: 12) {
                if pending { ProgressView() }
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loading:
            ProgressView("Loading changes…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            ContentUnavailableView(
                "Working Tree Clean",
                systemImage: "checkmark.circle",
                description: Text("No uncommitted or branch changes in this work tree.")
            )
            .accessibilityIdentifier("changesCleanState")
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Load Changes", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { changesStore.refresh() }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded(let changes):
            if embeddedDrawer {
                // Inside iPad side-by-side drawer: show file list or selected diff inline with back bar.
                if changesStore.selection != nil {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Button {
                                changesStore.keepsSelection = false
                                changesStore.select(nil, group: section == .branch ? .branch : .uncommitted)
                                changesStore.keepsSelection = true
                            } label: {
                                Label("Files", systemImage: "chevron.left")
                                    .font(.caption.weight(.semibold))
                            }
                            Spacer()
                            diffStepperButtons
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.bar)
                        Divider()
                        diffDetailView
                    }
                } else {
                    fileList(for: changes)
                }
            } else {
                fileList(for: changes)
            }
        }
    }

    @ViewBuilder
    private func fileList(for changes: GitChanges) -> some View {
        let group: GitChangeGroup = section == .branch ? .branch : .uncommitted
        let files: [GitChangedFile] = group == .uncommitted
            ? changes.uncommitted.files
            : (changes.branchChanges?.files ?? [])
        let more: Int = group == .uncommitted
            ? changes.uncommitted.more
            : (changes.branchChanges?.more ?? 0)

        if group == .branch, changes.branchChanges == nil {
            ContentUnavailableView(
                "No Branch Diff",
                systemImage: "arrow.triangle.branch",
                description: Text(GitText.branchReason(changes.branchReason) ?? "This pane is on the base branch.")
            )
        } else if files.isEmpty {
            ContentUnavailableView(
                group == .uncommitted ? "No Uncommitted Changes" : "No Branch Changes",
                systemImage: "checkmark.circle",
                description: Text(group == .uncommitted ? "All local edits are committed." : "No commits differ from the base branch.")
            )
        } else {
            List {
                if group == .branch, let branch = changes.branchChanges {
                    Section {
                        HStack {
                            Label("vs \(DiffText.display(branch.base))", systemImage: "arrow.left.arrow.right")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(branch.commits) \(branch.commits == 1 ? "commit" : "commits")")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    ForEach(files, id: \.path) { file in
                        Button {
                            changesStore.select(file, group: group)
                            if !embeddedDrawer { showingDetail = true }
                        } label: {
                            GitChangedFileRow(file: file)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("changedFile:\(file.path)")
                    }
                    if more > 0 {
                        Text("\(more) more files not shown")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .accessibilityIdentifier("changesFileList")
        }
    }

    @ViewBuilder
    private var diffDetailDestination: some View {
        diffDetailView
            .navigationTitle(changesStore.selectedFile.map { DiffText.display($0.name) } ?? "Diff")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    diffStepperButtons
                }
            }
    }

    private var diffStepperButtons: some View {
        HStack(spacing: 12) {
            Button { changesStore.step(by: -1) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(changesStore.files.count < 2)
            .accessibilityLabel("Previous file")

            Button { changesStore.step(by: 1) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(changesStore.files.count < 2)
            .accessibilityLabel("Next file")
        }
    }

    @ViewBuilder
    private var diffDetailView: some View {
        switch changesStore.diff {
        case .none:
            ContentUnavailableView("Select a File", systemImage: "doc.text", description: Text("Pick a changed file to inspect its diff."))
        case .loading:
            ProgressView("Loading diff…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .undiffable:
            ContentUnavailableView("Diff Unavailable", systemImage: "exclamationmark.doc", description: Text("Clotho can't ask git for this file by its path."))
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Load Diff", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { changesStore.refresh() }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded(let diff):
            GitDiffContentView(
                diff: diff,
                preferSideBySide: sizeClass == .regular && !embeddedDrawer,
                canComment: connection.canReply,
                onComment: { target in commentTarget = target }
            )
        }
    }

    // MARK: Commits Tab

    @ViewBuilder
    private var commitsBody: some View {
        switch commitsState {
        case .idle, .loading:
            ProgressView("Loading commits…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Load Commits", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { Task { await loadCommits() } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded(let result):
            if result.commits.isEmpty {
                ContentUnavailableView("No Commits", systemImage: "clock", description: Text("No commits found for this branch."))
            } else {
                List {
                    Section {
                        ForEach(result.commits) { commit in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(DiffText.display(commit.subject))
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                HStack(spacing: 6) {
                                    Text(DiffText.display(commit.shortSha))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(Color.accentColor)
                                    Text("·").foregroundStyle(.tertiary)
                                    Text(DiffText.display(commit.author))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(RelativeTime.compact(since: commit.authoredDate))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        if result.branchOnly, let base = result.base {
                            Text("Commits on \(DiffText.display(result.branch ?? "HEAD")) since \(DiffText.display(base))")
                        } else {
                            Text("Recent commits on \(DiffText.display(result.branch ?? "HEAD"))")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .accessibilityIdentifier("changesCommitsList")
            }
        }
    }

    private func loadCommits() async {
        guard hasCommitsFeature else { return }
        commitsState = .loading
        do {
            let result = try await store.gitCommits(paneID, limit: 30)
            commitsState = .loaded(result)
        } catch {
            commitsState = .failed(GitText.diffError(error, machine: connection.machine.displayName))
        }
    }

    private func sendCommentToAgent(_ formatted: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { @MainActor in
            // Said only once the daemon took it: an agent asking with its picker refuses typed text.
            let failure = await connection.sendReply(to: paneID, text: formatted, keys: ["enter"])
            let message = failure?.message ?? "Comment sent to agent"
            withAnimation { sentToast = message }
            // A refusal is a sentence, not two words: it stays up long enough to read.
            DispatchQueue.main.asyncAfter(deadline: .now() + (failure == nil ? 2.0 : 4.0)) {
                withAnimation { if sentToast == message { sentToast = nil } }
            }
        }
    }
}

// MARK: - File Row

struct GitChangedFileRow: View {
    let file: GitChangedFile

    private var folder: String? {
        let parts = file.path.split(separator: "/")
        guard parts.count > 1 else { return nil }
        return parts.dropLast().joined(separator: "/")
    }

    private var badgeColor: Color {
        switch file.status {
        case .added, .untracked: return .green
        case .modified, .renamed: return .orange
        case .deleted: return .red
        case .conflicted: return .purple
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(file.status.letter)
                .font(.caption.monospaced().weight(.bold))
                .foregroundStyle(badgeColor)
                .frame(width: 22, height: 22)
                .background(badgeColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                .accessibilityLabel(file.status.word)

            VStack(alignment: .leading, spacing: 2) {
                Text(DiffText.display(file.name))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let oldPath = file.oldPath {
                    Text("from \(DiffText.display(oldPath))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                } else if let folder {
                    Text(DiffText.display(folder))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 6)

            if file.binary {
                Text("Binary")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            } else if let stats = ChangeCountText.lines(added: file.added, removed: file.removed) {
                Text(stats)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// MARK: - Unified & Side-by-Side Diff Content Renderer

/// Renders one `GitDiff`'s hunks in either unified mode (iPhone default) or side-by-side mode (`sideBySideRows()`,
/// iPad default), with syntax highlighting, intra-line word-diff shading, and tap-to-comment on any hunk or line.
struct GitDiffContentView: View {
    let diff: GitDiff
    var preferSideBySide: Bool = false
    var canComment: Bool = true
    var onComment: ((DiffCommentTarget) -> Void)? = nil

    @State private var sideBySide: Bool

    init(
        diff: GitDiff,
        preferSideBySide: Bool = false,
        canComment: Bool = true,
        onComment: ((DiffCommentTarget) -> Void)? = nil
    ) {
        self.diff = diff
        self.preferSideBySide = preferSideBySide
        self.canComment = canComment
        self.onComment = onComment
        _sideBySide = State(initialValue: preferSideBySide)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                fileSummaryHeader

                if diff.binary {
                    ContentUnavailableView("Binary File", systemImage: "doc.fill", description: Text("Binary diffs aren't displayed inline."))
                        .padding(.top, 24)
                } else if diff.hunks.isEmpty {
                    ContentUnavailableView("No Text Changes", systemImage: "doc.text", description: Text("This file has no diff hunks (for example a mode change or empty file)."))
                        .padding(.top, 24)
                } else {
                    if diff.truncated {
                        Label("Diff truncated for size; showing the leading hunks.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                    }
                    ForEach(Array(diff.hunks.enumerated()), id: \.offset) { index, hunk in
                        hunkCard(hunk, index: index)
                    }
                }
            }
            .padding(.vertical, 10)
        }
        .background(Color(.systemGroupedBackground))
        .accessibilityIdentifier("gitDiffContent")
    }

    private var fileSummaryHeader: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(DiffText.display(diff.path))
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Text(diff.status.word.capitalized)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if !diff.binary {
                        Text("+\(diff.added) \u{2212}\(diff.removed)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 6)
            if preferSideBySide && !diff.binary && !diff.hunks.isEmpty {
                Picker("Diff Layout", selection: $sideBySide) {
                    Text("Unified").tag(false)
                    Text("Split").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 148)
                .accessibilityIdentifier("diffLayoutToggle")
            }
        }
        .padding(.horizontal, 12)
    }

    private func hunkCard(_ hunk: GitDiff.Hunk, index: Int) -> some View {
        let rangeEnd = max(hunk.newStart, hunk.newStart + max(1, hunk.newLines) - 1)
        return VStack(alignment: .leading, spacing: 0) {
            // Hunk header with direct "Comment" button for the whole hunk
            HStack(spacing: 6) {
                let headerSuffix = hunk.header.isEmpty ? "" : " \(DiffText.display(hunk.header))"
                Text("@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@\(headerSuffix)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if canComment, let onComment {
                    Button {
                        onComment(DiffCommentTarget(
                            path: diff.path,
                            startLine: hunk.newStart > 0 ? hunk.newStart : nil,
                            endLine: hunk.newStart > 0 ? rangeEnd : nil,
                            preview: hunk.header.isEmpty ? hunk.lines.first?.text : hunk.header
                        ))
                    } label: {
                        Label("Comment", systemImage: "text.bubble")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("commentHunk-\(index)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill).opacity(0.65))

            Divider()

            if sideBySide {
                sideBySideHunk(hunk)
            } else {
                unifiedHunk(hunk)
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .padding(.horizontal, 10)
    }

    private func unifiedHunk(_ hunk: GitDiff.Hunk) -> some View {
        let wordHighlights = DiffLineFormatter.unifiedWordHighlights(for: hunk.lines)
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(hunk.lines.enumerated()), id: \.offset) { idx, line in
                    let highlight = wordHighlights[idx]
                    unifiedLineRow(line, wordHighlight: highlight)
                }
            }
            .frame(minWidth: 340, alignment: .leading)
        }
    }

    private func unifiedLineRow(_ line: GitDiff.Line, wordHighlight: NSRange?) -> some View {
        let rowBg = lineBackground(for: line.kind)
        let wordBg = wordHighlightBackground(for: line.kind)
        let attr = DiffLineFormatter.attributed(
            line: line.text,
            path: diff.path,
            wordHighlight: wordHighlight,
            highlightColor: wordBg
        )
        let rowContent = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(line.old.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 30, alignment: .trailing)
            Text(line.new.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 30, alignment: .trailing)
            Text(marker(for: line.kind))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(markerColor(for: line.kind))
                .frame(width: 10, alignment: .center)
            Text(attr)
                .font(.system(size: 12, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBg)
        .contentShape(Rectangle())

        return Group {
            if canComment, let onComment {
                Button {
                    let lineNum = line.new ?? line.old
                    onComment(DiffCommentTarget(path: diff.path, startLine: lineNum, endLine: lineNum, preview: line.text))
                } label: {
                    rowContent
                }
                .buttonStyle(.plain)
            } else {
                rowContent
            }
        }
    }

    private func sideBySideHunk(_ hunk: GitDiff.Hunk) -> some View {
        let rows = hunk.sideBySideRows()
        return LazyVStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                let wordPair: DiffWordDiff.Pair? = {
                    if let old = row.old, let new = row.new, old.kind == .removed, new.kind == .added {
                        return DiffWordDiff.highlight(removed: old.text, added: new.text)
                    }
                    return nil
                }()
                HStack(alignment: .top, spacing: 0) {
                    sideColumnCell(line: row.old, number: row.old?.old, wordHighlight: wordPair?.removedRange)
                    Divider()
                    sideColumnCell(line: row.new, number: row.new?.new, wordHighlight: wordPair?.addedRange)
                }
            }
        }
    }

    private func sideColumnCell(line: GitDiff.Line?, number: Int?, wordHighlight: NSRange?) -> some View {
        let content = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(number.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 32, alignment: .trailing)
            if let line {
                Text(DiffLineFormatter.attributed(
                    line: line.text,
                    path: diff.path,
                    wordHighlight: wordHighlight,
                    highlightColor: wordHighlightBackground(for: line.kind)
                ))
                .font(.system(size: 12, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(3)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(line.map { lineBackground(for: $0.kind) } ?? Color(.tertiarySystemFill).opacity(0.25))
        .contentShape(Rectangle())

        return Group {
            if let line, canComment, let onComment {
                Button {
                    let lineNum = line.new ?? line.old
                    onComment(DiffCommentTarget(path: diff.path, startLine: lineNum, endLine: lineNum, preview: line.text))
                } label: {
                    content
                }
                .buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    private func marker(for kind: GitDiff.Line.Kind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "\u{2212}"
        case .context: return " "
        }
    }

    private func markerColor(for kind: GitDiff.Line.Kind) -> Color {
        switch kind {
        case .added: return .green
        case .removed: return .red
        case .context: return .secondary
        }
    }

    private func lineBackground(for kind: GitDiff.Line.Kind) -> Color {
        switch kind {
        case .added: return Color.green.opacity(0.13)
        case .removed: return Color.red.opacity(0.13)
        case .context: return .clear
        }
    }

    private func wordHighlightBackground(for kind: GitDiff.Line.Kind) -> Color? {
        switch kind {
        case .added: return Color.green.opacity(0.28)
        case .removed: return Color.red.opacity(0.28)
        case .context: return nil
        }
    }
}
