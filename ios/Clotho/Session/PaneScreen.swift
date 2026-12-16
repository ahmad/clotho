import ClothoKit
import PhotosUI
import SwiftUI
import UIKit

/// One pane full screen. Starts in Read/Glance Mode for existing panes (leaving desktop Mac PTYs untouched
/// until the user taps the terminal to type or taps "Fit to phone"), docks a slim In-Pane Agent Action Bar
/// whenever the open pane's agent needs attention, shows a floating "↓ Bottom" button when scrolled back, and
/// supports one-handed Tab swipes with subtle page dots on multi-Tab Workspaces.
struct PaneScreen: View {
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    @EnvironmentObject private var connections: Connections
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var tabID: TabID
    @State private var paneID: PaneID?
    @State private var browsingFiles: String?
    @State private var notes = PaneNotes()
    @State private var pickingPhoto = false
    @State private var photo: PhotosPickerItem?
    @AppStorage("FontSize") private var fontSize: Double = Double(Theme.fontSize)
    @AppStorage(AppearanceChoice.storageKey) private var appearance = AppearanceChoice.system
    @AppStorage(ThemeChoice.storageKey) private var terminalTheme = ThemeChoice.followAppearance
    @StateObject private var find: PaneFind
    @State private var finding = false
    @State private var showingHistory: PaneID?
    @State private var replyingRow: AgentRow?
    @State private var dismissedRestore: Set<PaneID> = []
    /// Dual-mode toggle for agent panes (`Briefing` ↔ `Terminal`); defaults to `.terminal` for plain shells
    /// and backwards-compatible terminal-first workflows.
    @State private var displayMode: PaneDisplayMode = .terminal
    /// Git Changes & Diff sheet (iPhone) and side-by-side drawer (iPad).
    @State private var showingChangesSheet = false
    @State private var showingChangesDrawer = false
    /// Worktree creation and management sheets.
    @State private var showingNewWorktree = false
    @State private var showingWorktreesManager = false
    /// 1-Tap Select / Copy Text Sheet payload.
    @State private var copySheetTarget: CopySheetTarget?
    /// Non-blocking inline prompt for pastes >10 KiB (`fileOnly == true` when >2 MiB inline cap).
    @State private var largePastePrompt: LargePastePrompt?
    /// Subtle HUD toast pill over the pane for fast paste / copy / command jump feedback.
    @State private var hudToast: String?
    /// Tracks whether the currently shown pane is in Read/Glance Mode.
    @State private var isGlancing: Bool

    enum PaneDisplayMode: String, CaseIterable, Identifiable {
        case briefing = "Briefing"
        case terminal = "Terminal"
        var id: String { rawValue }
    }
    /// Tracks whether the user has scrolled back in the terminal (shows floating "↓ Bottom").
    @State private var isScrolledBack = false
    /// How tall the terminal is, and the height it shares with the bar under it (`answerBarRoom`).
    @State private var terminalHeight: CGFloat = 0
    @State private var sharedHeight: CGFloat = 0
    /// How tall the floating "Bottom" and "Fit to phone" are, with their margin, as last shown.
    @State private var floatingHeight: CGFloat = 44
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Panes spawned from this phone right now (New Workspace / New Tab / Split) start interactive immediately.
    @State private var interactivePanes: Set<PaneID>
    /// Armed when `PaneScreen` was opened for a newly spawned pane whose pane ID may not be in `store.state`
    /// during `init` (or when opened with `initialPane == nil`/`0` from `MachineView`). Consumed on first pane.
    @State private var pendingInteractiveFirstPane: Bool
    /// Instance ownership token so an outgoing `PaneScreen.onDisappear` cannot clear a newly-appeared pane's presence.
    @State private var presenceToken = UUID()

    private let onTabChange: ((TabID) -> Void)?
    private let onTabGone: (() -> Void)?

    init(connection: MachineConnection, initialTab: TabID, initialPane: PaneID? = nil,
         startInteractive: Bool = false,
         onTabChange: ((TabID) -> Void)? = nil, onTabGone: (() -> Void)? = nil) {
        self.connection = connection
        store = connection.store
        let normalizedPane = (initialPane == 0) ? nil : initialPane
        _tabID = State(initialValue: initialTab)
        _paneID = State(initialValue: normalizedPane)
        _find = StateObject(wrappedValue: PaneFind(store: connection.store))
        _isGlancing = State(initialValue: !startInteractive)
        var initialInteractive: Set<PaneID> = []
        if startInteractive {
            let resolved = normalizedPane ?? connection.store.state.tab(initialTab)?.activePane
            if let resolved { initialInteractive.insert(resolved) }
        }
        _interactivePanes = State(initialValue: initialInteractive)
        _pendingInteractiveFirstPane = State(initialValue: startInteractive && initialInteractive.isEmpty)
        self.onTabChange = onTabChange
        self.onTabGone = onTabGone
    }

    private var tab: ClothoKit.Tab? { store.state.tab(tabID) }
    private var workspace: Workspace? { store.state.workspace(containing: tabID) }
    private var workspaceTabs: [ClothoKit.Tab] { workspace?.tabs ?? [] }
    private var currentTabIndex: Int { workspaceTabs.firstIndex(where: { $0.id == tabID }) ?? 0 }
    private var panes: [PaneID] { tab?.layout.panes ?? [] }
    private var pane: Pane? { store.state.pane(currentPane) }

    private var currentPane: PaneID? {
        if let paneID, panes.contains(paneID) { return paneID }
        return tab?.activePane ?? panes.first
    }

