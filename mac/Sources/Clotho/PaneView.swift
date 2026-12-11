import AppKit
import ClothoKit
import SwiftTerm

// One pane: a plain SwiftTerm TerminalView fed by the backend's stream for that pane.
//
// The PTY size belongs to the daemon. The host sends the size it has room for as the pane's viewport,
// and only ever resizes its terminal to the pane's actual size (from the subscribe reply, a snapshot or
// `resized`), anchored top-left when the two differ.

final class PaneTerminalView: TerminalView {
    // Set around every feed. SwiftTerm parses synchronously inside feed, so whatever the emulator sends
    // meanwhile is an automatic reply to a query (DA, DSR, colors), which the daemon answers itself.
    // Keys, paste, and mouse and focus reports come from event handlers, outside feed.
    nonisolated(unsafe) var isFeeding = false
    var paneID: PaneID = 0
    var machine: MachineKey = AppDelegate.localKey
    /// The right-click menu, when the program running here isn't taking mouse events.
    var contextMenu: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }
    // Files dropped on the terminal upload to the pane's folder; holding ⌥ types their paths instead.
    var onDropFiles: (([URL]) -> Void)?
    /// Asked first on paste: (⌘V, Edit › Paste, the pane menu's Paste). True when it took the paste
    /// (an image, see ImagePaste); false pastes the clipboard's text as before.
    var onPaste: ((PaneTerminalView) -> Bool)?
    /// Called when the user ⌘-clicks a detected semantic URL (`http`/`https`) or `file:line(:col)` path.
    var onOpenLink: ((TerminalLinkTarget) -> Void)?

    /// Underline overlay shown beneath a semantic link while hovering with ⌘ held.
    private let linkUnderlineLayer = CALayer()
    private(set) var hoveredLinkTarget: TerminalLinkTarget?

    override func paste(_ sender: Any) {
        if onPaste?(self) == true { return }
        super.paste(sender)
    }

    /// Tests stand in for a key window, which a test's window never is: the terminal then has focus
    /// whenever it has the keyboard, so taking and losing it reports focus (mode 1004) as in the app.
    static var assumesKeyWindow = false
    private var hasKeyboard = false

    override var hasFocus: Bool {
        get { Self.assumesKeyWindow ? hasKeyboard : super.hasFocus }
        set {
            // The keyboard came here: ⌘↩ and ⌘. now mean this pane's ask bar (AskBar.swift).
            if newValue, !hasKeyboard { (superview as? PaneHostView)?.askBar?.becameKeyTarget() }
            hasKeyboard = newValue
            super.hasFocus = newValue
        }
    }

    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        // A focus report: CSI I (in) or CSI O (out), with CSI as ESC [ or the 8-bit 0x9b.
        let last = data.last
        let isFocusReport = (last == 0x49 || last == 0x4f)
            && (data.count == 3 && data.first == 0x1b && data.dropFirst().first == 0x5b || data.count == 2 && data.first == 0x9b)
        if isFeeding {
            if takingKeyboardQuietly, isFocusReport, last == 0x49 {
                owesFocusIn = true
                emulator = source
            }
            return
        }
        // Whatever the terminal says about its focus now is newer than the report it owed.
        if isFocusReport { owesFocusIn = false }
        // A covered pane reports no mouse. With any-motion reporting on (mode 1003) SwiftTerm reports the
        // pointer wherever it is within the terminal's bounds, whatever is over it; its `mouseMoved` isn't
        // open to override, so the report stops here, on its way out.
        if Self.isMouseReport(data), Thread.isMainThread, MainActor.assumeIsolated({ isCovered?() == true }) { return }
        super.send(source: source, data: data)
    }

    /// Whether `data` is one mouse report, in any of the encodings a program can ask for: X10 and UTF-8
    /// (CSI M and three values), SGR and SGR pixels (CSI < b;x;y M or m), urxvt (CSI b;x;y M).
    nonisolated static func isMouseReport(_ data: ArraySlice<UInt8>) -> Bool {
        var body = data
        if body.first == 0x9b {
            body = body.dropFirst()
        } else if body.count >= 2, body.first == 0x1b, body.dropFirst().first == 0x5b {
            body = body.dropFirst(2)
        } else {
            return false
        }
        if body.first == 0x4d { return (4...7).contains(body.count) }
        guard let last = body.last, last == 0x4d || last == 0x6d else { return false }
        var numbers = body.dropLast()
        if numbers.first == 0x3c { numbers = numbers.dropFirst() } else if last == 0x6d { return false }
        let fields = numbers.split(separator: 0x3b, omittingEmptySubsequences: false)
        return fields.count == 3 && fields.allSatisfy { !$0.isEmpty && $0.allSatisfy { (0x30...0x39).contains($0) } }
    }

    /// Inside `takeKeyboardQuietly`.
    private nonisolated(unsafe) var takingKeyboardQuietly = false
    /// The terminal took the keyboard quietly and its focus-in report was dropped: the pane's app (vim,
    /// tmux, an agent, with mode 1004 on) still thinks the terminal is unfocused. SwiftTerm counts the
    /// report as made, so it won't send it again by itself.
    private(set) nonisolated(unsafe) var owesFocusIn = false
    /// The emulator whose report was dropped (SwiftTerm keeps the view's own reference to itself).
    private nonisolated(unsafe) weak var emulator: Terminal?

    /// Takes the keyboard for a focus change the user didn't make (see `sync`): the focus-in report isn't
    /// sent as input, it is owed until `payFocusIn`.
    func takeKeyboardQuietly(in window: NSWindow) {
        takingKeyboardQuietly = true
        withoutReplies { _ = window.makeFirstResponder(self) }
        takingKeyboardQuietly = false
    }

    /// The user is at this pane after all: sends the focus-in report that was dropped, if the terminal
    /// still has the focus (and the app still wants reports: SwiftTerm checks mode 1004).
    func payFocusIn() {
        guard owesFocusIn else { return }
        owesFocusIn = false
        guard window?.firstResponder === self, hasFocus, let emulator else { return }
        // As SwiftTerm reports focus itself: under the terminal's lock.
        emulator.terminalLock.withLock { emulator.setTerminalFocus(true) }
    }

    func feedFromBackend(_ bytes: Data) {
        withoutReplies { bytes.withUnsafeBytes { raw in feed(byteArray: ArraySlice(raw.bindMemory(to: UInt8.self))) } }
    }

    /// Runs something that may make the emulator answer on its own (a feed, or a resize, which sends an
    /// in-band size report when the app asked for one with ?2048), dropping those answers.
    func withoutReplies(_ body: () -> Void) {
        // The value from before, not false: a call inside a feed must not let replies out again.
        let was = isFeeding
        isFeeding = true
        body()
        isFeeding = was
    }

    /// Mac editing keys a terminal app can't get from SwiftTerm, sent the way iTerm2 (Natural Text
    /// Editing), Ghostty and kitty send them. Returns whether it sent the key.
    ///
    /// - Shift-Return, the newline key in agent prompts such as Claude Code's and Codex's: ESC CR.
    ///   SwiftTerm sends it as a bare CR, which submits.
    /// - ⌘← and ⌘→, start and end of line: ^A and ^E. ⌘⌫, delete to the start of the line: ^U.
    ///   SwiftTerm sends nothing for these.
    ///
    /// With kitty keyboard flags set, SwiftTerm reports the full key (CSI 13;2u for Shift-Return),
    /// so the key goes to it.
    func sendEditingKey(_ event: NSEvent) -> Bool {
        guard let bytes = Self.legacyEditingKey(keyCode: event.keyCode, modifiers: event.modifierFlags,
                                                kittyFlags: keyboardEnhancementFlags.rawValue, composing: hasMarkedText())
        else { return false }
        send(bytes)
        return true
    }

    /// The bytes for `sendEditingKey` in legacy keyboard mode, or nil to leave the key to SwiftTerm.
    static func legacyEditingKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, kittyFlags: some BinaryInteger,
                                 composing: Bool) -> [UInt8]? {
        guard kittyFlags == 0, !composing else { return nil }
        switch (keyCode, modifiers.intersection([.shift, .control, .option, .command])) {
        case (36, .shift), (76, .shift): return [0x1b, 0x0d]  // Return, keypad Enter
        case (123, .command): return [0x01]                   // ←
        case (124, .command): return [0x05]                   // →
        case (51, .command): return [0x15]                    // Delete (backspace)
        default: return nil
        }
    }

    // MARK: Selecting while the app takes the mouse

    /// Set from an Option-press to its release, while mouse reporting is turned off for it.
    private var optionSelecting = false

    /// An app that takes mouse events (Claude Code, Codex, vim with mouse=a) gets clicks and drags, so
    /// a drag selects nothing. Holding a modifier still selects text here, as in other Mac terminals:
    /// Shift (SwiftTerm, as in Ghostty and kitty, unless the app captures Shift) or Option (as in iTerm2).
    override func mouseDown(with event: NSEvent) {
        // A new press means the menu's tracking already took the last menu click's release.
        swallowLeftClick = false
        if isMenuClick(event) {
            swallowLeftClick = true
            return showPaneMenu(for: event)
        }
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        if mods == .command, isCovered?() != true {
            let point = convert(event.locationInWindow, from: nil)
            if let link = semanticLink(at: point) {
                swallowLeftClick = true
                clearHoveredLink()
                onOpenLink?(link.match.target)
                return
            }
        }
        if event.modifierFlags.contains(.option), allowMouseReporting {
            optionSelecting = true
            allowMouseReporting = false
        }
        super.mouseDown(with: event)
    }

    /// Highlights the semantic link under `windowPoint` when ⌘ is held without ⌥/⌃.
    func updateHoveredLink(for windowPoint: NSPoint, modifiers: NSEvent.ModifierFlags) {
        let mods = modifiers.intersection([.command, .option, .control])
        guard mods == .command, isCovered?() != true else {
            clearHoveredLink()
            return
        }
        let point = convert(windowPoint, from: nil)
        guard let link = semanticLink(at: point) else {
            clearHoveredLink()
            return
        }
        hoveredLinkTarget = link.match.target
        wantsLayer = true
        if linkUnderlineLayer.superlayer == nil {
            linkUnderlineLayer.zPosition = 50
            layer?.addSublayer(linkUnderlineLayer)
        }
        let x = CGFloat(link.colRange.lowerBound) * link.cellSize.width
        let width = CGFloat(link.colRange.count) * link.cellSize.width
        let yTop = CGFloat(link.row + 1) * link.cellSize.height
        let y = isFlipped ? (yTop - 1) : max(0, bounds.height - yTop)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        linkUnderlineLayer.backgroundColor = Theme.accent.cgColor
        linkUnderlineLayer.frame = CGRect(x: x, y: y, width: width, height: 1.5)
        linkUnderlineLayer.isHidden = false
        CATransaction.commit()
        NSCursor.pointingHand.set()
    }

    func clearHoveredLink() {
        guard hoveredLinkTarget != nil || !linkUnderlineLayer.isHidden else { return }
        hoveredLinkTarget = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        linkUnderlineLayer.isHidden = true
        CATransaction.commit()
        NSCursor.iBeam.set()
    }

    override func mouseDragged(with event: NSEvent) {
        if swallowLeftClick { return }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if swallowLeftClick {
            swallowLeftClick = false
            return
        }
        super.mouseUp(with: event)
        if optionSelecting {
            optionSelecting = false
            allowMouseReporting = true
        }
    }

    // MARK: The pane menu

    /// Set from a click that opened the pane menu until its release, so no part of it reaches the app.
    private var swallowLeftClick = false
    private var swallowRightClick = false

    /// Right-click and Ctrl-click open the pane menu even when the app takes the mouse (Claude Code,
    /// Codex); SwiftTerm would report them to the app instead. Option-right-click is the way through:
    /// it goes to the app as before, or opens the menu when the app doesn't take the mouse.
    private func isMenuClick(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        return modifiers == .control
    }

    override func rightMouseDown(with event: NSEvent) {
        swallowRightClick = false
        if event.modifierFlags.contains(.option) { return super.rightMouseDown(with: event) }
        swallowRightClick = true
        showPaneMenu(for: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        if swallowRightClick { return }
        super.rightMouseDragged(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        if swallowRightClick {
            swallowRightClick = false
            return
        }
        super.rightMouseUp(with: event)
    }

    /// Asks for the menu (the hook tests use) and shows it at the click.
    private func showPaneMenu(for event: NSEvent) {
        guard let menu = contextMenu?() else { return }
        // Testing aid: LogPaneMenuClicks=YES logs the menu instead of showing it.
        if UserDefaults.standard.bool(forKey: "LogPaneMenuClicks") {
            return log("pane \(paneID): pane menu (\(menu.items.count) items, Copy \(hasSelection ? "on" : "off"))")
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// Whether there is selected text for Copy.
    var hasSelection: Bool {
        validateUserInterfaceItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
    }

    func enableFileDrops() { registerForDraggedTypes([.fileURL]) }

    /// Whether something covers this pane (the centre diff): a pane nobody sees takes no drop.
    var isCovered: (() -> Bool)?
    private var dropOperation: NSDragOperation { isCovered?() == true ? [] : .copy }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isCovered?() != true else { return false }
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        if NSEvent.modifierFlags.contains(.option) {
            let quoted = urls.map { "'" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            send(txt: quoted.joined(separator: " ") + " ")
        } else {
            onDropFiles?(urls)
        }
        return true
    }
}

final class PaneHostView: NSView, PaneDataSink, TerminalViewDelegate {
    static let padding: CGFloat = 6

    // Top-left coordinates, for anchoring the terminal.
    override var isFlipped: Bool { true }

    let paneID: PaneID
    let terminal: PaneTerminalView
    let store: ModelStore
    /// The find bar and its highlights, while open (PaneSearch.swift).
    var search: PaneSearchController?
    /// The "Restored after restart" note, while the pane is marked restored (RestoredNote.swift).
    var restoredNote: RestoredNote?
    /// Set once × is clicked, so the note doesn't flash back before the daemon's update arrives.
    var dismissedRestore = false
    /// The × in the top-right corner, while the pointer is near it (PaneClose.swift).
    var closeButton: PaneCloseButton?
    /// What the × does: the app's Close Pane for this pane. Without it there's no ×.
    var onClose: (() -> Void)?
    var cornerTracking: NSTrackingArea?
    /// Tracks pointer movement over the terminal for ⌘-hover semantic link underlines (`PaneHostView`
    /// owns this because SwiftTerm's `TerminalView.mouseMoved` is not open to override).
    private var linkHoverTracking: NSTrackingArea?
    private var linkFlagsMonitor: Any?
    /// The git strip at the bottom (GitStrip.swift), while the pane is in a repo.
    var gitStrip: GitStrip?
    /// A click on the strip's change count: the app opens the inspector on Changes.
    var onShowChanges: (() -> Void)?
    /// The pane's git info (nil outside a repo, or without the daemon's `git`), from the model on every sync.
    var git: PaneGit? {
        didSet {
            guard git != oldValue else { return }
            updateGitStrip()
        }
    }

    /// The header across the top (PaneHeader.swift): the agent's chip or the program, and the folder.
    let header = PaneHeader()
    /// The permission request at the bottom, while the pane's agent waits on one (AskBar.swift).
    var askBar: AskBar?
    /// Non-modal inline Quick-Reply Bar docked at pane bottom for freeform agent replies (AskBar.swift).
    var quickReplyBar: QuickReplyBar?
    /// Tracks previous mark to fire a brief green pulse when transitioning into `.done` (`review`).
    var previousAgentMark: AgentMark?
    var reviewPulseActive = false
    var reviewPulseWork: DispatchWorkItem?
    /// Semantic outline layer: amber (`action`/`needsYou`) or red (`error`).
    let outline = CALayer()
    /// Brief 1.2s subtle green border pulse when a turn finishes (`review`/`done`).
    let donePulseLayer = CALayer()
    /// What the header, the outline and the ask bar show, from the model on every sync.
    var chrome = PaneChrome() {
        didSet {
            guard chrome != oldValue else { return }
            updateChrome()
        }
    }
    /// Answers a permission request by its id (the ask bar's buttons, ⌘↩, ⌘., and ⇧⌘. Deny with Reason).
    var onDecide: ((String, PermissionDecision, String?) -> Void)?
    /// Sends a chosen `AskUserQuestion` choice to the pane (text + Enter).
    var onChoose: ((String) -> Void)?
    /// The agent's menu, for the header's chip.
    var agentMenu: (() -> NSMenu?)?
    /// Gives the keyboard back when the find bar closes (the app's `returnKeyboard(to:)`).
    var onReturnKeyboard: (() -> Void)?
    /// The top constraints of what floats under the header (the restored note, the find bar), kept at
    /// `belowHeader` through a zoom.
    let belowHeaderConstraints = NSHashTable<NSLayoutConstraint>.weakObjects()

    /// The pane's `restored` mark, from the model on every sync.
    var restored: PaneRestore? {
        didSet {
            guard restored != oldValue else { return }
            if restored == nil { dismissedRestore = false }
            showRestored(dismissedRestore ? nil : restored)
        }
    }
    private var backend: SessionBackend { store.backend }

    /// The seq this view's terminal has applied up to; nil until the first snapshot.
    private(set) var haveSeq: UInt64?
    /// The PTY size, which the terminal always matches.
    private(set) var paneSize: Size
    private var sentViewport: Size?
    private var subscribed = false
    // Output arriving within one run loop turn is fed in one call.
    private var pending = Data()
    private var flushScheduled = false

    var isFocusedPane = false {
        didSet {
            updateBorder()
            if oldValue != isFocusedPane, git != nil { updateGitStrip() }
            askBar?.isFocused = isFocusedPane
        }
    }
    var showsFocusRing = false {
        didSet { updateBorder() }
    }

    init(pane: Pane, store: ModelStore, font: NSFont) {
        paneID = pane.id
        self.store = store
        paneSize = Size(cols: pane.cols, rows: pane.rows)
        terminal = PaneTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.cornerRadius = 4
        updateBorder()

        terminal.paneID = pane.id
        terminal.terminalDelegate = self
        terminal.font = font
        terminal.lineSpacing = TerminalPreferences.lineSpacing
        defaultSelection = terminal.selectedTextBackgroundColor
        applyTheme(force: true)
        terminal.optionAsMetaKey = TerminalPreferences.optionAsMeta
        applyCursorStyle()
        terminal.enableFileDrops()
        terminal.withoutReplies { terminal.resize(cols: pane.cols, rows: pane.rows) }
        addSubview(terminal)
        addSubview(header)
        header.chip.onMenu = { [weak self] in self?.agentMenu?() }
        header.onShowChanges = { [weak self] in self?.onShowChanges?() }
        // Until the first sync brings the rest.
        chrome = PaneChrome(command: pane.command, cwd: pane.cwd)
        header.show(chrome)
        outline.zPosition = 100
        outline.isHidden = true
        layer?.addSublayer(outline)
        donePulseLayer.zPosition = 99
        donePulseLayer.isHidden = true
        layer?.addSublayer(donePulseLayer)
        scaleObserver = NotificationCenter.default.addObserver(forName: UIScale.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scaleChanged() }
        }
        store.register(self, for: pane.id)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var scaleObserver: NSObjectProtocol?

    /// The app's zoom changed: the header and the ask bar are sized from it.
    private func scaleChanged() {
        header.applyScale()
        askBar?.applyScale()
        needsLayout = true
    }

    // MARK: Subscription

    // Panes subscribe while they're on screen and resume from their last seq when they come back.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            subscribe()
            installLinkFlagsMonitor()
        } else {
            unsubscribe()
            removeLinkFlagsMonitor()
            terminal.clearHoveredLink()
        }
    }

    private func installLinkFlagsMonitor() {
        guard linkFlagsMonitor == nil else { return }
        linkFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, let win = self.window, event.window === win else { return event }
            self.terminal.updateHoveredLink(for: win.mouseLocationOutsideOfEventStream, modifiers: event.modifierFlags)
            return event
        }
    }

    private func removeLinkFlagsMonitor() {
        if let linkFlagsMonitor { NSEvent.removeMonitor(linkFlagsMonitor) }
        linkFlagsMonitor = nil
    }

    // Subscribing waits for the first layout, so the subscribe carries a viewport: until someone types,
    // the most recent subscriber *with a viewport* decides the PTY size.
    private var wantsSubscription = false

    func subscribe() {
        guard !subscribed else { return }
        guard bounds.width > 0, bounds.height > 0 else {
            wantsSubscription = true
            needsLayout = true
            return
        }
        wantsSubscription = false
        subscribed = true
        store.beginSubscription(for: paneID, by: self)
        let id = paneID, have = haveSeq, viewport = fittedSize()
        sentViewport = viewport
        Task { [backend] in
            do {
                try await backend.subscribe(id, haveSeq: have, scrollback: 1000, viewport: viewport)
            } catch {
                log("subscribe pane \(id) failed: \(error)")
            }
        }
    }

    func unsubscribe() {
        wantsSubscription = false
        guard subscribed else { return }
        subscribed = false
        flush()
        let shouldUnsubscribe = store.endSubscription(for: paneID, by: self)
        guard shouldUnsubscribe else { return }
        let id = paneID
        Task { [backend] in try? await backend.unsubscribe(id) }
    }

    /// Called when the pane leaves the model for good (or a secondary window closes).
    func detach() {
        removeLinkFlagsMonitor()
        terminal.clearHoveredLink()
        unsubscribe()
        store.unregister(self, for: paneID)
        if let scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
        scaleObserver = nil
        removeFromSuperview()
    }

    // MARK: PaneDataSink

    /// Whether a running click trace leads to this pane's tab.
    private var isTraced: Bool {
        guard let target = ClickTrace.target, target.machine == terminal.machine, let tab = target.tab else { return false }
        return store.state.tab(tab)?.layout.contains(paneID) == true
    }

    func paneSubscribed(_ subscription: Subscription) {
        if isTraced { ClickTrace.mark("subscribed") }
        flush()
        applySize(Size(cols: subscription.cols, rows: subscription.rows))
    }

    func paneOutput(seq: UInt64, bytes: Data) {
        // A gap means a stream restarted under us (another subscribe); the snapshot or replay that follows fixes it.
        if let have = haveSeq, seq != have + UInt64(pending.count) {
            log("pane \(paneID): output at \(seq), expected \(have + UInt64(pending.count))")
        }
        if haveSeq == nil { haveSeq = seq }
        pending.append(bytes)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    func paneSnapshot(seq: UInt64, cols: Int, rows: Int, bytes: Data) {
        pending.removeAll()
        let traced = isTraced
        applySize(Size(cols: cols, rows: rows))
        defer { if traced { ClickTrace.mark("content") } }
        // The snapshot starts with a full reset, so earlier state doesn't matter.
        terminal.feedFromBackend(bytes)
        haveSeq = seq
        if search != nil {
            search?.outputArrived()
            searchLayoutChanged()
        }
    }

    func paneResized(cols: Int, rows: Int, seq: UInt64) {
        flush()
        applySize(Size(cols: cols, rows: rows))
    }

    func paneResync() {
        pending.removeAll()
    }

    func paneReset() {
        pending.removeAll()
        haveSeq = nil
        terminal.feedFromBackend(Data([0x1b, 0x63]))
    }

    /// The pane's app copied something (OSC 52, as Claude Code and Codex do when you select with the
    /// mouse in them). It goes on the clipboard only while the pane is in the window, so a pane on
    /// another tab or workspace can't replace what the user copied. The primary selection (`p`) has
    /// no Mac counterpart and is ignored. SwiftTerm's own OSC 52 handling (`clipboardCopy`) stays off,
    /// so a copy isn't applied twice.
    func paneClipboard(text: String, selection: Bool) {
        guard !selection, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        log("pane \(paneID): copied \(text.count) characters to the clipboard (OSC 52)")
    }

    private func flush() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        let bytes = pending
        pending = Data()
        let traced = isTraced
        if traced {
            ClickTrace.measure("feed \(bytes.count) bytes") { terminal.feedFromBackend(bytes) }
            ClickTrace.mark("content")
        } else {
            terminal.feedFromBackend(bytes)
        }
        haveSeq = (haveSeq ?? 0) + UInt64(bytes.count)
        if search != nil {
            search?.outputArrived()
            searchLayoutChanged()
        }
    }

    // MARK: Size

    /// One cell, measured from the terminal's own frame calculation.
    var cellSize: CGSize {
        let optimal = terminal.getOptimalFrameSize()
        let reserve = NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return CGSize(width: max(1, (optimal.width - reserve) / CGFloat(max(1, paneSize.cols))),
                      height: max(1, optimal.height / CGFloat(max(1, paneSize.rows))))
    }

    /// How many cells fit in this view, given the current font.
    func fittedSize(in size: CGSize? = nil) -> Size {
        let bounds = size ?? self.bounds.size
        let cell = cellSize
        let reserve = NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let width = bounds.width - Self.padding * 2 - reserve
        // Every pane has the header, so a new pane's first size (`size` given) counts it too. This pane
        // also keeps room for its ask bar while one shows, and in a repo for the git strip, whether or
        // not it's focused.
        let height = bounds.height - PaneHeader.height - Self.padding * 2 - (size == nil ? askBarHeight + quickReplyBarHeight + gitStripHeight : 0)
        return Size(cols: max(2, Int(width / cell.width)), rows: max(1, Int(height / cell.height)))
    }

    private func applySize(_ size: Size) {
        let current = terminal.terminalDimensions
        guard size != paneSize || current.cols != size.cols || current.rows != size.rows else { return }
        if UserDefaults.standard.bool(forKey: "LogModel") { log("pane \(paneID) terminal → \(size.cols)x\(size.rows)") }
        paneSize = size
        terminal.withoutReplies { terminal.resize(cols: size.cols, rows: size.rows) }
        needsLayout = true
    }

    /// Re-measures after a font change, keeping the terminal at the pane's size.
    func fontChanged(_ font: NSFont) {
        terminal.font = font
        terminal.withoutReplies { terminal.resize(cols: paneSize.cols, rows: paneSize.rows) }
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateCornerTracking()
        if let existing = linkHoverTracking { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        linkHoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === cornerTracking { setCornerHover(true) } else { super.mouseEntered(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        terminal.updateHoveredLink(for: event.locationInWindow, modifiers: event.modifierFlags)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === cornerTracking {
            setCornerHover(false)
        } else if event.trackingArea === linkHoverTracking {
            terminal.clearHoveredLink()
        } else {
            super.mouseExited(with: event)
        }
    }

    override func layout() {
        super.layout()
        // Sized to exactly the pane's cells (plus a little slack so rounding never loses a column),
        // so SwiftTerm's own frame-driven resize keeps the terminal at the pane's size.
        let optimal = terminal.getOptimalFrameSize()
        let size = CGSize(width: optimal.width + 0.5, height: optimal.height + 0.5)
        // Anchored top-left under the header, so a pane sized by another client lines up like a normal terminal.
        let frame = NSRect(origin: CGPoint(x: Self.padding, y: PaneHeader.height + Self.padding), size: size)
        if terminal.frame != frame { terminal.frame = frame }
        let headerFrame = NSRect(x: 0, y: 0, width: bounds.width, height: PaneHeader.height)
        if header.frame != headerFrame {
            header.frame = headerFrame
            header.needsLayout = true
        }
        header.trailingReserve = bounds.maxX - closeButtonFrame.minX + s(6)
        for constraint in belowHeaderConstraints.allObjects where constraint.constant != Self.belowHeader {
            constraint.constant = Self.belowHeader
        }
        positionCloseButton()
        if let askBar, askBar.frame != askBarFrame {
            askBar.frame = askBarFrame
            askBar.needsLayout = true
        }
        if let quickReplyBar, quickReplyBar.frame != quickReplyBarFrame {
            quickReplyBar.frame = quickReplyBarFrame
            quickReplyBar.needsLayout = true
        }
        updateOutline()
        gitStrip?.frame = NSRect(x: 0, y: bounds.height - GitStrip.height, width: bounds.width, height: GitStrip.height)
        searchLayoutChanged()
        if wantsSubscription, bounds.width > 0, bounds.height > 0 { subscribe() }
        sendViewportIfNeeded()
    }

    private func sendViewportIfNeeded() {
        guard subscribed, bounds.width > 0, bounds.height > 0 else { return }
        let viewport = fittedSize()
        guard viewport != sentViewport else { return }
        sentViewport = viewport
        if UserDefaults.standard.bool(forKey: "LogModel") { log("pane \(paneID) viewport \(viewport.cols)x\(viewport.rows)") }
        let id = paneID
        Task { [backend] in try? await backend.setViewport(id, viewport) }
    }

    /// Unfocused split chrome opacity (subtle split contrast without hurting terminal readability).
    static let unfocusedChromeAlpha: CGFloat = 0.84

    private func updateBorder() {
        withAppearance {
            layer?.borderColor = (isFocusedPane && showsFocusRing ? Theme.accent.withAlphaComponent(0.7) : NSColor.clear).cgColor
        }
        header.alphaValue = showsFocusRing && !isFocusedPane ? Self.unfocusedChromeAlpha : 1.0
        updateOutline()
    }

    /// SwiftTerm's own selection colour, kept for the dark palette.
    private var defaultSelection: NSColor?
    /// The palette key the terminal was last given (`themeID|dark`), so unchanged paints are skipped.
    private var appliedThemeKey: String?

    /// Applies terminal preferences (line spacing, Option-as-Meta, cursor style) live to this pane.
    func applyTerminalPreferences() {
        if terminal.lineSpacing != TerminalPreferences.lineSpacing {
            terminal.lineSpacing = TerminalPreferences.lineSpacing
            needsLayout = true
        }
        terminal.optionAsMetaKey = TerminalPreferences.optionAsMeta
        applyCursorStyle()
        terminal.needsDisplay = true
    }

    private func applyCursorStyle() {
        let seq = TerminalPreferences.cursorStyle.decscusr
        terminal.withoutReplies { terminal.feed(text: seq) }
    }

    /// Gives the terminal the palette for this view's appearance & active `ClothoTheme`: its colours are
    /// fixed values, not dynamic ones, so they're set again whenever the appearance or theme changes.
    func applyTheme(force: Bool = false) {
        let appearance = effectiveAppearance
        let key = "\(Theme.activeTheme?.id.rawValue ?? "auto")|\(appearance.isDark)"
        guard force || appliedThemeKey != key else { return }
        appliedThemeKey = key
        let palette = Theme.palette(for: appearance)
        terminal.nativeBackgroundColor = NSColor(hex: palette.background)
        terminal.nativeForegroundColor = NSColor(hex: palette.foreground)
        terminal.caretColor = NSColor(hex: palette.caret)
        if let selection = palette.selection {
            terminal.selectedTextBackgroundColor = NSColor(hex: selection)
        } else if let defaultSelection {
            terminal.selectedTextBackgroundColor = defaultSelection
        }
        terminal.installColors(Theme.terminalColors(for: appearance))
        updateBorder()
        terminal.needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    // Right-clicks in the padding get the terminal's menu.
    override func menu(for event: NSEvent) -> NSMenu? { terminal.contextMenu?() }

    // Clicks in the padding focus the terminal too.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(terminal)
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        auditInput(data)
        Self.inputTap?(paneID, Data(data))
        backend.sendInput(paneID, Data(data))
    }

    /// Input with no key, mouse or paste event behind it, which should never happen during reconnect,
    /// resubscribe or snapshot apply. Focus reports when the window activates also land here.
    static var unattributedInputCount = 0
    /// Tests see every pane's input as it goes to the backend.
    static var inputTap: ((PaneID, Data) -> Void)?

    private func auditInput(_ data: ArraySlice<UInt8>) {
        if UserAction.isRecent(within: 1) { return }
        let event = NSApp.currentEvent
        Self.unattributedInputCount += 1
        let hex = data.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
        log("INPUT pane \(paneID) with no user event behind it (#\(Self.unattributedInputCount), current event \(event.map { "\($0.type.rawValue)" } ?? "none")): \(data.count) bytes \(hex)")
    }

    // The terminal follows the pane's size; its own size changes are never sent anywhere.
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    // Titles and folders come from the daemon's model.
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) { searchLayoutChanged() }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    // The daemon reports bells as events.
    func bell(source: TerminalView) {}
}
