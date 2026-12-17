import AppKit
import ClothoKit

// The inspector on the window's right (View ▸ Toggle Inspector, ⌥⌘B, or the sidebar.right button at the
// far right of the title row). Three views, picked in the segmented control in its band: Changes (what
// changed in the focused pane's work tree: ChangesView), Files, and Activity (the focused pane's agent's
// history: ActivityView). It remembers the view. Against a daemon without `git.changes` (before clothod
// 0.1.32) it is the file sidebar it always was: no control, Files only.
//
// Files lists the focused pane's folder on the pane's machine and follows the pane as it moves (a `cd`,
// another pane, another machine) until the user browses somewhere else; then "Follow Pane" brings it
// back.
//
// Double-clicking a file on another machine opens a copy of it here in its default app and uploads
// each save back (RemoteEdits in ClothoKit); a file on this Mac opens in place. Each opened row shows
// its copy's state (open, syncing, synced, conflict, failed).
//
// It slides out and in like the left sidebar and keeps its width while hidden, so it's never laid
// out at width 0 (1.0.13's crash). Its left edge drags to resize, and the width is remembered.

final class FileSidebarView: NSView {
    /// The inspector's views, in the control's order.
    enum Kind: String, CaseIterable {
        case changes, files, activity

        var title: String {
            switch self {
            case .changes: return "Changes"
            case .files: return "Files"
            case .activity: return "Activity"
            }
        }
    }

    /// The default that remembers the view.
    static let kindKey = "InspectorView"

    /// While the Overview covers the window: nothing here is in the accessibility tree, as nothing here
    /// takes a click or the keyboard (the rule is in ChangesDiffView.swift). Not `isHidden`: that is the
    /// view's own shown or hidden state.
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
    /// The row Files' machine name and Follow Pane sit in, under the band, when the band holds the control.
    static var filesRowHeight: CGFloat { s(26) }

    let pane: FilePane
    let segmented = NSSegmentedControl()
    let changesView: ChangesView
    let activityView: ActivityView
    /// The view the user picked last (remembered). `shown` is what shows.
    private(set) var kind: Kind
    /// Whether the focused machine's daemon supports `git.changes`.
    private(set) var changesAvailable = false
    /// Whether the focused machine's daemon supports `agent.history`.
    private(set) var activityAvailable = false
    /// Whether the inspector shows the segmented control (either `Changes` or `Activity` is available).
    var available: Bool { changesAvailable || activityAvailable }
    /// Total changed files for the `Changes (N)` badge (0 hides the count).
    private(set) var changesCount = 0
    /// The view on screen: the picked one if supported by the current machine, else Files.
    var shown: Kind {
        guard available else { return .files }
        switch kind {
        case .changes: return changesAvailable ? .changes : .files
        case .files: return .files
        case .activity: return activityAvailable ? .activity : .files
        }
    }
    /// The picked view changed, or what the machine offers did.
    var onShownChange: (() -> Void)?
    private var titleCenter: NSLayoutConstraint!
    private var paneTop: NSLayoutConstraint!
    private var followTrailing: NSLayoutConstraint!
    private var followGone: NSLayoutConstraint!
    let title = NSTextField(labelWithString: "")
    let followButton = NSButton()
    var onResize: ((CGFloat) -> Void)?
    var onResizeEnd: (() -> Void)?
    /// Lists the focused pane's folder as it changes; off once the user browses away.
    private(set) var following = true
    /// The focused pane's machine and folder, as last told.
    private(set) var target: (machine: Machine, folder: String)?

    /// The band at the top, as tall as the tab bar; the toggle sits at its right end.
    static var bandHeight: CGFloat { TabBarView.height }