    private var currentAgentRow: AgentRow? {
        guard let pane, let info = pane.agent, let tab, let workspace else { return nil }
        return AgentRow(
            machineID: connection.id,
            machineName: connection.machine.displayName,
            pane: pane.id,
            tab: tab.id,
            workspace: workspace.name,
            title: store.displayTitle(of: tab),
            info: info,
            changes: AgentRow.changes(of: pane.git, features: store.hello?.features),
            progress: AgentRow.progress(of: pane.progress, features: store.features, live: store.isConnected && !store.isSaved),
            tier: AlertCoordinator.effectiveTier(for: info, pane: pane, workspace: workspace, machine: store.settings),
            notifyMode: pane.notifyMode,
            watchOnce: pane.isWatchOnce,
            snoozeUntil: pane.snoozeUntil
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            ProgressStrip(reserving: tab.flatMap { store.tabProgress($0) })
                .accessibilityIdentifier("tabProgress")
            if panes.count > 1 { paneStrip }
            if hasAgent(pane) && !store.isSaved { modeToggleBar }
            if finding && displayMode == .terminal {
                FindBar(find: find, machine: connection.machine.displayName) { stopFinding() }
            }
            statusBar
            // What the terminal and the bar under it share: the bar's answer panel takes no more of it than
            // leaves the terminal its room (`AnswerBarRoom`).
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    primaryPaneArea
                    if sizeClass == .regular, showingChangesDrawer, let pane,
                       pane.git != nil, store.features.contains(.gitChanges) {
                        Divider()
                        GitDiffView(
                            connection: connection,
                            paneID: pane.id,
                            embeddedDrawer: true,
                            onOpenWorktreeSheet: store.features.contains(.worktree) ? { showingNewWorktree = true } : nil,
                            onOpenWorktreesManager: store.features.contains(.gitV2) ? { showingWorktreesManager = true } : nil
                        )
                        .frame(width: 380)
                        .accessibilityIdentifier("ipadChangesDrawer")
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { terminalHeight = $0 }
                // Non-blocking large paste choice bar (>10 KiB: Paste inline | Paste as File; >2 MiB: Paste as File only).
                if let prompt = largePastePrompt, let pane {
                    largePasteBar(prompt: prompt, pane: pane)
                }
                // Pinned In-Pane Agent Action Bar whenever the open pane's agent needs attention in Terminal mode, or
                // holds a picker question (also while it runs or is muted: its options stay readable there). One per
                // Pane: another Pane's bar starts with nothing of this one's.
                if displayMode == .terminal, let pane, let agent = connection.shownAgent(pane),
                   agent.needsAttention || agent.holdsPickerQuestion, !store.isSaved {
                    InPaneAgentBar(
                        pane: pane,
                        agent: agent,
                        connection: connection,
                        onReply: {
                            if let row = currentAgentRow { replyingRow = row }
                        }
                    )
                    .environment(\.answerBarRoom, answerBarRoom)
                    .id(pane.id)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sharedHeight = $0 }
            // Git strip (tappable to open Changes & Diff, with page dots + one-handed Tab swipe), or slim Tab pager strip outside git.
            if let git = pane?.git {
                GitStrip(git: git, tabCount: workspaceTabs.count, tabIndex: currentTabIndex,
                         onSwipeTab: workspaceTabs.count > 1 ? { step(tab: $0) } : nil,
                         onTapChanges: store.features.contains(.gitChanges) ? { openChanges() } : nil)
            } else if workspaceTabs.count > 1 {
                TabPagerStrip(tabCount: workspaceTabs.count, tabIndex: currentTabIndex,
                              onSwipeTab: { step(tab: $0) })
            }
            TransferBar(machine: connection.machine.id)
        }
        .background(Color(Theme.background))
        .navigationTitle(titleBinding)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarRole(.editor)
        .toolbarTitleMenu { tabMenu }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Single ToolbarItem prevents `.toolbarRole(.editor)` from collapsing both Copy Text and
                // Pane actions into an overflow "More" button when a pane's title/cwd is long.
                HStack(spacing: 12) {
                    if sizeClass == .regular, pane?.git != nil, store.features.contains(.gitChanges), !store.isSaved {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { showingChangesDrawer.toggle() }
                        } label: {
                            Image(systemName: showingChangesDrawer ? "sidebar.trailing" : "doc.text.magnifyingglass")
                                .frame(minWidth: 28, minHeight: 28)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Changes")
                        .accessibilityIdentifier("toggleChangesDrawer")
                    }
                    if pane != nil {
                        Button { openCopyTextSheet() } label: {
                            Image(systemName: "doc.on.doc")
                                .frame(minWidth: 28, minHeight: 28)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Copy Text")
                        .accessibilityIdentifier("copyTextButton")
                    }
                    actionsMenu.disabled(store.isSaved)
                }
            }
        }
        .background { ShortcutButtons(screen: self) }
        .onAppear {
            connections.setActivePane(machine: connection.id, pane: currentPane, owner: presenceToken)
            syncHostIndicators()
        }
        .onDisappear {
            connections.clearActivePane(owner: presenceToken)
        }
        .onChange(of: currentPane) { _, newPane in
            connections.setActivePane(machine: connection.id, pane: newPane, owner: presenceToken)
            if finding { attachFind() }
            if !hasAgent(store.state.pane(newPane)) { displayMode = .terminal }
            syncHostIndicators()
        }
        .onChange(of: !hasAgent(pane)) { _, noAgent in
            if noAgent { displayMode = .terminal }
        }
        .sheet(isPresented: $showingChangesSheet) {
            if let pane {
                GitDiffSheet(
                    connection: connection,
                    paneID: pane.id,
                    onOpenWorktreeSheet: store.features.contains(.worktree) && pane.cwd != nil ? {
                        showingChangesSheet = false
                        showingNewWorktree = true
                    } : nil,
                    onOpenWorktreesManager: store.features.contains(.gitV2) ? {
                        showingChangesSheet = false
                        showingWorktreesManager = true
                    } : nil
                )
            }
        }
        .sheet(isPresented: $showingNewWorktree) {
            if let pane, let git = pane.git, let cwd = pane.cwd {
                NewWorktreeAgentSheet(
                    connection: connection,
                    workspaceID: workspace?.id,
                    workspaceName: workspace?.name,
                    sourceCwd: cwd,
                    repoName: git.repo,
                    currentBranch: git.branch,
                    onCreated: { newTab, newPane in
                        interactivePanes.insert(newPane)
                        tabID = newTab
                        paneID = newPane
                        onTabChange?(newTab)
                    }
                )
            }
        }
        .sheet(isPresented: $showingWorktreesManager) {
            if let pane {
                WorktreesManagerSheet(
                    connection: connection,
                    paneID: pane.id,
                    onCreateNew: store.features.contains(.worktree) && pane.cwd != nil ? { showingNewWorktree = true } : nil
                )
            }
        }
        .sheet(item: Binding(get: { showingHistory.map(HistoryTarget.init) }, set: { showingHistory = $0?.pane })) { target in
            AgentHistoryView(connection: connection, pane: target.pane)
        }
        .sheet(item: $replyingRow) { row in
            QuickReplySheet(row: row, connection: connection)
        }
        .sheet(item: $copySheetTarget) { target in
            CopyTextSheet(connection: connection, paneID: target.pane, initialScreenText: target.screenText)
        }
        .overlay(alignment: .top) {
            if let hudToast {
                Text(hudToast)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.accentColor.opacity(0.95), in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("paneToast")
            }
        }
        .onChange(of: tab == nil) { _, gone in
            guard gone else { return }
            if let onTabGone { onTabGone() } else { dismiss() }
        }
        .onChange(of: appearance) { AppearanceChoice.applyToAllWindows() }
        .onChange(of: terminalTheme) { ThemeChoice.notifyChanged() }
        .onChange(of: pane?.restored == nil) { _, cleared in
            if cleared, let id = currentPane { dismissedRestore.remove(id) }
        }
        .onChange(of: fontSize) { _, size in
            connection.setFont(UIFont.monospacedSystemFont(ofSize: size, weight: .regular))
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photo, matching: .any(of: [.images, .screenshots]))
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            pastePhoto(item)
        }
        .sheet(item: Binding(get: { browsingFiles.map(FilesStart.init) }, set: { browsingFiles = $0?.path })) { start in
            NavigationStack {
                FileBrowserView(connection: connection, path: start.path)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { browsingFiles = nil } } }
            }
        }
    }

    private func openChanges() {
        guard pane?.git != nil, store.features.contains(.gitChanges) else { return }
        if sizeClass == .regular {
            withAnimation(.easeInOut(duration: 0.2)) { showingChangesDrawer.toggle() }
        } else {
            showingChangesSheet = true
        }
    }

    /// Whether the Pane has an agent to brief (the Briefing and Terminal choice): its own, or under
    /// `-FakeAgentBriefing` (DEBUG) the made-up picker agent.
    private func hasAgent(_ pane: Pane?) -> Bool {
        guard let pane else { return false }
        return pane.agent != nil || (FakeAgents.briefing && connection.shownAgent(pane) != nil)
    }

    private var modeToggleBar: some View {
        Picker("View Mode", selection: $displayMode) {
            ForEach(PaneDisplayMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityIdentifier("paneModeToggle")
    }

    @ViewBuilder
    private var primaryPaneArea: some View {
        if displayMode == .briefing, let pane, hasAgent(pane) {
            PaneBriefingView(
                connection: connection,
                paneID: pane.id,
                onOpenChanges: pane.git != nil && store.features.contains(.gitChanges) ? { openChanges() } : nil,
                onSwitchToTerminal: { displayMode = .terminal },
                onPastePhoto: { pickingPhoto = true },
                onReplySheet: {
                    if let row = currentAgentRow { replyingRow = row }
                }
            )
        } else {
            ZStack(alignment: .topTrailing) {
                if sizeClass == .regular, panes.count > 1, let tab, let pane {
                    let hostMap = Dictionary(uniqueKeysWithValues: panes.compactMap { id -> (PaneID, PaneHostView)? in
                        guard let model = store.state.pane(id) else { return nil }
                        return (id, connection.terminal(for: model))
                    })
                    let activeHost = connection.terminal(for: pane)
                    SplitPaneContainer(
                        layout: tab.layout,
                        focusedPane: pane.id,
                        hosts: hostMap,
                        interactivePanes: pendingInteractiveFirstPane ? interactivePanes.union([pane.id]) : interactivePanes,
                        canResize: store.features.contains(.splitSetRatio) && !store.isSaved,
                        onFocusPane: { tappedID in
                            DispatchQueue.main.async {
                                if paneID != tappedID { select(pane: tappedID) }
                            }
                        },
                        onSetRatio: { splitID, ratio in
                            connection.run("Resize split") { try await $0.setRatio(splitID, ratio: ratio) }
                        },
                        onMode: { [notes] in notes.mode = $0 },
                        onCopy: { [notes] in notes.copies += 1 },
                        onSwipeTab: { step(tab: $0) },
                        onZoom: { fontSize = Double($0) },
                        onGlanceModeChange: { changedPane, glancing in
                            DispatchQueue.main.async {
                                if changedPane == currentPane { isGlancing = glancing }
                                if !glancing {
                                    interactivePanes.insert(changedPane)
                                    pendingInteractiveFirstPane = false
                                }
                            }
                        },
                        onScrolledBackChange: { changedPane, scrolledBack in
                            DispatchQueue.main.async {
                                if changedPane == currentPane { isScrolledBack = scrolledBack }
                            }
                        },
                        onPastePhoto: { pickingPhoto = true },
                        onCopyText: { openCopyTextSheet() },
                        onCommandJump: { jumpCommand($0) },
                        onLargePastePrompt: { text, fileOnly in
                            largePastePrompt = LargePastePrompt(text: text, fileOnly: fileOnly)
                        },
                        onToast: { showToast($0) }
                    )
                    .background(PaneNotesView(notes: notes))
                    .opacity(store.isSaved ? 0.5 : 1)
                    .animation(.easeOut(duration: 0.25), value: store.isSaved)
                    .overlay(alignment: .bottomTrailing) {
                        floatingTerminalControls(for: activeHost)
                    }
                    .accessibilityIdentifier("splitPaneContainer")
                } else if let pane {
                    let host = connection.terminal(for: pane)
                    TerminalContainer(
                        host: host,
                        startInteractive: interactivePanes.contains(pane.id) || pendingInteractiveFirstPane,
                        onMode: { [notes] in notes.mode = $0 },
                        onCopy: { [notes] in notes.copies += 1 },
                        onSwipeTab: { step(tab: $0) },
                        onZoom: { fontSize = Double($0) },
                        onGlanceModeChange: { glancing in
                            DispatchQueue.main.async {
                                isGlancing = glancing
                                if !glancing {
                                    interactivePanes.insert(pane.id)
                                    pendingInteractiveFirstPane = false
                                }
                            }
                        },
                        onScrolledBackChange: { scrolledBack in
                            DispatchQueue.main.async { isScrolledBack = scrolledBack }
                        },
                        onPastePhoto: { pickingPhoto = true },
                        onCopyText: { openCopyTextSheet() },
                        onCommandJump: { jumpCommand($0) },
                        onLargePastePrompt: { text, fileOnly in
                            largePastePrompt = LargePastePrompt(text: text, fileOnly: fileOnly)
                        },
                        onToast: { showToast($0) }
                    )
                    .id(pane.id)
                    .background(PaneNotesView(notes: notes))
                    .opacity(store.isSaved ? 0.5 : 1)
                    .animation(.easeOut(duration: 0.25), value: store.isSaved)
                    .overlay {
                        if store.isSaved && !connection.hasSavedScreen(pane.id) {
                            Text("No preview yet").font(.callout).foregroundStyle(.secondary)
                                .accessibilityIdentifier("noPreview")
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        floatingTerminalControls(for: host)
                    }
                } else {
                    Color(Theme.background)
                }
                if let pane, let restore = restoreMark(pane), !finding, !dismissedRestore.contains(pane.id) {
                    RestoredNote(restore: restore) { dismissRestore(pane.id) }
                }
            }
        }
    }

    private func syncHostIndicators() {
        guard let pane else {
            isGlancing = true
            isScrolledBack = false
            return
        }
        let host = connection.terminal(for: pane)
        isGlancing = !interactivePanes.contains(pane.id) && host.glanceMode
        isScrolledBack = host.isScrolledBack
    }

    /// The room the bar's answer panel gets: the height the terminal and the bar share, less about two of the
    /// terminal's lines at its font (upright, as a rule, a third of that height and the picker's page). See
    /// `AnswerBarRoom`.
    private var answerBarRoom: AnswerBarRoom? {
        guard sharedHeight > 0 else { return nil }
        let line = UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular).lineHeight
        return AnswerBarRoom(shared: sharedHeight, least: ceil(line * 2) + PaneHostView.padding * 2,
                             page: ceil(line * AnswerBarRoom.pageLines) + PaneHostView.padding * 2,
                             compactHeight: verticalSizeClass == .compact)
    }

    /// Whether the floating controls fit in the terminal: where it is shorter than they are (an answer bar
    /// held sideways), they would draw over what is above it, so they don't show.
    private var floatingControlsFit: Bool { terminalHeight >= floatingHeight + 8 }

    @ViewBuilder
    private func floatingTerminalControls(for host: PaneHostView) -> some View {
        if floatingControlsFit {
            floatingTerminalButtons(for: host)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if $0 > 20 { floatingHeight = $0 } }
        }
    }

    /// "Bottom" and "Fit to phone", at most at the answer bar's largest text size.
    @ViewBuilder
    private func floatingTerminalButtons(for host: PaneHostView) -> some View {
        HStack(spacing: 8) {
            if isScrolledBack {
                Button {
                    host.scrollToBottom()
                } label: {
                    Label("Bottom", systemImage: "arrow.down")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Scroll to bottom")
                .accessibilityIdentifier("scrollToBottom")
            }
            if isGlancing && !store.isSaved {
                Button {
                    interactivePanes.insert(host.paneID)
                    host.engageInteractive(showKeyboard: false)
                } label: {
                    Label("Fit to phone", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("fitToPhone")
            }
        }
        .dynamicTypeSize(...AgentAnswerPanel.barLargestType)
        .padding(.trailing, 10)
        .padding(.bottom, 10)
    }

    // MARK: Pieces

    private func restoreMark(_ pane: Pane) -> PaneRestore? {
        #if DEBUG
        if let preview = RestoredNote.preview { return preview }
        #endif
        return pane.restored
    }

    private func dismissRestore(_ id: PaneID) {
        dismissedRestore.insert(id)
        let backend = store.backend, name = connection.machine.displayName
        Task {
            do { try await backend.dismissRestored(id) } catch { log("[\(name)] dismissing the restored note failed: \(error.localizedDescription)") }
        }
    }

    private var paneStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(panes.enumerated()), id: \.element) { index, id in
                    let selected = id == currentPane
                    let name = "\(index + 1) \(paneTitle(id))"
                    let progress = store.paneProgress(id)
                    Button { select(pane: id) } label: {
                        Text(name)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(selected ? Color.selection.opacity(0.35) : Color.primary.opacity(0.08), in: Capsule())
                            .overlay(alignment: .bottom) {
                                if let progress {
                                    ProgressStrip(progress: progress).padding(.horizontal, 10).padding(.bottom, 1)
                                        .accessibilityHidden(true)
                                }
                            }
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Capsule().fill(Color.selection).frame(height: 2.5).padding(.horizontal, 8).offset(y: 4)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(progress.map { "\(name), \($0.spokenText)" } ?? name)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .background(.bar)
        .gesture(DragGesture(minimumDistance: 24).onEnded { value in
            guard abs(value.translation.width) > abs(value.translation.height) else { return }
            step(pane: value.translation.width < 0 ? 1 : -1)
        })
    }

    @ViewBuilder private var statusBar: some View {
        if connection.cantReach {
            HStack(spacing: 6) {
                Image(systemName: "bolt.horizontal.circle").accessibilityHidden(true)
                Text(connection.connectionLabel).lineLimit(1)
                Spacer(minLength: 0)
                ReconnectButton(connection: connection)
            }
            .font(.caption)
            .padding(.horizontal, 12).padding(.vertical, 3)
            .frame(maxWidth: .infinity)
            .background(.bar)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("cantReach")
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if store.isSaved || connection.suspended || !store.isConnected {
            let saved = store.isSaved
            HStack(spacing: 6) {
                Image(systemName: saved ? "clock.arrow.circlepath" : "bolt.horizontal.circle").accessibilityHidden(true)
                Text(saved ? connection.savedLabel : connection.connectionLabel).lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(saved ? Color.secondary : Color.primary)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(saved ? AnyShapeStyle(.bar) : AnyShapeStyle(Color.orange.opacity(0.25)))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(saved ? "savedBadge" : "connectionBar")
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var titleBinding: Binding<String> {
        Binding(get: { tab.map(store.displayTitle(of:)) ?? "" }, set: { name in
            let name = name.trimmingCharacters(in: .whitespaces), id = tabID
            guard name != tab.map(store.displayTitle(of:)) else { return }
            connection.run("Rename tab") { try await $0.renameTab(id, title: name.isEmpty ? nil : name) }
        })
    }

    @ViewBuilder private var tabMenu: some View {
        RenameButton()
        ForEach(store.state.workspaces) { workspace in
            Section(workspace.name) {
                ForEach(workspace.tabs) { tab in
                    Button {
                        select(tab: tab.id)
                    } label: {
                        if tab.id == tabID {
                            Label(store.displayTitle(of: tab), systemImage: "checkmark")
                        } else {
                            Text(store.displayTitle(of: tab))
                        }
                    }
                }
            }
        }
    }

    private var actionsMenu: some View {
        Menu {
            Button { newTab() } label: { Label("New Tab", systemImage: "plus.square") }
            Button { split(.right) } label: { Label("Split right", systemImage: "rectangle.split.2x1") }
            Button { split(.down) } label: { Label("Split down", systemImage: "rectangle.split.1x2") }
            if let pane, pane.git != nil {
                Divider()
                if store.features.contains(.gitChanges) {
                    Button { openChanges() } label: { Label("Changes & Diff…", systemImage: "doc.text.magnifyingglass") }
                }
                if pane.cwd != nil, store.features.contains(.worktree) {
                    Button { showingNewWorktree = true } label: { Label("New Agent in Worktree…", systemImage: "arrow.triangle.branch") }
                }
                if store.features.contains(.gitV2) {
                    Button { showingWorktreesManager = true } label: { Label("Manage Worktrees…", systemImage: "square.stack.3d.up") }
                }
            }
            Divider()
            Menu("Text size · \(Int(fontSize)) pt") {
                Button("Larger") { fontSize = min(fontSize + 1, 28) }
                Button("Smaller") { fontSize = max(fontSize - 1, 7) }
            }
            Picker("Appearance", selection: $appearance) {
                ForEach(AppearanceChoice.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Terminal Theme", selection: $terminalTheme) {
                ForEach(ThemeChoice.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            if let pane, store.features.contains(.alertsV2) {
                PanePolicyMenu(connection: connection, pane: pane.id, notifyMode: pane.notifyMode,
                               watchOnce: pane.isWatchOnce, snoozeUntil: pane.snoozeUntil)
            }
            Button { openCopyTextSheet() } label: { Label("Copy Text…", systemImage: "doc.on.doc") }
            Button { startFinding() } label: { Label("Find…", systemImage: "magnifyingglass") }
            if let pane, pane.agent != nil || store.hello?.features.contains(.agentHistory) == true {
                Button { showingHistory = pane.id } label: { Label("Agent History", systemImage: "clock.arrow.circlepath") }
            }
            #if LIVE_ACTIVITIES
            if let pane, let agent = pane.agent, connection.canFollow || connection.isFollowing(pane.id) {
                if connection.isFollowing(pane.id) {
                    Button { connection.unfollow(pane.id) } label: { Label("Stop Following", systemImage: "pin.slash") }
                } else if MachineConnection.offersFollow(agent) {
                    // Not for an idle agent: it has no turn to follow.
                    Button { connection.follow(pane.id) } label: { Label("Follow on Lock Screen", systemImage: "pin") }
                }
            }
            #endif
            Button { browsingFiles = pane?.cwd ?? "~" } label: { Label("Files here", systemImage: "folder") }
            Button { pickingPhoto = true } label: { Label("Paste Photo…", systemImage: "photo.on.rectangle") }
            Divider()
            Button(role: .destructive) { closePane() } label: { Label("Close pane", systemImage: "xmark.square") }
            Button(role: .destructive) { closeTab() } label: { Label("Close tab", systemImage: "xmark.rectangle") }
        } label: {
            Label("Pane actions", systemImage: "ellipsis.circle")
        }
    }

    private func paneTitle(_ id: PaneID) -> String {
        let pane = store.state.pane(id)
        if let title = pane?.displayTitle { return title }
        if let cwd = pane?.cwd { return (cwd as NSString).lastPathComponent }
        return "Shell"
    }

    // MARK: Actions

    func select(pane id: PaneID) {
        paneID = id
        let clientOnly = store.features.contains(.syncDelta)
        connection.run("Focus") { backend in
            if clientOnly {
                _ = try await backend.focus(.pane(id), clientOnly: true)
            } else {
                try await backend.focus(.pane(id))
            }
        }
    }

    func select(tab id: TabID) {
        tabID = id
        paneID = nil
        let clientOnly = store.features.contains(.syncDelta)
        connection.run("Focus") { backend in
            if clientOnly {
                _ = try await backend.focus(.tab(id), clientOnly: true)
            } else {
                try await backend.focus(.tab(id))
            }
        }
        onTabChange?(id)
    }

    func step(pane delta: Int) {
        guard let current = currentPane, let index = panes.firstIndex(of: current), panes.count > 1 else { return }
        select(pane: panes[(index + delta + panes.count) % panes.count])
    }

    /// Spatial pane focus navigation (`⌘⌥←→↑↓`) using `ClothoKit.Layout.neighbor`.
    func focusNeighbor(_ direction: Direction) {
        guard let tab, let current = currentPane, panes.count > 1,
              let next = SplitPaneMath.neighbor(of: current, toward: direction, in: tab.layout) else { return }
        select(pane: next)
    }

    func step(tab delta: Int) {
        guard let tabs = workspace?.tabs, let index = tabs.firstIndex(where: { $0.id == tabID }), tabs.count > 1 else { return }
        select(tab: tabs[(index + delta + tabs.count) % tabs.count].id)
    }

    func selectTab(number: Int) {
        guard let tabs = workspace?.tabs, number >= 1, number <= tabs.count else { return }
        select(tab: tabs[number - 1].id)
    }

    func newTab() {
        guard let workspace else { return }
        connection.run("New tab") { backend in
            let created = try await backend.createTab(in: workspace.id)
            await MainActor.run {
                interactivePanes.insert(created.pane)
                tabID = created.tab
                paneID = created.pane
                onTabChange?(created.tab)
            }
        }
    }

    func split(_ direction: Direction) {
        guard let current = currentPane, let currentModel = store.state.pane(current) else { return }
        let size = connection.terminal(for: currentModel).fittedSize()
        connection.run("Split") { backend in
            let created = try await backend.split(current, direction: direction,
                                                  spawn: SpawnOptions(cwd: nil, cols: size.cols, rows: size.rows))
            await MainActor.run {
                interactivePanes.insert(created.pane)
                paneID = created.pane
            }
        }
    }

    private func openCopyTextSheet() {
        guard let pane else { return }
        let host = connection.terminal(for: pane)
        let screen = host.readAllBufferText()
        copySheetTarget = CopySheetTarget(pane: pane.id, screenText: screen)
    }

    private func jumpCommand(_ direction: CommandJump.Direction) {
        guard let pane else { return }
        guard store.features.contains(.paneCommands) else {
            showToast("Command jump needs newer clothod")
            return
        }
        let host = connection.terminal(for: pane)
        let targetPaneID = pane.id
        Task { @MainActor in
            guard let geom = host.terminal.bufferGeometry else { return }
            guard let result = try? await store.paneCommands(targetPaneID, limit: 200),
                  !result.commands.isEmpty else {
                showToast("No command marks recorded")
                return
            }
            if let row = CommandJump.targetRow(
                commands: result.commands,
                currentTop: geom.top,
                totalLines: geom.lineCount,
                direction: direction
            ) {
                host.terminal.scrollTo(row: row)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                showToast(direction == .previous ? "At oldest command" : "At newest command")
            }
        }
    }

    private func largePasteBar(prompt: LargePastePrompt, pane: Pane) -> some View {
        let host = connection.terminal(for: pane)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Large paste (\(TextPasteRouter.formattedSize(prompt.byteCount)))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if prompt.fileOnly {
                    Text("Exceeds 2 MiB inline limit")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if !prompt.fileOnly {
                Button("Paste inline") {
                    largePastePrompt = nil
                    connection.pasteTextDirect(prompt.text, into: host)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("largePasteInline")
            }
            Button("Paste as File") {
                largePastePrompt = nil
                connection.pasteTextAsFile(prompt.text, into: host)
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityIdentifier("largePasteAsFile")

            Button {
                largePastePrompt = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, minHeight: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel paste")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("largePasteBanner")
    }

    private func showToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) { hudToast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if hudToast == message { hudToast = nil }
            }
        }
    }

    private func pastePhoto(_ item: PhotosPickerItem) {
        guard let pane else { return }
        let host = connection.terminal(for: pane)
        Task {
            guard let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty else {
                TransferCenter.shared.fail("Paste photo", on: connection, "The photo couldn't be read.")
                return
            }
            connection.pasteImage(data, into: host)
        }
    }

    func closePane() {
        guard let current = currentPane else { return }
        connection.run("Close pane") { try await $0.closePane(current) }
    }

    func closeTab() {
        let id = tabID
        connection.run("Close tab") { try await $0.closeTab(id) }
    }

    func startFinding() {
        finding = true
        attachFind()
    }

    private func attachFind() {
        guard let pane else { return }
        DispatchQueue.main.async { find.attach(connection.terminal(for: pane)) }
    }

    private func stopFinding() {
        finding = false
        find.close()
        if let pane {
            let host = connection.terminal(for: pane)
            if !host.glanceMode { _ = host.terminal.becomeFirstResponder() }
        }
    }

    func changeFont(_ delta: Double) {
        fontSize = min(max(fontSize + delta, 7), 28)
    }
}

/// Slim pinned In-Pane Agent Action Bar shown at the bottom of `PaneScreen` (and `PaneBriefingView`) whenever
/// the open pane's agent needs attention. Supports structured `AskUserQuestion` pickers, `ExitPlanMode` plan
/// approval + inline feedback, and standard Allow/Deny permission prompts, all protected by `DecisionGuard` (0.5s).
/// For an agent that `holdsPickerQuestion` it draws `AgentAnswerPanel` in place of the headline, the choices and
/// Reply: nothing may be typed to that agent, and the panel says how its question may be answered.
struct InPaneAgentBar: View {
    let pane: Pane
    let agent: AgentInfo
    @ObservedObject var connection: MachineConnection
    let onReply: () -> Void
    /// Shows the Pane's live terminal, for the answer panel's "Open Pane". Nil where the terminal is already in view.
    var onOpenPane: (() -> Void)? = nil

    @StateObject private var guardModel = DecisionGuardModel()
    /// The room the Pane gives the bar, and how tall the bar is, for the answer panel (`AnswerBarRoom`).
    @Environment(\.answerBarRoom) private var room
    @State private var barHeight: CGFloat = 0
    @State private var denyingWithReason: PermissionRequest?
    @State private var denyReasonText = ""
    @State private var note: String?
    @State private var expandedQuestionTarget: DeepLinkTarget?

    private var activeRequest: PermissionRequest? {
        connection.canDecide ? agent.pendingRequests.first : nil
    }

    private var activeQuestions: [AskQuestion] {
        guard let request = activeRequest, request.reqKind == .question else { return [] }
        return !request.questions.isEmpty ? request.questions : agent.pendingQuestions
    }

    private var isStructuredQuestion: Bool {
        activeRequest?.reqKind == .question && !activeQuestions.isEmpty
    }

    private var scopeKey: String {
        "\(connection.id.uuidString)/\(pane.id)"
    }

    private var headline: String {
        if let req = activeRequest { return DiffText.display(req.question) }
        return DiffText.display(agent.headline ?? "\(agent.shortKindName) \(agent.state.alertVerb(needsUser: agent.needsUser))")
    }

    private var acceptsReply: Bool {
        (agent.state == .waiting || agent.state == .done) && agent.acceptsReplies && connection.canReply
    }

    /// Whether the bar is the answer panel: the agent asks with its picker, and no permission request of its
    /// own (or its just-given answer) is up to show first.
    private var showsAnswerPanel: Bool {
        agent.holdsPickerQuestion && activeRequest == nil && connection.answered[pane.id] == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsAnswerPanel {
                // Resolve above the panel, not under it: the bar is pinned to the bottom of the screen, so
                // Resolve going (a tap on it, or the agent's attention changing while an answer is on its way)
                // moves only what is above it, never the panel's controls. At most the panel's largest text size.
                if agent.needsAttention {
                    Button { connection.ackAgent(pane.id) } label: {
                        Label("Resolve", systemImage: "checkmark")
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
                    .dynamicTypeSize(...AgentAnswerPanel.barLargestType)
                    .accessibilityIdentifier("paneBarResolve")
                }
                AgentAnswerPanel(info: agent, pane: pane.id, connection: connection, scopeKey: scopeKey,
                                 style: .bar, onOpenPane: onOpenPane)
                    .environment(\.answerBarRoom, room.map { room in
                        var room = room
                        room.bar = barHeight
                        return room
                    })
            } else {
                standardContent
            }

            if let note {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("paneAgentBar")
        .onAppear { guardModel.sync(requestID: activeRequest?.id, scopeKey: scopeKey) }
        .onChange(of: "\(scopeKey)|\(activeRequest?.id ?? "")") { _, _ in
            guardModel.sync(requestID: activeRequest?.id, scopeKey: scopeKey)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guardModel.becameActive()
        }
        .sheet(item: $expandedQuestionTarget) { target in
            QuestionAnswerSheet(target: target, connection: connection, onOpenPane: { _ in
                expandedQuestionTarget = nil
            })
        }
        .alert("Deny with Reason", isPresented: Binding(
            get: { denyingWithReason != nil },
            set: { if !$0 { denyingWithReason = nil } }
        )) {
            TextField("Tell the agent why", text: $denyReasonText)
            Button("Deny", role: .destructive) {
                if let req = denyingWithReason {
                    let trimmed = denyReasonText.trimmingCharacters(in: .whitespacesAndNewlines)
                    denyingWithReason = nil
                    answer(req, .deny, reason: trimmed.isEmpty ? nil : trimmed)
                }
            }
            Button("Cancel", role: .cancel) { denyingWithReason = nil }
        } message: {
            if let req = denyingWithReason { Text(DiffText.display(req.question)) }
        }
    }

    /// The bar for every agent that doesn't ask with a picker: headline, choices, then the request's controls
    /// or Reply and Resolve.
    @ViewBuilder private var standardContent: some View {
            if !isStructuredQuestion {
                HStack(spacing: 6) {
                    Image(systemName: agent.state == .error ? "exclamationmark.triangle.fill" : "hand.raised.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(agent.state == .error ? .red : .orange)
                    Text(headline)
                        .font(activeRequest?.reqKind == .permission ? .caption.monospaced() : .caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if agent.pendingRequests.count > 1 {
                        Text("+\(agent.pendingRequests.count - 1)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !isStructuredQuestion && !agent.pendingChoices.isEmpty && connection.canReply {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(agent.pendingChoices.prefix(6).enumerated()), id: \.offset) { _, choice in
                            Button(DiffText.display(choice)) {
                                connection.reply(to: pane.id, text: choice, keys: ["enter"])
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 36)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.primary)
                        }
                    }
                }
            }

            if let answered = connection.answered[pane.id] {
                Label(answered == .allow ? "Allowed" : "Denied",
                      systemImage: answered == .allow ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(answered == .allow ? .green : .red)
            } else if let request = activeRequest {
                if isStructuredQuestion {
                    ScrollView {
                        StructuredQuestionView(
                            requestKey: "\(scopeKey)/\(request.id)",
                            requestID: request.id,
                            questions: activeQuestions,
                            guardModel: guardModel,
                            compact: true,
                            onSubmit: { answers in
                                answer(request, .allow, answers: answers)
                            },
                            onExpand: {
                                let preview = AlertPreview(
                                    title: headline,
                                    subtitle: connection.machine.displayName,
                                    body: request.question,
                                    kind: agent.kind,
                                    state: agent.state.rawValue,
                                    machineName: connection.machine.displayName,
                                    requestID: request.id,
                                    reqKind: .question,
                                    questions: activeQuestions
                                )
                                expandedQuestionTarget = DeepLinkTarget(
                                    machineID: connection.id,
                                    machineName: connection.machine.displayName,
                                    pane: pane.id,
                                    preview: preview
                                )
                            }
                        )
                    }
                    .frame(maxHeight: 260)
                } else if request.reqKind == .plan {
                    PlanDecisionView(
                        requestKey: "\(scopeKey)/\(request.id)",
                        requestID: request.id,
                        guardModel: guardModel,
                        compact: true,
                        onApprove: { answer(request, .allow) },
                        onRequestChanges: { reason in answer(request, .deny, reason: reason) }
                    )
                } else {
                    let enabled = guardModel.canDecide(requestID: request.id)
                    HStack(spacing: 8) {
                        Button { answer(request, .allow) } label: {
                            Label("Allow", systemImage: "checkmark")
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: .green, text: .white))
                        .accessibilityIdentifier("paneBarAllow")

                        Button(role: .destructive) { answer(request, .deny) } label: {
                            Label("Deny", systemImage: "xmark")
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .red))
                        .accessibilityIdentifier("paneBarDeny")

                        Button {
                            denyReasonText = ""
                            denyingWithReason = request
                        } label: {
                            Image(systemName: "text.bubble")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.red)
                                .frame(minWidth: 44, minHeight: 40)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Deny with Reason…")
                        .accessibilityIdentifier("paneBarDenyReason")
                    }
                    .disabled(!enabled)
                    .opacity(guardModel.isSettling ? 0.65 : 1)
                }
            } else {
                HStack(spacing: 8) {
                    if acceptsReply {
                        Button(action: onReply) {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor.opacity(0.15), text: .accentColor))
                        .accessibilityIdentifier("paneBarReply")
                    }
                    Button { connection.ackAgent(pane.id) } label: {
                        Label("Resolve", systemImage: "checkmark")
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
                    .accessibilityIdentifier("paneBarResolve")
                }
            }
    }

    private func answer(_ request: PermissionRequest, _ decision: PermissionDecision, reason: String? = nil,
                        answers: [String: String]? = nil) {
        guard guardModel.begin(requestID: request.id, decision: decision) else { return }
        note = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            switch await connection.decide(pane.id, request: request.id, decision: decision,
                                           message: reason, answers: answers) {
            case .done:
                guardModel.finish(requestID: request.id, error: nil)
            case .alreadyAnswered:
                note = "Already answered."
                guardModel.finish(requestID: request.id, error: BackendError(code: "stale", message: "Already answered"))
            case .failed(let message):
                note = "Couldn't answer: \(message)"
                guardModel.finish(requestID: request.id, error: BackendError(code: "failed", message: message))
            }
        }
    }
}

/// Hardware keyboard shortcuts, as invisible buttons so they work while the terminal has focus.
private struct ShortcutButtons: View {
    let screen: PaneScreen

    var body: some View {
        Group {
            Button("New Tab") { screen.newTab() }.keyboardShortcut("t", modifiers: .command)
            Button("Split Right") { screen.split(.right) }.keyboardShortcut("d", modifiers: .command)
            Button("Split Down") { screen.split(.down) }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Close Pane") { screen.closePane() }.keyboardShortcut("w", modifiers: .command)
            Button("Next Pane") { screen.step(pane: 1) }.keyboardShortcut("]", modifiers: .command)
            Button("Previous Pane") { screen.step(pane: -1) }.keyboardShortcut("[", modifiers: .command)
            Button("Focus Left Pane") { screen.focusNeighbor(.left) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Focus Right Pane") { screen.focusNeighbor(.right) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Focus Upper Pane") { screen.focusNeighbor(.up) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("Focus Lower Pane") { screen.focusNeighbor(.down) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Button("Next Tab") { screen.step(tab: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { screen.step(tab: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Find") { screen.startFinding() }.keyboardShortcut("f", modifiers: .command)
            Button("Bigger Text") { screen.changeFont(1) }.keyboardShortcut("+", modifiers: .command)
            Button("Smaller Text") { screen.changeFont(-1) }.keyboardShortcut("-", modifiers: .command)
            ForEach(1...9, id: \.self) { number in
                Button("Tab \(number)") { screen.selectTab(number: number) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }
}

/// Hosts the pane's long-lived terminal view. Respects Glance Mode (never auto-raises the keyboard or sends
/// viewport resize when glancing at an existing pane).
struct TerminalContainer: UIViewRepresentable {
    let host: PaneHostView
    var startInteractive: Bool = false
    var onMode: (Subscription.Mode) -> Void
    var onCopy: () -> Void = {}
    var onSwipeTab: (Int) -> Void = { _ in }
    var onZoom: (CGFloat) -> Void = { _ in }
    var onGlanceModeChange: (Bool) -> Void = { _ in }
    var onScrolledBackChange: (Bool) -> Void = { _ in }
    var onPastePhoto: () -> Void = {}
    var onCopyText: () -> Void = {}
    var onCommandJump: (CommandJump.Direction) -> Void = { _ in }
    var onLargePastePrompt: (String, Bool) -> Void = { _, _ in }
    var onToast: (String) -> Void = { _ in }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = Theme.background
        install(in: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        if host.superview !== container, host.window == nil || host.window === container.window { install(in: container) }
        bindCallbacks()
        if startInteractive && host.glanceMode && !host.readOnly {
            host.engageInteractive(showKeyboard: host.window != nil)
        }
    }

    private func bindCallbacks() {
        host.onModeChange = onMode
        host.onCopy = onCopy
        host.onSwipeTab = onSwipeTab
        host.onZoom = onZoom
        host.onGlanceModeChange = onGlanceModeChange
        host.onScrolledBackChange = onScrolledBackChange
        host.onPastePhoto = onPastePhoto
        host.onCopyText = onCopyText
        host.onCommandJump = onCommandJump
        host.onLargePastePrompt = onLargePastePrompt
        host.onToast = onToast
    }

    private func install(in container: UIView) {
        container.subviews.forEach { $0.removeFromSuperview() }
        host.frame = container.bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        bindCallbacks()
        if startInteractive {
            host.engageInteractive(showKeyboard: false)
        }
        container.addSubview(host)
        if !host.glanceMode && !host.readOnly {
            DispatchQueue.main.async {
                guard !host.glanceMode, !host.readOnly else { return }
                _ = host.terminal.becomeFirstResponder()
            }
        }
    }
}

private struct CopySheetTarget: Identifiable {
    let id = UUID()
    var pane: PaneID
    var screenText: String
}

private struct LargePastePrompt: Equatable {
    var text: String
    var fileOnly: Bool
    var byteCount: Int { text.utf8.count }
}

private struct HistoryTarget: Identifiable {
    var pane: PaneID
    var id: PaneID { pane }
}

private struct FilesStart: Identifiable {
    var path: String
    var id: String { path }
}

@MainActor
final class PaneNotes: ObservableObject {
    @Published var mode: Subscription.Mode?
    @Published var copies = 0
}

struct PaneNotesView: View {
    @ObservedObject var notes: PaneNotes

    var body: some View {
        Text(notes.mode?.rawValue ?? "")
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(notes.mode == nil)
            .accessibilityIdentifier("resumeMode")
            .task(id: notes.mode) {
                guard notes.mode != nil else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                notes.mode = nil
            }
            .onChange(of: notes.copies) { _, copies in
                guard copies > 0 else { return }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                UIAccessibility.post(notification: .announcement, argument: "Copied")
                notes.copies = 0
            }
    }
}
