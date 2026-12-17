import AppKit
import ClothoKit

// Phase 3 Multi-Window Workspaces (`MainWindowController`) & Full-Screen Style:
// - Allows opening additional Clotho windows (`⇧⌘N` New Window, Workspace ▸ Open in New Window, or
//   Window ▸ New Overview Window on a second display) while keeping all existing single-window
//   `AppDelegate` APIs and tests 100% intact.
// - Supports both Clotho's frameless notch-fill full screen and optional native macOS Space full screen.

/// How `toggleFullScreen` (⌃⌘F / green button) enters full screen.
enum FullScreenStyle: String, CaseIterable, Sendable {
    /// Fills the display edge-to-edge including the strip beside the camera notch (default).
    case notchFill = "notch_fill"
    /// Uses macOS's native Space full screen (`NSWindow.toggleFullScreen`).
    case native = "native"

    static let defaultsKey = "FullScreenStyle"
    static var current: FullScreenStyle {
        FullScreenStyle(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .notchFill
    }

    var title: String {
        switch self {
        case .notchFill: return "Fill Display (Notch)"
        case .native: return "Native macOS Full Screen"
        }
    }
}

/// Secondary Clotho window hosting either a dedicated Workspace (independent tab selection & split view)
/// or a dedicated live Overview window (e.g. on a second monitor).
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    enum Mode: Equatable {
        case workspace(machine: MachineKey, workspace: WorkspaceID)
        case overview
    }

    weak var app: AppDelegate?
    let mode: Mode
    let container = NSView()
    let tabBar = TabBarView()
    let splitView = SplitLayoutView()
    let overviewView = OverviewView(frame: .zero)
    private let emptyLabel = NSTextField(labelWithString: "")

    /// Independent tab selection for this window (so browsing here does not hijack the primary window).
    private(set) var selectedTabID: TabID?
    /// Pane hosts owned by this secondary window (registered as extra sinks on `ModelStore`).
    private(set) var paneHosts: [PaneKey: PaneHostView] = [:]
    private var tabBarHeight: NSLayoutConstraint!
    private var windowedFrame: NSRect?
    private var isClosing = false