    init(app: AppDelegate, changes: ChangesModel) {
        pane = FilePane(app: app, machine: .local, path: "~", choosable: false, side: "sidebar", compact: true)
        changesView = ChangesView(model: changes)
        activityView = ActivityView(app: app)
        kind = UserDefaults.standard.string(forKey: Self.kindKey).flatMap(Kind.init(rawValue:)) ?? .changes
        super.init(frame: .zero)
        wantsLayer = true
        withAppearance { layer?.backgroundColor = Theme.sidebar.cgColor }
        setAccessibilityIdentifier("FileSidebar")
        setAccessibilityLabel("Files")

        segmented.segmentCount = Kind.allCases.count
        for (index, kind) in Kind.allCases.enumerated() { segmented.setLabel(kind.title, forSegment: index) }
        segmented.trackingMode = .selectOne
        segmented.segmentStyle = .rounded
        segmented.controlSize = .small
        segmented.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        segmented.target = self
        segmented.action = #selector(segmentPicked)
        segmented.setAccessibilityLabel("Inspector view")
        segmented.isHidden = true
        segmented.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        changesView.isHidden = true
        activityView.isHidden = true

        title.font = NSFont.systemFont(ofSize: s(12), weight: .semibold)
        title.textColor = Theme.secondaryText
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        followButton.title = "↩ Follow Pane"
        followButton.bezelStyle = .inline
        followButton.controlSize = .small
        followButton.font = NSFont.systemFont(ofSize: s(11), weight: .medium)
        followButton.toolTip = "Go back to the focused pane's folder, and follow it again"
        followButton.target = self
        followButton.action = #selector(followAgain)
        followButton.isHidden = true

        pane.onUserNavigate = { [weak self] in self?.stopFollowing() }
        pane.onLoaded = { [weak self] _ in self?.updateFollowButton() }

        let divider = NSBox()
        divider.boxType = .custom
        divider.borderWidth = 0
        divider.fillColor = Theme.divider
        let handle = ResizeHandle()
        // The pointer's distance past the left edge is how much narrower (or, negative, wider) it gets.
        handle.onDrag = { [weak self] x in
            guard let self else { return }
            onResize?(bounds.width - x)
        }
        handle.onEnd = { [weak self] in self?.onResizeEnd?() }
        for view in [title, followButton, pane, changesView, activityView, segmented, divider, handle] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // Clear of the toggle at the band's right end (in the band; in its own row under it, of the edge).
        followTrailing = followButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -AppDelegate.fileToggleInset)
        followGone = followButton.widthAnchor.constraint(equalToConstant: 0)
        titleCenter = title.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.bandHeight / 2)
        paneTop = pane.topAnchor.constraint(equalTo: topAnchor, constant: Self.bandHeight)
        for view in [changesView, activityView] as [NSView] {
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor, constant: Self.bandHeight),
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            segmented.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(10)),
            // Clear of the toggle at the band's right end.
            segmented.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -AppDelegate.fileToggleInset),
            segmented.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.bandHeight / 2),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(12)),
            titleCenter,
            followButton.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: s(8)),
            followButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            followTrailing,
            paneTop,
            pane.leadingAnchor.constraint(equalTo: leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: trailingAnchor),
            pane.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            handle.topAnchor.constraint(equalTo: topAnchor),
            handle.bottomAnchor.constraint(equalTo: bottomAnchor),
            handle.leadingAnchor.constraint(equalTo: leadingAnchor),
            handle.widthAnchor.constraint(equalToConstant: 5),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withAppearance { layer?.backgroundColor = Theme.sidebar.cgColor }
    }

    // MARK: The three views

    override func layout() {
        super.layout()
        fitSegments()
    }

    /// The width each label needs, and the least room kept around it.
    static func segmentLabelWidths(font: NSFont?, changesCount: Int = 0) -> [CGFloat] {
        let font = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        let titles = Kind.allCases.map { $0 == .changes && changesCount > 0 ? "Changes (\(changesCount))" : $0.title }
        return titles.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }
    }
    static let segmentMinPadding: CGFloat = 10

    /// Updates the `Changes (N)` badge count on the Changes segment.
    func setChangesCount(_ count: Int) {
        let clamped = max(0, count)
        guard clamped != changesCount else { return }
        changesCount = clamped
        updateChangesSegmentLabel()
        fitSegments()
    }

    private func updateChangesSegmentLabel(compact: Bool = false) {
        let title = (changesCount > 0 && !compact) ? "Changes (\(changesCount))" : Kind.changes.title
        if segmented.label(forSegment: 0) != title {
            segmented.setLabel(title, forSegment: 0)
        }
    }

    /// Shares the control's width among the segments by what their labels need, so all three read whole
    /// beside the toggle even at the inspector's least width (equal segments don't fit there).
    private func fitSegments() {
        guard !segmented.isHidden, segmented.frame.width > 0 else { return }
        let room = segmented.frame.width - CGFloat(Kind.allCases.count + 1)
        let badgedLabels = Self.segmentLabelWidths(font: segmented.font, changesCount: changesCount)
        let badgedMinTotal = badgedLabels.reduce(0, +) + Self.segmentMinPadding * CGFloat(badgedLabels.count)
        let compact = changesCount > 0 && badgedMinTotal > room
        updateChangesSegmentLabel(compact: compact)
        let labels = compact ? Self.segmentLabelWidths(font: segmented.font, changesCount: 0) : badgedLabels
        let padding = max(Self.segmentMinPadding, ((room - labels.reduce(0, +)) / CGFloat(labels.count)).rounded(.down))
        for (index, label) in labels.enumerated() where abs(segmented.width(forSegment: index) - (label + padding)) > 0.5 {
            segmented.setWidth(label + padding, forSegment: index)
        }
    }

    @objc private func segmentPicked() {
        guard Kind.allCases.indices.contains(segmented.selectedSegment) else { return }
        select(Kind.allCases[segmented.selectedSegment])
    }

    /// Shows a view and remembers it. On a machine with Files alone the choice is kept for later.
    func select(_ new: Kind) {
        kind = new
        UserDefaults.standard.set(new.rawValue, forKey: Self.kindKey)
        apply()
    }

    /// Convenience setter when both Changes and Activity availability move together.
    func setAvailable(_ on: Bool) {
        setAvailability(changes: on, activity: on)
    }

    /// Updates feature-gated availability independently for Changes (`git.changes`) and Activity (`agent.history`).
    /// Without either feature, the inspector falls back to the plain Files sidebar without overwriting the remembered tab.
    func setAvailability(changes: Bool, activity: Bool) {
        guard changes != changesAvailable || activity != activityAvailable else { return }
        changesAvailable = changes
        activityAvailable = activity
        apply()
    }

    private func apply() {
        let shown = shown
        segmented.isHidden = !available
        segmented.setEnabled(changesAvailable, forSegment: 0)
        segmented.setEnabled(true, forSegment: 1)
        segmented.setEnabled(activityAvailable, forSegment: 2)
        segmented.selectedSegment = Kind.allCases.firstIndex(of: shown) ?? 1
        // With the control in the band, Files' own line (the machine, Follow Pane) moves under it.
        titleCenter.constant = available ? Self.bandHeight + Self.filesRowHeight / 2 - s(2) : Self.bandHeight / 2
        paneTop.constant = available ? Self.bandHeight + Self.filesRowHeight : Self.bandHeight
        followTrailing.constant = available ? -s(10) : -AppDelegate.fileToggleInset
        let files = shown == .files
        pane.isHidden = !files
        title.isHidden = !files
        if files { updateFollowButton() } else { followButton.isHidden = true }
        changesView.isHidden = shown != .changes
        activityView.isHidden = shown != .activity
        setAccessibilityLabel(available ? "Inspector" : "Files")
        if files { refollow() }
        fitSegments()
        onShownChange?()
    }

    /// Whether the keyboard is somewhere in the inspector (a list of it).
    var hasKeyboard: Bool {
        guard !isHidden, let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    /// Gives the shown view's list the keyboard.
    func takeKeyboard() {
        switch shown {
        case .changes: changesView.list.takeKeyboard()
        case .files: window?.makeFirstResponder(pane.table)
        case .activity: window?.makeFirstResponder(activityView.table)
        }
    }

    /// The focused pane is on `machine`, in `folder` (nil: no pane, or its folder isn't known yet).
    func follow(machine: Machine, folder: String?) {
        let new = folder.map { (machine, $0) }
        let changed = new?.0 != target?.machine || new?.1 != target?.folder
        target = new
        title.stringValue = machine.isLocal ? ComputerName.current : machine.label
        // Listed only while Files shows; picking Files lists the folder then (`apply`).
        if following, changed, let new, shown == .files { pane.show(machine: new.0, folder: new.1) }
        updateFollowButton()
    }

    /// Lists the pane's folder again even if it didn't change (the sidebar was just shown).
    func refollow() {
        guard following, let target else { return }
        pane.show(machine: target.machine, folder: target.folder)
    }

    @objc func followAgain() {
        following = true
        refollow()
        updateFollowButton()
    }

    private func stopFollowing() {
        following = false
        updateFollowButton()
    }

    private func updateFollowButton() {
        defer {
            // In its own row, a hidden Follow Pane leaves its room to the machine's name.
            followGone.isActive = available && followButton.isHidden
        }
        guard shown == .files, let target else { return followButton.isHidden = true }
        followButton.isHidden = following || (target.machine == pane.machine && target.folder == pane.path)
    }
}

