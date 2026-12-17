import AppKit
import ClothoKit

/// Minimal, window-draggable top chrome strip shared by the main window and every peer
/// `ClothoWindowController` when rendering the unified View canvas.
final class ViewWindowBar: NSView {
    static var height: CGFloat { TabBarView.height }

    var onDockToSidebar: (() -> Void)?
    var onNewWindow: (() -> Void)?
    var onPopOutActive: (() -> Void)?

    var isCoveredForAccessibility = false {
        didSet {
            guard isCoveredForAccessibility != oldValue else { return }
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    override func accessibilityChildren() -> [Any]? {
        isCoveredForAccessibility ? [] : super.accessibilityChildren()
    }

    override func isAccessibilityHidden() -> Bool {
        isCoveredForAccessibility || super.isAccessibilityHidden()
    }

    let titleStack = NSStackView()
    let trailingStack = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private var dockButton: QuietButton!
    private var newWindowButton: QuietButton!
    private let bottomRule = NSBox()
    private var leadingConstraint: NSLayoutConstraint!
    private var trailingConstraint: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        dockButton = QuietButton(symbol: "sidebar.squares.left", label: "Dock to Sidebar", pointSize: s(12)) { [weak self] in
            self?.onDockToSidebar?()
        }
        newWindowButton = QuietButton(symbol: "macwindow.badge.plus", label: "New Window", pointSize: s(12)) { [weak self] in
            self?.onNewWindow?()
        }
        dockButton.toolTip = "Dock this View back into the sidebar"
        dockButton.isHidden = true
        newWindowButton.toolTip = "New Window (⇧⌘N)"

        titleLabel.font = .systemFont(ofSize: s(12), weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.font = .systemFont(ofSize: s(11), weight: .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        titleStack.orientation = .horizontal
        titleStack.alignment = .centerY
        titleStack.spacing = s(6)
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleStack.addArrangedSubview(titleLabel)
        titleStack.addArrangedSubview(subtitleLabel)

        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = s(4)
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.addArrangedSubview(dockButton)
        trailingStack.addArrangedSubview(newWindowButton)

        bottomRule.boxType = .custom
        bottomRule.borderWidth = 0
        bottomRule.translatesAutoresizingMaskIntoConstraints = false

        for btn in [dockButton!, newWindowButton!] {
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: s(24)).isActive = true
            btn.heightAnchor.constraint(equalToConstant: s(24)).isActive = true
        }

        addSubview(titleStack)
        addSubview(trailingStack)
        addSubview(bottomRule)

        leadingConstraint = titleStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(12))
        leadingConstraint.priority = .defaultHigh
        trailingConstraint = trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -s(10))
        trailingConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            leadingConstraint,
            titleStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -s(10)),
            trailingConstraint,
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            bottomRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomRule.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomRule.heightAnchor.constraint(equalToConstant: 1),
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, subtitle: String?, showsDockButton: Bool) {
        if titleLabel.stringValue != title { titleLabel.stringValue = title }
        let sub = subtitle ?? ""
        subtitleLabel.stringValue = sub.isEmpty ? "" : "·  \(sub)"
        subtitleLabel.isHidden = sub.isEmpty
        dockButton.isHidden = !showsDockButton
    }

    func setInsets(leading: CGFloat, trailing: CGFloat) {
        leadingConstraint.constant = leading
        trailingConstraint.constant = -trailing
    }

    func applyColors() {
        withAppearance {
            layer?.backgroundColor = Theme.sidebar.cgColor
            titleLabel.textColor = Theme.foreground
            subtitleLabel.textColor = Theme.dimText
            bottomRule.fillColor = Theme.divider
        }
    }

    func applyScale() {
        titleLabel.font = .systemFont(ofSize: s(12), weight: .semibold)
        subtitleLabel.font = .systemFont(ofSize: s(11), weight: .regular)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            (window as? FramelessWindow)?.toggleZoom()
        } else {
            window?.performDrag(with: event)
        }
    }
}

/// Full peer Clotho window backed by a `ClothoWindowID` in `ViewStore`.
///
/// Every peer window can independently toggle its own sidebar (`⌘/`), host any `RootView`
/// (with cross-machine splits, tabs, HTML/Markdown previews, and Git diffs), accept drag-and-drop
/// Views from any other Clotho window, or dock its Views back into the sidebar.
@MainActor
final class ClothoWindowController: NSWindowController, NSWindowDelegate {
    weak var app: AppDelegate?
    let windowID: ClothoWindowID