    init(app: AppDelegate, mode: Mode, frame: NSRect? = nil) {
        self.app = app
        self.mode = mode

        let defaultFrame = frame ?? Self.cascadedFrame(from: app.window?.frame)
        let style: NSWindow.StyleMask = FullScreenStyle.current == .native
            ? [.titled, .fullSizeContentView, .resizable, .miniaturizable, .closable]
            : [.borderless, .resizable, .miniaturizable, .closable]
        let win = FramelessWindow(contentRect: defaultFrame, styleMask: style, backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        if FullScreenStyle.current == .native {
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.standardWindowButton(.closeButton)?.isHidden = true
            win.standardWindowButton(.miniaturizeButton)?.isHidden = true
            win.standardWindowButton(.zoomButton)?.isHidden = true
            win.collectionBehavior = [.fullScreenPrimary]
        } else {
            win.isOpaque = false
            win.backgroundColor = .clear
            win.collectionBehavior = [.fullScreenNone]
        }
        win.hasShadow = true
        win.title = Self.windowTitle(for: mode, app: app)

        super.init(window: win)
        win.delegate = self

        setupContent(in: win, frame: defaultFrame)
        sync()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func cascadedFrame(from base: NSRect?) -> NSRect {
        let baseFrame = base ?? NSRect(x: 120, y: 120, width: 1120, height: 740)
        return baseFrame.offsetBy(dx: 36, dy: -28)
    }

    private static func windowTitle(for mode: Mode, app: AppDelegate) -> String {
        let prefix = isDevBuild ? "Clotho Dev" : "Clotho"
        switch mode {
        case .overview:
            return "\(prefix) — Overview"
        case .workspace(let machine, let workspaceID):
            let wsName = app.connections[machine]?.store.state.workspace(workspaceID)?.name ?? "Workspace"
            let machineName = app.connections[machine]?.title ?? ComputerName.current
            return machine == AppDelegate.localKey ? "\(prefix) — \(wsName)" : "\(prefix) — \(wsName) (\(machineName))"
        }
    }

    private func setupContent(in win: FramelessWindow, frame: NSRect) {
        container.frame = NSRect(origin: .zero, size: frame.size)
        container.wantsLayer = true
        container.layer?.backgroundColor = Theme.background.cgColor
        container.layer?.cornerRadius = AppDelegate.cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true

        let corner = WindowButtons(
            target: self,
            close: #selector(closeThisWindow),
            minimize: #selector(minimizeThisWindow),
            fullScreen: #selector(toggleThisFullScreen)
        )
        corner.translatesAutoresizingMaskIntoConstraints = false

        switch mode {
        case .workspace(let machine, _):
            tabBar.translatesAutoresizingMaskIntoConstraints = false
            tabBar.machine = machine
            tabBar.onSelect = { [weak self] tabID in
                guard let self else { return }
                self.selectedTabID = tabID
                if let store = self.app?.connections[machine]?.store, store.features.contains(.syncDelta) {
                    Task { _ = try? await store.focus(.tab(tabID), clientOnly: true) }
                }
                self.sync()
            }
            tabBar.onNewTab = { [weak self] in
                guard let self, case let .workspace(m, ws) = self.mode else { return }
                self.app?.newTab(in: ws, on: m)
            }
            tabBar.onClose = { [weak self] tabID in
                guard let self, case let .workspace(m, _) = self.mode else { return }
                guard let store = self.app?.connections[m]?.store else { return }
                Task { try? await store.backend.closeTab(tabID) }
            }
            splitView.translatesAutoresizingMaskIntoConstraints = false
            splitView.onRatioChange = { [weak self] split, ratio in
                guard let self, case let .workspace(m, _) = self.mode,
                      let store = self.app?.connections[m]?.store else { return }
                Task { try? await store.backend.setRatio(split, ratio: ratio) }
            }
            emptyLabel.textColor = Theme.dimText
            emptyLabel.alignment = .center
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false

            container.addSubview(tabBar)
            container.addSubview(splitView)
            container.addSubview(emptyLabel)
            container.addSubview(corner)

            tabBarHeight = tabBar.heightAnchor.constraint(equalToConstant: TabBarView.height)
            NSLayoutConstraint.activate([
                corner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                corner.topAnchor.constraint(equalTo: container.topAnchor),
                corner.widthAnchor.constraint(equalToConstant: WindowButtons.width),
                corner.heightAnchor.constraint(equalTo: tabBar.heightAnchor),
                tabBar.topAnchor.constraint(equalTo: container.topAnchor),
                tabBar.leadingAnchor.constraint(equalTo: corner.trailingAnchor),
                tabBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                tabBarHeight,
                splitView.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
                splitView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                splitView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                splitView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                emptyLabel.centerXAnchor.constraint(equalTo: splitView.centerXAnchor),
                emptyLabel.centerYAnchor.constraint(equalTo: splitView.centerYAnchor),
            ])

        case .overview:
            overviewView.translatesAutoresizingMaskIntoConstraints = false
            overviewView.onClose = { [weak self] in self?.closeThisWindow() }
            overviewView.onOpen = { [weak self] key in
                self?.app?.window?.makeKeyAndOrderFront(nil)
                self?.app?.openAgent(machine: key.machine, pane: key.pane)
            }
            overviewView.onOpenBeside = { [weak self] key in
                self?.app?.window?.makeKeyAndOrderFront(nil)
                self?.app?.overviewOpenBeside(key)
            }
            overviewView.onResolve = { [weak self] key in
                self?.app?.resolveAgent(machine: key.machine, pane: key.pane)
            }
            overviewView.onMute = { [weak self] key, muted in
                self?.app?.muteAgent(machine: key.machine, pane: key.pane, muted: muted)
            }
            overviewView.onResolveAllDone = { [weak self] keys in
                guard let self, let app = self.app else { return }
                for key in keys { app.resolveAgent(machine: key.machine, pane: key.pane) }
            }
            overviewView.onQuickLookChange = { [weak self] key in
                guard let self else { return }
                self.app?.refreshOverviewQuickLook(for: key, in: self.overviewView, fetchFiles: true)
                self.app?.syncOverviewPeeks()
            }
            overviewView.onFilterChange = { [weak self] in
                self?.app?.syncOverviewPeeks()
            }
            overviewView.onTick = { [weak self] in
                self?.sync()
            }
            overviewView.quickLookDrawer.onOpenPane = { [weak self] key in
                self?.app?.window?.makeKeyAndOrderFront(nil)
                self?.app?.openAgent(machine: key.machine, pane: key.pane)
            }
            overviewView.quickLookDrawer.onDecide = { [weak self] key, requestID, decision, message in
                self?.app?.decide(machine: key.machine, pane: key.pane, request: requestID, decision, message: message)
            }
            overviewView.quickLookDrawer.onAnswer = { [weak self] key, requestID, answers in
                self?.app?.decide(machine: key.machine, pane: key.pane, request: requestID, .allow, answers: answers)
            }
            overviewView.quickLookDrawer.onReply = { [weak self] key, text in
                self?.app?.reply(machine: key.machine, pane: key.pane, text: text, keys: ["enter"])
            }
            overviewView.quickLookDrawer.onAnswerQuestion = { [weak self] key, target, answer in
                self?.app?.answerQuestion(machine: key.machine, pane: key.pane, target: target, answer)
            }
            overviewView.quickLookDrawer.onOpenChangedFile = { [weak self] key, file, group in
                self?.app?.window?.makeKeyAndOrderFront(nil)
                self?.app?.overviewOpenChangedFile(key: key, file: file, group: group)
            }
            overviewView.didShow()

            container.addSubview(overviewView)
            container.addSubview(corner)
            NSLayoutConstraint.activate([
                overviewView.topAnchor.constraint(equalTo: container.topAnchor),
                overviewView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                overviewView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                overviewView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                corner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                corner.topAnchor.constraint(equalTo: container.topAnchor),
                corner.widthAnchor.constraint(equalToConstant: WindowButtons.width),
                corner.heightAnchor.constraint(equalToConstant: TabBarView.height),
            ])
        }

        win.contentView = container
    }

    func sync() {
        guard !isClosing, let app else { return }
        window?.title = Self.windowTitle(for: mode, app: app)

        switch mode {
        case .overview:
            let agents = app.agentEntries()
            var source = OverviewSource()
            for (key, session) in app.connections {
                source.features[key] = session.store.features
                for pane in session.store.state.panes {
                    if let git = pane.git { source.git[PaneKey(machine: key, pane: pane.id)] = git }
                }
            }
            overviewView.update(lanes: OverviewModel.lanes(agents, source: source))
            overviewView.setProgress(app.agentProgress(agents))
            if let qlKey = overviewView.quickLookKey {
                app.refreshOverviewQuickLook(for: qlKey, in: overviewView, fetchFiles: false)
            }
            app.syncOverviewPeeks()

        case .workspace(let machine, let workspaceID):
            guard let connection = app.connections[machine] else {
                emptyLabel.stringValue = "Machine disconnected."
                emptyLabel.isHidden = false
                splitView.isHidden = true
                tabBar.update(tabs: [], selected: nil)
                return
            }
            let store = connection.store
            guard let workspace = store.state.workspace(workspaceID) else {
                emptyLabel.stringValue = "This workspace was closed."
                emptyLabel.isHidden = false
                splitView.isHidden = true
                tabBar.update(tabs: [], selected: nil)
                return
            }
            tabBar.workspace = workspace.id
            let tabs = workspace.tabs
            let activeTab = tabs.first { $0.id == selectedTabID }
                ?? tabs.first { $0.id == workspace.activeTab }
                ?? tabs.first
            selectedTabID = activeTab?.id

            let tabItems = tabs.map { tab -> (id: TabID, title: String, custom: String?, maximized: Bool, mark: AgentMark?, agent: String?) in
                let title = store.displayTitle(of: tab)
                let mark = app.agentMark(machine: machine, panes: tab.layout.panes)
                return (tab.id, title, tab.title, false, mark?.mark, nil)
            }
            tabBar.update(tabs: tabItems, selected: activeTab?.id)
            tabBar.breadcrumb = activeTab.map { (connection.title, workspace.name, store.displayTitle(of: $0)) }

            guard let activeTab else {
                emptyLabel.stringValue = "No tabs in \(workspace.name)."
                emptyLabel.isHidden = false
                splitView.isHidden = true
                return
            }
            emptyLabel.isHidden = true
            splitView.isHidden = false

            let liveIDs = Set(store.state.panes.filter { $0.exited == nil }.map(\.id))
            for (key, host) in paneHosts where key.machine == machine && !liveIDs.contains(key.pane) {
                host.detach()
                paneHosts.removeValue(forKey: key)
            }

            var shownHosts: [PaneID: PaneHostView] = [:]
            for paneID in activeTab.layout.panes {
                guard let pane = store.state.pane(paneID), liveIDs.contains(paneID) else { continue }
                let key = PaneKey(machine: machine, pane: paneID)
                let host: PaneHostView
                if let existing = paneHosts[key] {
                    host = existing
                } else {
                    let created = PaneHostView(
                        pane: pane,
                        store: store,
                        font: AppDelegate.terminalFont(size: app.terminalFontSize)
                    )
                    created.terminal.machine = machine
                    created.terminal.onDropFiles = { [weak app] urls in app?.dropFiles(urls, on: key) }
                    created.terminal.onPaste = { [weak app] terminal in app?.handleTerminalPaste(into: terminal, key: .command) ?? false }
                    created.terminal.onOpenLink = { [weak app] target in
                        app?.openSemanticTerminalLink(target, machine: machine, pane: paneID)
                    }
                    created.terminal.contextMenu = { [weak app] in app?.paneMenu(for: key) }
                    created.onDecide = { [weak app] request, decision, message in
                        app?.decide(machine: machine, pane: paneID, request: request, decision, message: message)
                    }
                    created.onAnswer = { [weak app] request, answers in
                        app?.decide(machine: machine, pane: paneID, request: request, .allow, answers: answers)
                    }
                    created.onChoose = { [weak app] choice in
                        app?.reply(machine: machine, pane: paneID, text: choice, keys: ["enter"])
                    }
                    created.onAnswerQuestion = { [weak app] target, answer in
                        app?.answerQuestion(machine: machine, pane: paneID, target: target, answer)
                    }
                    created.agentMenu = { [weak app, weak store] in
                        guard let app else { return nil }
                        let agent = store?.state.pane(paneID)?.agent
                        let canReply = store?.hello?.features.contains(.paneKeys) == true && agent?.state == .waiting
                            && agent?.needsAttention == true && agent?.acceptsReplies == true
                        return app.agentMenu(machine: machine, pane: paneID, canReply: canReply)
                    }
                    created.header.onResolve = { [weak app] in
                        app?.resolveAgent(machine: machine, pane: paneID)
                    }
                    created.header.onSplitRight = { [weak store] in
                        guard let store else { return }
                        Task { _ = try? await store.backend.split(paneID, direction: .right) }
                    }
                    created.onShowChanges = { [weak app] in
                        app?.window?.makeKeyAndOrderFront(nil)
                        app?.openAgent(machine: machine, pane: paneID)
                        app?.showInspector(.changes, takeKeyboard: true)
                    }
                    created.onClose = { [weak store] in
                        guard let store else { return }
                        Task { try? await store.backend.closePane(paneID) }
                    }
                    paneHosts[key] = created
                    host = created
                }
                let paneGit = app.git(paneID, in: store)
                host.git = paneGit
                host.chrome = app.withAnswer(PaneChrome(
                    agent: app.monitorsAgents(machine) ? pane.agent : nil,
                    command: pane.command,
                    cwd: pane.cwd,
                    home: store.hello?.machine?.home,
                    canDecide: store.features.contains(.agentDecide),
                    progress: app.showsProgress(store) ? pane.progress : nil,
                    git: paneGit
                ), machine: machine, pane: paneID)
                host.refreshElapsed()
                shownHosts[paneID] = host
            }
            splitView.show(activeTab.layout, hosts: shownHosts, maximized: nil)
        }
    }

    func applyScale() {
        tabBarHeight?.constant = TabBarView.height
        tabBar.applyScale()
        overviewView.applyScale()
        sync()
    }

    func applyColors() {
        container.layer?.backgroundColor = Theme.background.cgColor
        overviewView.refreshColors()
        let font = AppDelegate.terminalFont(size: app?.terminalFontSize ?? AppDelegate.defaultFontSize)
        for host in paneHosts.values {
            host.applyTheme(force: true)
            host.fontChanged(font)
        }
    }

    @objc func closeThisWindow() {
        window?.close()
    }

    @objc func minimizeThisWindow() {
        window?.miniaturize(nil)
    }

    @objc func toggleThisFullScreen() {
        guard let win = window as? FramelessWindow else { return }
        // Always exit native macOS full screen cleanly even if FullScreenStyle was switched back to notchFill.
        if win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
            return
        }
        if FullScreenStyle.current == .native && windowedFrame == nil {
            if !win.styleMask.contains(.titled) {
                win.styleMask.insert([.titled, .fullSizeContentView])
                win.titleVisibility = .hidden
                win.titlebarAppearsTransparent = true
                win.standardWindowButton(.closeButton)?.isHidden = true
                win.standardWindowButton(.miniaturizeButton)?.isHidden = true
                win.standardWindowButton(.zoomButton)?.isHidden = true
            }
            win.collectionBehavior = [.fullScreenPrimary]
            win.toggleFullScreen(nil)
            return
        }
        if let frame = windowedFrame {
            windowedFrame = nil
            win.fillsScreen = false
            win.level = .normal
            container.layer?.cornerRadius = AppDelegate.cornerRadius
            win.hasShadow = true
            win.setFrame(frame, display: true)
        } else if let screen = win.screen ?? NSScreen.main {
            windowedFrame = win.frame
            win.fillsScreen = true
            win.level = AppDelegate.fullScreenLevel
            container.layer?.cornerRadius = 0
            win.hasShadow = false
            win.setFrame(screen.frame, display: true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        isClosing = true
        overviewView.didHide()
        for host in paneHosts.values {
            host.detach()
        }
        paneHosts.removeAll()
        app?.secondaryWindows.removeAll { $0 === self }
        if mode == .overview {
            app?.syncOverviewPeeks()
        }
    }
}

// MARK: - AppDelegate Multi-Window & Native Full Screen

extension AppDelegate {
    /// `⇧⌘N`: Opens a new Clotho peer window (or legacy workspace window if unified views are off).
    @objc func newWindow(_ sender: Any?) {
        if useUnifiedViews, viewCanvas != nil {
            _ = openNewPeerWindow()
            return
        }
        if let ws = store.focusedWorkspace {
            _ = openWorkspaceInNewWindow(machine: focusedMachine, workspace: ws.id)
        } else {
            _ = openOverviewInNewWindow()
        }
    }

    /// Opens `workspace` on `machine` in an independent secondary Clotho window.
    @discardableResult
    func openWorkspaceInNewWindow(machine: MachineKey, workspace: WorkspaceID) -> MainWindowController {
        let controller = MainWindowController(app: self, mode: .workspace(machine: machine, workspace: workspace))
        secondaryWindows.append(controller)
        if !UserDefaults.standard.bool(forKey: "LaunchInBackground") {
            controller.showWindow(nil)
        } else {
            controller.window?.orderBack(nil)
        }
        return controller
    }

    /// `Window ▸ New Overview Window`: opens a live Agent Overview window for a second display.
    @objc func openOverviewWindow(_ sender: Any?) {
        _ = openOverviewInNewWindow()
    }

    @discardableResult
    func openOverviewInNewWindow() -> MainWindowController {
        let controller = MainWindowController(app: self, mode: .overview)
        secondaryWindows.append(controller)
        if !UserDefaults.standard.bool(forKey: "LaunchInBackground") {
            controller.showWindow(nil)
        } else {
            controller.window?.orderBack(nil)
        }
        syncOverviewPeeks()
        return controller
    }

    func syncSecondaryWindows() {
        for controller in secondaryWindows { controller.sync() }
    }

    func setFullScreenStyle(_ style: FullScreenStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: FullScreenStyle.defaultsKey)
        applyFullScreenBehavior(to: window)
        for controller in secondaryWindows {
            applyFullScreenBehavior(to: controller.window as? FramelessWindow)
        }
    }

    func applyFullScreenBehavior(to win: FramelessWindow?) {
        guard let win else { return }
        if FullScreenStyle.current == .native {
            win.collectionBehavior = [.fullScreenPrimary]
        } else {
            win.collectionBehavior = [.fullScreenNone]
        }
    }

    /// Resolves and opens a clicked semantic terminal link: website URLs open in the default browser,
    /// and files on ANY machine (local or remote) open inline in `FilePreviewView` (HTML, Markdown, code,
    /// images, PDFs).
    func openSemanticTerminalLink(_ target: TerminalLinkTarget, machine: MachineKey, pane paneID: PaneID) {
        switch target {
        case .webURL(let url):
            guard let scheme = url.scheme?.lowercased(),
                  TerminalLinkDetector.allowedWebSchemes.contains(scheme) else { return }
            NSWorkspace.shared.open(url)
        case .file(let rawPath, let line, _):
            guard let conn = connections[machine] else { return }
            let store = conn.store
            let pane = store.state.pane(paneID)
            let home = store.hello?.machine?.home ?? (machine == Self.localKey ? NSHomeDirectory() : nil)
            let cwd = pane?.cwd
            let repoRoot = pane?.git?.root

            // Build candidate absolute paths in priority order (cwd -> repoRoot -> git diff a/b stripped).
            var candidates: [String] = []
            func addCandidate(_ path: String?) {
                guard let path, !path.isEmpty, !candidates.contains(path) else { return }
                candidates.append(path)
            }
            addCandidate(TerminalLinkDetector.resolvePath(rawPath, cwd: cwd, home: home, repoRoot: repoRoot))
            if !rawPath.hasPrefix("/"), !rawPath.hasPrefix("~") {
                if let repoRoot {
                    addCandidate(TerminalLinkDetector.resolvePath(rawPath, cwd: repoRoot, home: home, repoRoot: nil))
                }
                if rawPath.hasPrefix("a/") || rawPath.hasPrefix("b/") {
                    let stripped = String(rawPath.dropFirst(2))
                    addCandidate(TerminalLinkDetector.resolvePath(stripped, cwd: cwd, home: home, repoRoot: repoRoot))
                    if let repoRoot {
                        addCandidate(TerminalLinkDetector.resolvePath(stripped, cwd: repoRoot, home: home, repoRoot: nil))
                    }
                }
            }
            guard !candidates.isEmpty else { return }

            guard let backend = try? fileBackend(for: conn.machine) else {
                showNotice("Couldn't preview “\(URL(fileURLWithPath: rawPath).lastPathComponent)”",
                           detail: "File access is not available for \(conn.machine.label).",
                           action: nil, then: nil)
                return
            }

            if conn.machine.isLocal {
                let fm = FileManager.default
                guard let existing = candidates.first(where: { fm.fileExists(atPath: $0) }) else {
                    showNotice("File not found", detail: candidates[0], action: nil, then: nil)
                    return
                }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: existing, isDirectory: &isDir), isDir.boolValue {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: existing)])
                    return
                }
                if useUnifiedViews, viewCanvas != nil {
                    openFileAsUnifiedView(machineKey: machine, path: existing, line: line, besidePane: PaneKey(machine: machine, pane: paneID))
                } else {
                    openFilePreview(machineKey: machine, machine: conn.machine, path: existing, line: line,
                                    repoRoot: repoRoot, backend: backend, machineHome: home)
                }
                return
            }

            // Remote machine: resolve first existing candidate via `FileBackend.stat`, then open inline.
            Task { @MainActor [weak self] in
                guard let self else { return }
                for candidate in candidates {
                    if let entry = try? await backend.stat(candidate) {
                        if entry.isDirectory {
                            showNotice("Folder on \(conn.machine.label)", detail: candidate, action: nil, then: nil)
                            return
                        }
                        if useUnifiedViews, viewCanvas != nil {
                            openFileAsUnifiedView(machineKey: machine, path: candidate, line: line, besidePane: PaneKey(machine: machine, pane: paneID))
                        } else {
                            openFilePreview(machineKey: machine, machine: conn.machine, path: candidate, line: line,
                                            repoRoot: repoRoot, backend: backend, machineHome: home)
                        }
                        return
                    }
                }
                showNotice("File not found on \(conn.machine.label)", detail: candidates[0], action: nil, then: nil)
            }
        }
    }
}