// MARK: The sidebar in the window

extension AppDelegate {
    static let fileSidebarWidthRange: ClosedRange<CGFloat> = 220...720
    static var fileSidebarDefaultWidth: CGFloat { s(300) }
    static let showFileSidebarKey = "ShowFileSidebar"
    /// Room the toggle takes at the title row's right end: the tab bar stops before it.
    static var fileToggleInset: CGFloat { sidebarToggleSize + s(16) }

    var savedFileSidebarWidth: CGFloat {
        let saved = CGFloat(UserDefaults.standard.double(forKey: "FileSidebarWidth"))
        return saved > 0 ? Self.clampFileSidebar(saved) : Self.fileSidebarDefaultWidth
    }

    static func clampFileSidebar(_ width: CGFloat) -> CGFloat {
        min(max(width.rounded(), fileSidebarWidthRange.lowerBound), fileSidebarWidthRange.upperBound)
    }

    var isFileSidebarShown: Bool { fileSidebarTrailing.constant == 0 }

    /// Adds the file sidebar and its toggle to the window, and returns their constraints, the tab bar's
    /// and the terminal area's trailing edges among them.
    func makeFileSidebar(corner: NSView) -> [NSLayoutConstraint] {
        let files = FileSidebarView(app: self, changes: changesModel)
        files.translatesAutoresizingMaskIntoConstraints = false
        files.onShownChange = { [weak self] in self?.inspectorVisibilityChanged() }
        files.changesView.onOpenFull = { [weak self] _, _ in self?.openChangesDiff() }
        files.changesView.onCommentToAgent = { [weak self] path, startLine, endLine, anchor in
            self?.showDiffCommentPopover(path: path, startLine: startLine, endLine: endLine, relativeTo: anchor)
        }
        wireChangesListMenu(files.changesView.list)
        files.changesView.onLeave = { [weak self] in
            guard let self else { return }
            returnKeyboardToPanes()
        }
        files.pane.onOpenFile = { [weak self] location, entry in self?.openFile(location, size: entry.size) }
        files.pane.badge = { [weak self] location in self?.fileBadge(location) }
        files.pane.fillMenu = { [weak self] menu, locations in self?.fillFileMenu(menu, locations) }
        files.pane.onRename = { [weak self] location, name in self?.renameFile(location, to: name) }
        container.addSubview(files)
        fileSidebar = files

        let shown = UserDefaults.standard.bool(forKey: Self.showFileSidebarKey)
        let width = savedFileSidebarWidth
        fileSidebarWidth = files.widthAnchor.constraint(equalToConstant: width)
        // Slid out past the window's right edge, at its full width.
        fileSidebarTrailing = files.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: shown ? 0 : width)
        files.isHidden = !shown
        files.onResize = { [weak self] width in self?.fileSidebarWidth.constant = Self.clampFileSidebar(width) }
        files.onResizeEnd = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(Double(fileSidebarWidth.constant), forKey: "FileSidebarWidth")
        }

        let toggle = QuietButton(symbol: "sidebar.right", label: "Show/Hide Inspector", pointSize: s(13)) { [weak self] in
            self?.showOrHideFileSidebar(self?.fileSidebarToggle)
        }
        toggle.toolTip = "Show/Hide Inspector (⌥⌘B)"
        toggle.setAccessibilityLabel("Show/Hide Inspector")
        toggle.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(toggle)
        fileSidebarToggle = toggle

        tabBarTrailing = tabBar.trailingAnchor.constraint(equalTo: files.leadingAnchor, constant: shown ? 0 : -Self.fileToggleInset)
        return [
            files.topAnchor.constraint(equalTo: sidebar.topAnchor),
            files.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            fileSidebarWidth,
            fileSidebarTrailing,
            tabBarTrailing,
            splitView.trailingAnchor.constraint(equalTo: files.leadingAnchor),
            toggle.widthAnchor.constraint(equalToConstant: Self.sidebarToggleSize),
            toggle.heightAnchor.constraint(equalToConstant: Self.sidebarToggleSize),
            toggle.centerYAnchor.constraint(equalTo: corner.centerYAnchor),
            toggle.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -s(8)),
        ]
    }

    /// View ▸ Toggle Inspector (⌥⌘B): slides it in or out, and remembers which.
    @objc func showOrHideFileSidebar(_ sender: Any?) {
        uncoverWindow()
        let show = !isFileSidebarShown
        log("file sidebar: \(show ? "show" : "hide") (\(Self.describeTrigger(sender)))")
        // Hidden with the keyboard in one of its lists: the terminal takes it back.
        if !show, fileSidebar.hasKeyboard { returnKeyboardToPanes() }
        defer { inspectorVisibilityChanged() }
        UserDefaults.standard.set(show, forKey: Self.showFileSidebarKey)
        let animate = sender != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if show {
            fileSidebar.isHidden = false
            followFocusedPaneInFileSidebar()
            fileSidebar.refollow()
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = animate ? 0.18 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = animate
            (animate ? fileSidebarTrailing.animator() : fileSidebarTrailing).constant = show ? 0 : fileSidebarWidth.constant
            (animate ? tabBarTrailing.animator() : tabBarTrailing).constant = show ? 0 : -Self.fileToggleInset
            if animate { window.contentView?.layoutSubtreeIfNeeded() }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isFileSidebarShown else { return }
                self.fileSidebar.isHidden = true
            }
        })
        if !animate, !show { fileSidebar.isHidden = true }
        updatePrimaryViewWindowBarInsets(fileSidebarShown: show)
    }

    /// Tells the inspector where the focused pane is (every sync; cheap when nothing moved): Files its
    /// folder, Changes its work tree, Activity its agent.
    func followFocusedPaneInFileSidebar() {
        guard let fileSidebar else { return }
        let session = focusedConnection
        let pane = store.focusedPane
        let listsChanges = store.features.contains(.gitChanges)
        let listsHistory = store.features.contains(.agentHistory)
        let listsTurns = store.features.contains(.agentTurns)
        let listsActivity = listsHistory || listsTurns
        let paneGit = pane.flatMap { git($0.id, in: store) }
        // Changes hears of every sync, shown or not: the centre diff reads the same model.
        changesModel.setFocused(pane.map {
            ChangesModel.Target(machine: session.key, machineName: session.title, pane: $0.id, git: paneGit,
                                featureOn: listsChanges, connected: store.isConnected,
                                tokenOn: store.features.contains(.gitChangesToken))
        })
        fileSidebar.setAvailability(changes: listsChanges, activity: listsActivity)
        fileSidebar.setChangesCount(listsChanges ? (paneGit?.changes?.total.files ?? 0) : 0)
        refreshTurnReviewDrawerIfShown()
        guard isFileSidebarShown else { return }
        fileSidebar.follow(machine: session.machine, folder: pane?.cwd)
        fileSidebar.activityView.follow(
            machine: session.key,
            pane: pane?.id,
            hasAgent: monitorsAgents(session.key) && pane?.agent != nil,
            canList: listsActivity,
            canTurns: listsTurns,
            isOscSourced: pane?.agent?.isOscSourced == true
        )
    }

    /// What of the inspector shows changed (slid in or out, another view, the centre diff): the views
    /// that fetch are told, so nothing is asked of a daemon for a view nobody sees.
    func inspectorVisibilityChanged() {
        guard let fileSidebar else { return }
        let shown = isFileSidebarShown ? fileSidebar.shown : nil
        changesModel.isVisible = shown == .changes || isChangesDiffShown
        changesModel.keepsSelection = isChangesDiffShown
        fileSidebar.activityView.isVisible = shown == .activity
    }

    /// Slides the inspector in if it's hidden, on `kind`; `takeKeyboard` puts the keyboard in its list.
    /// On a machine with Files alone, that is what shows.
    func showInspector(_ kind: FileSidebarView.Kind, takeKeyboard: Bool) {
        guard let fileSidebar else { return }
        uncoverWindow()
        fileSidebar.select(kind)
        if !isFileSidebarShown { showOrHideFileSidebar(nil) }
        inspectorVisibilityChanged()
        if takeKeyboard {
            window.contentView?.layoutSubtreeIfNeeded()
            fileSidebar.takeKeyboard()
        }
    }

    @objc func showInspectorChanges(_ sender: Any?) { showInspector(.changes, takeKeyboard: true) }
    @objc func showInspectorFiles(_ sender: Any?) { showInspector(.files, takeKeyboard: true) }
    @objc func showInspectorActivity(_ sender: Any?) { showInspector(.activity, takeKeyboard: true) }
}