    let container = NSView()
    let sidebar = SidebarView()
    let windowBar = ViewWindowBar()
    let canvas = ViewCanvasView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var sidebarWidth: NSLayoutConstraint!
    private var sidebarLeading: NSLayoutConstraint!
    private var windowBarLeading: NSLayoutConstraint!
    private var windowBarHeight: NSLayoutConstraint!
    private var sidebarToggle: QuietButton!
    private var groupViews: [ViewGroupID: ViewGroupView] = [:]
    private var windowedFrame: NSRect?
    private var isClosing = false
    private(set) var isSidebarHidden: Bool = true

    init(app: AppDelegate, windowID: ClothoWindowID, initialFrame: NSRect? = nil, showSidebar: Bool = false) {
        self.app = app
        self.windowID = windowID

        let frame = initialFrame ?? Self.defaultFrame(from: app.window?.frame)
        let style: NSWindow.StyleMask = FullScreenStyle.current == .native
            ? [.titled, .fullSizeContentView, .resizable, .miniaturizable, .closable]
            : [.borderless, .resizable, .miniaturizable, .closable]
        let win = FramelessWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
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
        win.title = isDevBuild ? "Clotho Dev" : "Clotho"

        super.init(window: win)
        win.delegate = self
        win.startKeepingOnScreen()

        setupContent(in: win, frame: frame, showSidebar: showSidebar)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func defaultFrame(from base: NSRect?) -> NSRect {
        let baseFrame = base ?? NSRect(x: 160, y: 140, width: 1040, height: 700)
        return baseFrame.offsetBy(dx: 42, dy: -32)
    }

    private func setupContent(in win: FramelessWindow, frame: NSRect, showSidebar: Bool) {
        container.frame = NSRect(origin: .zero, size: frame.size)
        container.wantsLayer = true
        container.layer?.backgroundColor = Theme.background.cgColor
        container.layer?.cornerRadius = AppDelegate.cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true

        sidebar.translatesAutoresizingMaskIntoConstraints = false
        isSidebarHidden = !showSidebar
        let initialWidth = app?.savedSidebarWidth ?? SidebarView.width
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: initialWidth)
        sidebarLeading = sidebar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: showSidebar ? 0 : -initialWidth)
        sidebar.isHidden = !showSidebar
        sidebar.onResize = { [weak self] width in
            guard let self else { return }
            self.sidebarWidth.constant = min(max(width.rounded(), AppDelegate.sidebarMinimumWidth), AppDelegate.sidebarMaximumWidth)
        }
        app?.wireUnifiedSidebar(sidebar, forWindow: windowID)

        windowBar.translatesAutoresizingMaskIntoConstraints = false
        windowBar.onDockToSidebar = { [weak self] in
            guard let self else { return }
            self.app?.dockPeerWindowToSidebar(self.windowID)
        }
        windowBar.onNewWindow = { [weak self] in
            self?.app?.openNewPeerWindow()
        }

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.onRatioChange = { [weak self] splitID, ratio in
            guard let self, let rootID = self.app?.viewStore.windows[self.windowID]?.activeRoot else { return }
            self.app?.viewStore.setSplitRatio(splitID, ratio: ratio, in: rootID)
        }

        emptyLabel.textColor = Theme.dimText
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        let corner = WindowButtons(
            target: self,
            close: #selector(closeThisWindow),
            minimize: #selector(minimizeThisWindow),
            fullScreen: #selector(toggleThisFullScreen)
        )
        corner.translatesAutoresizingMaskIntoConstraints = false

        sidebarToggle = AppDelegate.makeSidebarToggle { [weak self] in
            self?.toggleSidebar(animated: true)
        }

        container.addSubview(sidebar)
        container.addSubview(windowBar)
        container.addSubview(canvas)
        container.addSubview(emptyLabel)
        container.addSubview(corner)
        container.addSubview(sidebarToggle)