// MARK: Opening files

extension AppDelegate {
    /// Above this, opening asks first: the whole file comes down.
    static let largeFileBytes: UInt64 = 200 * 1_000_000

    var remoteEdits: RemoteEdits {
        if let existing = remoteEditsStore { return existing }
        let edits = RemoteEdits(root: Self.openFilesRoot)
        edits.backendFor = { [weak self] key in
            guard let self, let machine = Machine.all().first(where: { $0.key == key }) else { return nil }
            return try? fileBackend(for: machine)
        }
        edits.onChange = { [weak self] _, edit in self?.remoteEditChanged(edit) }
        remoteEditsStore = edits
        return edits
    }

    /// ~/Library/Caches/<bundle id>/open: per machine, per file. Tests get their own temp folder.
    static var openFilesRoot: URL {
        // Test runs of the app (OpenFilesRoot=/tmp/cmac-open) keep their copies apart.
        if let custom = UserDefaults.standard.string(forKey: "OpenFilesRoot") { return URL(fileURLWithPath: custom) }
        if Bundle.main.bundleURL.pathExtension != "app" {
            return FileManager.default.temporaryDirectory.appendingPathComponent("clotho-tests-open-\(getpid())")
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "app.clotho.desktop").appendingPathComponent("open")
    }

    /// At launch: copies the machines have every change of go; the others keep syncing. Then every
    /// ten minutes, copies idle for an hour that no app holds open go too.
    func startOpenFileCleanup() {
        let edits = remoteEdits
        let removed = edits.cleanUp(idle: 0, inUse: Self.isOpenByAnyProcess)
        if !removed.isEmpty { log("open files: removed \(removed.count) synced copies") }
        for id in edits.edits.keys { edits.watch(id) }
        openFileCleanupTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.remoteEdits.cleanUp(idle: 3600, inUse: Self.isOpenByAnyProcess) }
        }
    }

    /// Whether any process has the file open (many editors don't keep it open; the idle time covers them).
    nonisolated static func isOpenByAnyProcess(_ url: URL) -> Bool {
        var pids = [Int32](repeating: 0, count: 64)
        let bytes = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, url.path, 0, &pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return bytes > 0
    }

    /// Opens a file from the sidebar: in place on this Mac; from another machine, through a copy
    /// whose saves go back. `app` is Open With's choice. `revealIfItRuns` (Open in Editor): a file its
    /// default app would run is shown in Finder instead.
    func openFile(_ location: Location, size: UInt64?, with app: URL? = nil, revealIfItRuns: Bool = false) {
        if location.machine.isLocal {
            return launch(URL(fileURLWithPath: location.path), with: app, revealIfItRuns: revealIfItRuns)
        }
        if let size, size > Self.largeFileBytes {
            let alert = NSAlert()
            alert.messageText = "Open “\(location.name)”?"
            alert.informativeText = "It's \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)). "
                + "Clotho downloads all of it from \(location.machine.label) first."
            alert.addButton(withTitle: "Download and Open")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.downloadAndOpen(location, with: app, revealIfItRuns: revealIfItRuns)
            }
            return
        }
        downloadAndOpen(location, with: app, revealIfItRuns: revealIfItRuns)
    }

    private func downloadAndOpen(_ location: Location, with app: URL?, revealIfItRuns: Bool) {
        let key = "\(location.machine.key)\n\(location.path)"
        openingFiles.insert(key)
        fileSidebar?.pane.refreshRows()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                openingFiles.remove(key)
                fileSidebar?.pane.refreshRows()
            }
            do {
                let files = try fileBackend(for: location.machine)
                let edit = try await remoteEdits.open(machine: location.machine.key, machineName: location.machine.label,
                                                      path: location.path, backend: files)
                log("open files: \(location.machine.key):\(location.path) → \(edit.localPath)")
                launch(edit.localURL, with: app, revealIfItRuns: revealIfItRuns)
            } catch {
                showNotice("Couldn't open “\(location.name)” from \(location.machine.label)", detail: error.localizedDescription,
                           action: nil, then: nil)
            }
        }
    }

    /// What the last `launch` did, for the tests.
    static var lastLaunch: (url: URL, revealed: Bool)?

    private func launch(_ url: URL, with app: URL?, revealIfItRuns: Bool = false) {
        let reveal = revealIfItRuns && app == nil && OpenSafety.runsWhenOpened(url)
        Self.lastLaunch = (url, reveal)
        // Tests (OpenFilesInApps=NO) stop here, so nothing opens on the machine running them.
        if UserDefaults.standard.object(forKey: "OpenFilesInApps") != nil, !UserDefaults.standard.bool(forKey: "OpenFilesInApps") {
            return log("open files: would \(reveal ? "show in Finder" : "open") \(url.path)")
        }
        if reveal {
            log("open files: \(url.path) would run if opened; shown in Finder")
            return NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        if let app {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// The row's badge: what its copy is doing.
    func fileBadge(_ location: Location) -> (String, NSColor)? {
        if openingFiles.contains("\(location.machine.key)\n\(location.path)") { return ("opening", Theme.dimText) }
        guard !location.machine.isLocal, let edit = remoteEditsStore?.edit(machine: location.machine.key, path: location.path) else { return nil }
        switch edit.state {
        case .open: return ("open", Theme.dimText)
        case .syncing: return ("syncing", Theme.accent)
        case .synced: return ("synced", Theme.success)
        case .conflict: return ("conflict", Theme.warning)
        case .failed: return ("not saved", Theme.danger)
        }
    }

    private func remoteEditChanged(_ edit: RemoteEdit?) {
        fileSidebar?.pane.refreshRows()
        guard let edit else { return }
        switch edit.state {
        case .conflict where !shownConflicts.contains(edit.id):
            shownConflicts.insert(edit.id)
            askAboutConflict(edit.id)
        case .failed:
            showNotice("Couldn't save “\(edit.name)” to \(edit.machineName)", detail: edit.failure, action: "Try Again") { [weak self] in
                guard let self else { return }
                Task { @MainActor in await self.remoteEdits.sync(edit.id) }
            }
        case .synced, .open:
            shownConflicts.remove(edit.id)
        default: break
        }
    }

    /// "Changed on devbox since you opened it": Overwrite, Save a Copy Beside, or Discard My Changes.
    func askAboutConflict(_ id: String) {
        guard let edit = remoteEdits.edits[id], edit.state == .conflict else { return }
        if window.attachedSheet != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.askAboutConflict(id) }
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = edit.conflictRemote == nil
            ? "“\(edit.name)” was deleted on \(edit.machineName) since you opened it"
            : "“\(edit.name)” changed on \(edit.machineName) since you opened it"
        let copy = RemoteEdits.copyName(for: edit.name, taken: [])
        alert.informativeText = "Your save isn't on \(edit.machineName) yet. Overwrite replaces their version with yours. "
            + "Save a Copy Beside keeps theirs and puts yours in “\(copy)”. Discard My Changes replaces your copy with theirs."
        alert.addButton(withTitle: "Overwrite")
        alert.addButton(withTitle: "Save a Copy Beside")
        alert.addButton(withTitle: "Discard My Changes")
        alert.buttons[2].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            let choice: RemoteEdits.Resolution = switch response {
            case .alertFirstButtonReturn: .overwrite
            case .alertSecondButtonReturn: .saveCopyBeside
            default: .discard
            }
            log("open files: \(edit.name) conflict → \(choice)")
            Task { @MainActor in
                do {
                    try await self.remoteEdits.resolve(id, choice)
                    self.fileSidebar?.pane.reload()
                } catch {
                    self.showNotice("Couldn't save “\(edit.name)” to \(edit.machineName)", detail: error.localizedDescription, action: nil, then: nil)
                }
            }
        }
    }
}

// MARK: The context menu

extension AppDelegate {
    func fillFileMenu(_ menu: NSMenu, _ locations: [Location]) {
        guard let pane = fileSidebar?.pane, let first = locations.first else { return }
        let entry = pane.entry(for: first)
        let single = locations.count == 1
        let isFile = entry.map { !$0.isDirectory } ?? true
        let machine = first.machine

        menu.addItem(ClosureMenuItem(title: "Open") { [weak self, weak pane] in
            for location in locations {
                if let entry = pane?.entry(for: location), entry.isDirectory {
                    pane?.onUserNavigate?()
                    pane?.load(location.path)
                    return
                }
                self?.openFile(location, size: pane?.entry(for: location)?.size)
            }
        })
        if single, isFile {
            menu.addItem(ClosureMenuItem(title: "Preview in Clotho") { [weak self] in
                guard let self, let backend = try? fileBackend(for: first.machine) else { return }
                let key = first.machine.key
                if useUnifiedViews, viewCanvas != nil,
                   let activePane = store.focusedPane?.id {
                    openFileAsUnifiedView(machineKey: key, path: first.path, line: nil, besidePane: PaneKey(machine: focusedMachine, pane: activePane))
                    return
                }
                let home = connections[key]?.store.hello?.machine?.home ?? (first.machine.isLocal ? NSHomeDirectory() : nil)
                openFilePreview(machineKey: key, machine: first.machine, path: first.path, line: nil,
                                repoRoot: store.focusedPane?.git?.root, backend: backend, machineHome: home)
            })
            menu.addItem(ClosureMenuItem(title: "Open With…") { [weak self] in self?.chooseAppToOpen(first, size: entry?.size) })
        }
        menu.addItem(.separator())
        if machine.isLocal {
            menu.addItem(ClosureMenuItem(title: "Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(locations.map { URL(fileURLWithPath: $0.path) })
            })
        } else {
            let copies = locations.compactMap { remoteEditsStore?.edit(machine: machine.key, path: $0.path)?.localURL }
            let reveal = ClosureMenuItem(title: "Reveal Local Copy") { NSWorkspace.shared.activateFileViewerSelecting(copies) }
            reveal.isEnabled = !copies.isEmpty
            menu.addItem(reveal)
        }
        menu.addItem(ClosureMenuItem(title: "Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(locations.map(\.path).joined(separator: "\n"), forType: .string)
        })
        if !machine.isLocal {
            menu.addItem(ClosureMenuItem(title: "Download To…") { [weak self] in self?.chooseDownloadFolder(locations) })
        }
        let others = Machine.enabled().filter { $0 != machine }
        if !others.isEmpty {
            let copyTo = NSMenuItem(title: "Copy to Machine", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for other in others {
                // Into that machine's focused pane's folder, else its home.
                let folder = connections[other.key]?.store.focusedPane?.cwd ?? "~"
                let label = other.isLocal ? ComputerName.current : other.label
                submenu.addItem(ClosureMenuItem(title: "\(label): \((folder as NSString).lastPathComponent)") { [weak self] in
                    self?.copy(locations, to: Location(machine: other, path: folder), then: nil)
                })
            }
            copyTo.submenu = submenu
            menu.addItem(copyTo)
        }
        menu.addItem(.separator())
        if single {
            menu.addItem(ClosureMenuItem(title: "Rename") { [weak pane] in
                guard let pane, let row = pane.shownNames.firstIndex(of: first.name) else { return }
                pane.beginRename(row: row)
            })
        }
        menu.addItem(ClosureMenuItem(title: "Delete…") { [weak self] in self?.confirmDelete(locations) })
    }

    private func chooseAppToOpen(_ location: Location, size: UInt64?) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Open"
        panel.message = "Choose an app to open “\(location.name)” with."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let app = panel.url else { return }
            self?.openFile(location, size: size, with: app)
        }
    }

    private func chooseDownloadFolder(_ locations: [Location]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.prompt = "Download"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            self?.copy(locations, to: Location(machine: .local, path: folder.path), then: nil)
        }
    }

    func renameFile(_ location: Location, to name: String) {
        let folder = (location.path as NSString).deletingLastPathComponent
        let target = filePath(folder.isEmpty ? "/" : folder, name)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let files = try fileBackend(for: location.machine)
                _ = try await files.rename(location.path, to: target, overwrite: false)
                remoteEditsStore?.moved(machine: location.machine.key, from: location.path, to: target)
            } catch {
                showNotice("Couldn't rename “\(location.name)”", detail: error.localizedDescription, action: nil, then: nil)
            }
            fileSidebar?.pane.reload()
        }
    }

    private func confirmDelete(_ locations: [Location]) {
        guard let first = locations.first else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let place = first.machine.isLocal ? ComputerName.current : first.machine.label
        alert.messageText = locations.count == 1 ? "Delete “\(first.name)” on \(place)?" : "Delete \(locations.count) items on \(place)?"
        alert.informativeText = "This can't be undone. Folders are deleted with everything in them."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { @MainActor in
                do {
                    let files = try self.fileBackend(for: first.machine)
                    for location in locations {
                        let isFolder = self.fileSidebar?.pane.entry(for: location)?.isDirectory ?? false
                        try await files.remove(location.path, recursive: isFolder)
                    }
                } catch {
                    self.showNotice("Couldn't delete “\(first.name)”", detail: error.localizedDescription, action: nil, then: nil)
                }
                self.fileSidebar?.pane.reload()
            }
        }
    }
}