        windowBarLeading = windowBar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor)
        windowBarHeight = windowBar.heightAnchor.constraint(equalToConstant: ViewWindowBar.height)

        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: container.topAnchor),
            sidebarLeading,
            sidebar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            sidebarWidth,

            windowBar.topAnchor.constraint(equalTo: container.topAnchor),
            windowBarLeading,
            windowBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            windowBarHeight,

            canvas.topAnchor.constraint(equalTo: windowBar.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            canvas.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),

            corner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            corner.topAnchor.constraint(equalTo: container.topAnchor),
            corner.widthAnchor.constraint(equalToConstant: WindowButtons.width),
            corner.heightAnchor.constraint(equalTo: windowBar.heightAnchor),
            windowBar.titleStack.leadingAnchor.constraint(greaterThanOrEqualTo: sidebarToggle.trailingAnchor, constant: s(10)),
        ] + AppDelegate.sidebarToggleConstraints(sidebarToggle, corner: corner, sidebar: sidebar))

        updateWindowBarInsets(hidden: isSidebarHidden)
        win.contentView = container
    }

    func toggleSidebar(animated: Bool = true) {
        let hide = !isSidebarHidden
        isSidebarHidden = hide
        if !hide { sidebar.isHidden = false }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let runAnim = animated && !reduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = runAnim ? 0.18 : 0
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ctx.allowsImplicitAnimation = runAnim
            (runAnim ? sidebarLeading.animator() : sidebarLeading).constant = hide ? -sidebarWidth.constant : 0
            if runAnim { container.layoutSubtreeIfNeeded() }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isSidebarHidden else { return }
                self.sidebar.isHidden = true
            }
        })
        if !runAnim, hide { sidebar.isHidden = true }
        updateWindowBarInsets(hidden: hide)
        app?.viewStore.updateWindow(windowID, sidebarVisible: !hide)
    }

    private func updateWindowBarInsets(hidden: Bool? = nil) {
        let isHidden = hidden ?? isSidebarHidden
        let leading = isHidden ? AppDelegate.hiddenTabBarInset : s(12)
        windowBar.setInsets(leading: leading, trailing: s(10))
    }

    func sync(agents: [AgentEntry]) {
        guard !isClosing, let app else { return }
        guard let winState = app.viewStore.windows[windowID],
              app.viewStore.roots[winState.activeRoot] != nil else {
            emptyLabel.stringValue = "No active View."
            emptyLabel.isHidden = false
            canvas.show(layout: nil, groups: [:], maximized: nil)
            windowBar.configure(title: "Clotho", subtitle: nil, showsDockButton: false)
            return
        }
        let rootID = winState.activeRoot

        emptyLabel.isHidden = true
        let isDetached = !app.viewStore.sidebarOrder.contains(rootID)
        let title = app.displayTitle(forRoot: rootID)
        let machineNames = app.machineNamesSummary(for: rootID)
        windowBar.configure(title: title, subtitle: machineNames, showsDockButton: isDetached)
        let prefix = isDevBuild ? "Clotho Dev" : "Clotho"
        window?.title = "\(prefix) — \(title)"

        if !isSidebarHidden {
            let flatItems = app.unifiedSidebarItems(selectedRootID: rootID)
            sidebar.updateUnifiedViews(
                agents: agents,
                items: flatItems,
                machineGroups: app.unifiedSidebarMachineGroups(items: flatItems),
                machineChoices: app.machinePickerChoices(),
                grouping: SidebarViewsGrouping.current
            )
            sidebar.setProgress(app.agentProgress(agents))
        }

        app.renderRoot(rootID, into: canvas, groupViews: &groupViews, windowID: windowID)
    }

    func applyColors() {
        container.withAppearance {
            container.layer?.backgroundColor = Theme.background.cgColor
            windowBar.applyColors()
            canvas.applyColors()
            sidebar.setVibrancy(Theme.sidebarVibrancy)
        }
    }

    func applyScale() {
        windowBarHeight.constant = ViewWindowBar.height
        windowBar.applyScale()
        sidebar.applyScale()
        updateWindowBarInsets()
    }

    @objc func closeThisWindow() {
        window?.close()
    }

    @objc func minimizeThisWindow() {
        (window as? FramelessWindow)?.minimize()
    }

    @objc func toggleThisFullScreen() {
        guard let win = window as? FramelessWindow else { return }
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

    func windowDidMove(_ notification: Notification) {
        persistFrame()
    }

    func windowDidResize(_ notification: Notification) {
        persistFrame()
    }

    private func persistFrame() {
        guard !isClosing, let frame = window?.frame else { return }
        app?.viewStore.updateWindow(windowID, frame: frame)
    }

    func windowWillClose(_ notification: Notification) {
        isClosing = true
        // Detach hosted content views without tearing down live daemon panes.
        for gv in groupViews.values {
            gv.configure(tabs: [], content: nil, focused: false)
        }
        groupViews.removeAll()
        app?.peerWindowDidClose(windowID)
    }
}
