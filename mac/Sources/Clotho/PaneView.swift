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
    /// (image, >10 KiB prompt, or daemon `pane.paste`); false pastes small single-line text natively.
    var onPaste: ((PaneTerminalView) -> Bool)?
    /// Called after Smart Copy (`⌘C`), Clean Copy (`⌥⇧⌘C`), or Copy-on-Select writes to the clipboard.
    var onDidCopy: ((String) -> Void)?
    /// Called when app mouse reporting or Select Mode override state changes.
    var onMouseModeChanged: ((Bool, Bool) -> Void)?
    /// Called when the user ⌘-clicks a detected semantic URL (`http`/`https`) or `file:line(:col)` path.
    var onOpenLink: ((TerminalLinkTarget) -> Void)?

    /// Whether the program inside this pane has enabled terminal mouse reporting (`mouseMode != .off`).
    var isAppMouseModeActive: Bool {
        guard let term = swiftTermTerminal else { return false }
        return term.terminalLock.withLock { term.mouseMode != .off }
    }

    /// Temporary Select Mode override toggled from `PaneHeader`'s Mouse/Select Mode pill.
    private(set) var selectModeOverride = false
    /// Test-visible hook for inspecting clipboard writes without touching system pasteboard in unit tests.
    var writeClipboard: ((String) -> Void)?

    /// Underline overlay shown beneath a semantic link while hovering with ⌘ held.
    private let linkUnderlineLayer = CALayer()
    private(set) var hoveredLinkTarget: TerminalLinkTarget?
    private var selectionBeforeMouseDown: String?
    private var edgeScrollTimer: Timer?
    private var edgeScrollDirection: Int = 0
    private var edgeScrollLines: Int = 1

    deinit {
        edgeScrollTimer?.invalidate()
    }

    override func paste(_ sender: Any) {
        if onPaste?(self) == true { return }
        super.paste(sender)
    }

    /// Smart Copy (`⌘C`): cleans trailing spaces & rejoins soft-wraps via `TerminalCopy.smartClean`
    /// and triggers a subtle non-blocking `"Copied"` HUD toast pill over the pane.
    override func copy(_ sender: Any) {
        performCopy(stripBoxGutters: false, toast: "Copied")
    }

    /// Clean Copy (`⌥⇧⌘C`): strips TUI box gutters (`│`, `┃`, `║`, box borders) via `TerminalCopy.smartClean`
    /// and triggers a `"Copied (Clean)"` HUD toast pill over the pane.
    func cleanCopy() {
        performCopy(stripBoxGutters: true, toast: "Copied (Clean)")
    }

    @discardableResult
    func performCopy(stripBoxGutters: Bool, toast: String) -> String? {
        guard let raw = getSelection(), !raw.isEmpty else { return nil }
        let cleaned = TerminalCopy.smartClean(raw, stripBoxGutters: stripBoxGutters)
        guard !cleaned.isEmpty else { return nil }
        if let writeClipboard {
            writeClipboard(cleaned)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cleaned, forType: .string)
        }
        onDidCopy?(toast)
        return cleaned
    }

    /// Toggles temporary Select Mode (bypassing terminal mouse reporting for drag selection).
    func setSelectModeOverride(_ enabled: Bool) {
        guard selectModeOverride != enabled else { return }
        selectModeOverride = enabled
        allowMouseReporting = !enabled && !optionSelecting
        onMouseModeChanged?(isAppMouseModeActive, selectModeOverride)
    }

    func refreshMouseModeIndicator() {
        let active = isAppMouseModeActive
        if !active && selectModeOverride {
            selectModeOverride = false
            allowMouseReporting = !optionSelecting
        }
        onMouseModeChanged?(active, selectModeOverride)
    }

    /// Tests stand in for a key window, which a test's window never is: the terminal then has focus
    /// whenever it has the keyboard, so taking and losing it reports focus (mode 1004) as in the app.
    static var assumesKeyWindow = false
    private var hasKeyboard = false

    override var hasFocus: Bool {
        get { Self.assumesKeyWindow ? hasKeyboard : super.hasFocus }
        set {
            // The keyboard came here: ⌘↩ and ⌘. now mean this pane's ask bar (AskBar.swift).
            if newValue, !hasKeyboard {
                (superview as? PaneHostView)?.askBar?.becameKeyTarget()
                (superview as? PaneHostView)?.answerBar?.becameKeyTarget()
            }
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
    /// Link candidate pressed with a plain single click; fires on mouseUp if the pointer didn't drag or select text.
    private var pendingClickLink: (target: TerminalLinkTarget, location: NSPoint)?

    /// An app that takes mouse events (Claude Code, Codex, vim with mouse=a) gets clicks and drags, so
    /// a drag selects nothing. Holding a modifier still selects text here, as in other Mac terminals:
    /// Shift (SwiftTerm, as in Ghostty and kitty, unless the app captures Shift) or Option (as in iTerm2).
    override func mouseDown(with event: NSEvent) {
        // A new press means the menu's tracking already took the last menu click's release.
        swallowLeftClick = false
        pendingClickLink = nil
        if isMenuClick(event) {
            swallowLeftClick = true
            return showPaneMenu(for: event)
        }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if isCovered?() != true {
            let point = convert(event.locationInWindow, from: nil)
            if mods == .command, let link = semanticLink(at: point) {
                swallowLeftClick = true
                clearHoveredLink()
                onOpenLink?(link.match.target)
                return
            }
            if mods.isEmpty, event.clickCount == 1, let link = semanticLink(at: point) {
                if link.isExplicitHyperlink && allowMouseReporting {
                    // Explicit OSC 8 hyperlinks are never TUI controls: open immediately without forwarding to mouse reporting.
                    swallowLeftClick = true
                    clearHoveredLink()
                    onOpenLink?(link.match.target)
                    return
                }
                pendingClickLink = (link.match.target, event.locationInWindow)
            }
        }
        if event.modifierFlags.contains(.option), allowMouseReporting {
            optionSelecting = true
            allowMouseReporting = false
        }
        selectionBeforeMouseDown = getSelection()
        stopEdgeAutoScroll()
        super.mouseDown(with: event)
    }

    /// Highlights the semantic link under `windowPoint` on plain hover or ⌘-hover (never during ⌥/⌃/⇧ selection drags).
    func updateHoveredLink(for windowPoint: NSPoint, modifiers: NSEvent.ModifierFlags) {
        let mods = modifiers.intersection([.command, .option, .control, .shift])
        guard (mods.isEmpty || mods == .command), isCovered?() != true else {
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
        if let pending = pendingClickLink {
            let dx = event.locationInWindow.x - pending.location.x
            let dy = event.locationInWindow.y - pending.location.y
            if hypot(dx, dy) >= 4 { pendingClickLink = nil }
        }
        if swallowLeftClick { return }
        super.mouseDragged(with: event)
        updateEdgeAutoScroll(for: event)
    }

    override func mouseUp(with event: NSEvent) {
        stopEdgeAutoScroll()
        let pending = pendingClickLink
        pendingClickLink = nil
        if swallowLeftClick {
            swallowLeftClick = false
            return
        }
        super.mouseUp(with: event)
        if optionSelecting {
            optionSelecting = false
            allowMouseReporting = !selectModeOverride
        }
        let currentSelection = getSelection()
        if let pending, isCovered?() != true {
            let dx = event.locationInWindow.x - pending.location.x
            let dy = event.locationInWindow.y - pending.location.y
            let selectedNewText = !(currentSelection ?? "").isEmpty && currentSelection != selectionBeforeMouseDown
            if hypot(dx, dy) < 4, !selectedNewText {
                clearHoveredLink()
                onOpenLink?(pending.target)
                return
            }
        }
        if TerminalPreferences.copyOnSelect {
            if let selected = currentSelection, !selected.isEmpty, selected != selectionBeforeMouseDown {
                _ = performCopy(stripBoxGutters: false, toast: "Copied")
            }
        }
        selectionBeforeMouseDown = nil
    }

    /// Smooth drag-past-edge auto-scroll while dragging a selection above or below the pane bounds.
    private func updateEdgeAutoScroll(for event: NSEvent) {
        let selecting = !allowMouseReporting || optionSelecting || !isAppMouseModeActive
        guard selecting else {
            stopEdgeAutoScroll()
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        // `PaneTerminalView` is unflipped: y > bounds.maxY is above the top edge (scroll up into history);
        // y < bounds.minY is below the bottom edge (scroll down toward live output).
        if pt.y > bounds.maxY {
            let overshoot = pt.y - bounds.maxY
            startEdgeAutoScroll(direction: -1, lines: min(4, max(1, Int(overshoot / 18) + 1)))
        } else if pt.y < bounds.minY {
            let overshoot = bounds.minY - pt.y
            startEdgeAutoScroll(direction: 1, lines: min(4, max(1, Int(overshoot / 18) + 1)))
        } else {
            stopEdgeAutoScroll()
        }
    }

    private func startEdgeAutoScroll(direction: Int, lines: Int) {
        edgeScrollDirection = direction
        edgeScrollLines = lines
        guard edgeScrollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.edgeScrollDirection < 0 {
                    self.scrollUp(lines: self.edgeScrollLines)
                } else if self.edgeScrollDirection > 0 {
                    self.scrollDown(lines: self.edgeScrollLines)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        edgeScrollTimer = timer
    }

    private func stopEdgeAutoScroll() {
        edgeScrollTimer?.invalidate()
        edgeScrollTimer = nil
        edgeScrollDirection = 0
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
    /// The question an Antigravity agent's picker shows, with its options to press (AskBar.swift).
    var answerBar: AgentAnswerBar?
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
    /// Answers a structured `AskUserQuestion` request with `answers` via `agent.decide`.
    var onAnswer: ((String, [String: String]) -> Void)?
    /// Sends a chosen `AskUserQuestion` choice to the pane (text + Enter).
    var onChoose: ((String) -> Void)?
    /// Answers the picker question (`agent.answer`): the answer bar's options, ticked options, Write-in and
    /// Skip, for the question and, with `agent.answer.steps`, its step.
    var onAnswerQuestion: ((AgentAnswerTarget, AgentAnswer) -> Void)?
    /// Vim Keyboard Copy Mode (`⇧⌘X`), while active on this pane (`CopyMode.swift`).
    var copyMode: PaneCopyModeController?
    /// Non-blocking inline prompt for pastes > 10 KiB (`Large paste (N KB) — Paste inline | Paste as File`).
    private(set) var largePasteBar: LargePasteBar?
    /// Subtle non-blocking HUD toast pill floating over the pane (`"Copied"`, `"Pasting image…"`, etc.).
    private(set) var toastView: PaneToastView?
    private var toastHideWork: DispatchWorkItem?
    /// Most recent HUD toast message shown on this pane (test visibility).
    private(set) var lastToastMessage: String?
    /// Warm pane retention manager keeping recently hidden panes subscribed for 15s (max 6 panes).
    weak var warmRetention: WarmPaneRetention?
    /// True when SwiftTerm's Metal renderer was successfully enabled on this terminal view.
    private(set) var isMetalActive = false
    /// Whether this pane has been seeded with cached screen text before live snapshot arrives.
    private(set) var hasCachedScreenSeed = false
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
    private(set) var subscribed = false
    /// Display-paced output coalescing interval (~8ms / 120Hz); flushes immediately when idle >= 8ms so
    /// interactive typing echo incurs 0ms added latency.
    static let outputCoalesceInterval: TimeInterval = 0.008
    private var pending = Data()
    private var flushScheduled = false
    private var pendingFlushWork: DispatchWorkItem?
    private var lastOutputFlushTime: CFAbsoluteTime = 0
    /// Number of flushed output batches (test visibility for coalescing & zero-latency echo checks).
    private(set) var outputFlushCount = 0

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
        applyMetalRenderer()
        applyCursorStyle()
        terminal.enableFileDrops()
        terminal.withoutReplies { terminal.resize(cols: pane.cols, rows: pane.rows) }
        terminal.onDidCopy = { [weak self] toast in self?.showToast(toast) }
        terminal.onMouseModeChanged = { [weak self] active, selectMode in
            self?.header.updateMouseMode(active: active, selectMode: selectMode)
        }
        addSubview(terminal)
        addSubview(header)
        header.chip.onMenu = { [weak self] in self?.agentMenu?() }
        header.onShowChanges = { [weak self] in self?.onShowChanges?() }
        header.onToggleSelectMode = { [weak self] in
            guard let self else { return }
            self.terminal.setSelectModeOverride(!self.terminal.selectModeOverride)
        }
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
        answerBar?.applyScale()
        needsLayout = true
    }

    // MARK: Subscription

    // Panes subscribe while on screen; hiding a pane on a tab switch keeps it warm for 15s (up to 6
    // recent panes) via `warmRetention` so returning is an instant 0ms switch.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let key = PaneKey(machine: terminal.machine, pane: paneID)
        if window != nil {
            warmRetention?.cancel(key)
            subscribe()
            installLinkFlagsMonitor()
        } else {
            removeLinkFlagsMonitor()
            terminal.clearHoveredLink()
            if let warmRetention, subscribed {
                warmRetention.park(key) { [weak self] in
                    self?.unsubscribe()
                }
            } else {
                unsubscribe()
            }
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
        pendingFlushWork?.cancel()
        pendingFlushWork = nil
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
        let key = PaneKey(machine: terminal.machine, pane: paneID)
        warmRetention?.cancel(key)
        exitCopyMode()
        dismissLargePastePrompt()
        toastHideWork?.cancel()
        removeLinkFlagsMonitor()
        terminal.clearHoveredLink()
        unsubscribe()
        store.unregister(self, for: paneID)
        if let scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
        scaleObserver = nil
        removeFromSuperview()
    }

    /// Seeds the terminal with lightweight cached screen text on launch before SSH connects.
    /// Every line is sanitized through `DiffText.display` so cached disk text can NEVER execute raw
    /// ESC / OSC / C1 CSI escape sequences in SwiftTerm. Cleared automatically when live snapshot arrives.
    func seedCachedScreen(_ text: String) {
        guard haveSeq == nil, !hasCachedScreenSeed, !text.isEmpty else { return }
        hasCachedScreenSeed = true
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let sanitized = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { DiffText.display(String($0)) }
            .joined(separator: "\r\n")
        terminal.feedFromBackend(Data(sanitized.utf8))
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
        let elapsed = CFAbsoluteTimeGetCurrent() - lastOutputFlushTime
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pendingFlushWork = work
        if elapsed >= Self.outputCoalesceInterval {
            // Idle >= 8ms: flush immediately on the next main turn so typing echo has 0ms added latency.
            DispatchQueue.main.async(execute: work)
        } else {
            // Active output burst: pace at ~8ms (120Hz) to coalesce rapid chunks cleanly.
            DispatchQueue.main.asyncAfter(deadline: .now() + (Self.outputCoalesceInterval - elapsed), execute: work)
        }
    }

    func paneSnapshot(seq: UInt64, cols: Int, rows: Int, bytes: Data) {
        pendingFlushWork?.cancel()
        pendingFlushWork = nil
        flushScheduled = false
        pending.removeAll()
        hasCachedScreenSeed = false
        let traced = isTraced
        applySize(Size(cols: cols, rows: rows))
        defer { if traced { ClickTrace.mark("content") } }
        // The snapshot starts with a full reset, so earlier state doesn't matter.
        terminal.feedFromBackend(bytes)
        haveSeq = seq
        lastOutputFlushTime = CFAbsoluteTimeGetCurrent()
        terminal.refreshMouseModeIndicator()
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
        pendingFlushWork?.cancel()
        pendingFlushWork = nil
        flushScheduled = false
        guard !pending.isEmpty else { return }
        let bytes = pending
        pending = Data()
        lastOutputFlushTime = CFAbsoluteTimeGetCurrent()
        outputFlushCount += 1
        let traced = isTraced
        if traced {
            ClickTrace.measure("feed \(bytes.count) bytes") { terminal.feedFromBackend(bytes) }
            ClickTrace.mark("content")
        } else {
            terminal.feedFromBackend(bytes)
        }
        haveSeq = (haveSeq ?? 0) + UInt64(bytes.count)
        terminal.refreshMouseModeIndicator()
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
        let height = bounds.height - PaneHeader.height - Self.padding * 2 - (size == nil ? askBarHeight + answerBarHeight + quickReplyBarHeight + largePasteBarHeight + gitStripHeight : 0)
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
        if let answerBar, answerBar.frame != answerBarFrame {
            answerBar.frame = answerBarFrame
            answerBar.needsLayout = true
        }
        if let quickReplyBar, quickReplyBar.frame != quickReplyBarFrame {
            quickReplyBar.frame = quickReplyBarFrame
            quickReplyBar.needsLayout = true
        }
        if let largePasteBar, largePasteBar.frame != largePasteBarFrame {
            largePasteBar.frame = largePasteBarFrame
            largePasteBar.needsLayout = true
        }
        if let toastView { positionToast(toastView) }
        copyMode?.render()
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

    /// Applies terminal preferences (line spacing, Option-as-Meta, Metal GPU renderer, cursor style) live.
    func applyTerminalPreferences() {
        if terminal.lineSpacing != TerminalPreferences.lineSpacing {
            terminal.lineSpacing = TerminalPreferences.lineSpacing
            needsLayout = true
        }
        terminal.optionAsMetaKey = TerminalPreferences.optionAsMeta
        applyMetalRenderer()
        applyCursorStyle()
        terminal.needsDisplay = true
    }

    /// Enables or disables SwiftTerm's Metal GPU renderer based on `TerminalPreferences.useMetal`,
    /// falling back gracefully to CoreGraphics when Metal is unavailable (e.g. headless CI/VM).
    func applyMetalRenderer() {
        let wantMetal = TerminalPreferences.useMetal
        do {
            try terminal.setUseMetal(wantMetal)
            isMetalActive = wantMetal
        } catch {
            isMetalActive = false
            try? terminal.setUseMetal(false)
        }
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
    func scrolled(source: TerminalView, position: Double) {
        searchLayoutChanged()
        copyMode?.render()
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    // The daemon reports bells as events.
    func bell(source: TerminalView) {}

    // MARK: HUD Toast, Large Paste Bar & Vim Copy Mode

    /// Shows a subtle non-blocking capsule toast pill over the bottom-center of this pane.
    func showToast(_ text: String, duration: TimeInterval = 1.4) {
        lastToastMessage = text
        toastHideWork?.cancel()
        let toast = toastView ?? {
            let v = PaneToastView()
            addSubview(v)
            toastView = v
            return v
        }()
        toast.setText(text)
        toast.alphaValue = 1
        toast.isHidden = false
        positionToast(toast)

        let work = DispatchWorkItem { [weak self, weak toast] in
            MainActor.assumeIsolated {
                guard let toast else { return }
                let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && NSClassFromString("XCTestCase") == nil
                if animate {
                    NSAnimationContext.runAnimationGroup({ ctx in
                        ctx.duration = 0.2
                        toast.animator().alphaValue = 0
                    }, completionHandler: {
                        MainActor.assumeIsolated {
                            toast.isHidden = true
                            self?.toastHideWork = nil
                        }
                    })
                } else {
                    toast.isHidden = true
                    self?.toastHideWork = nil
                }
            }
        }
        toastHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func positionToast(_ toast: PaneToastView) {
        let size = toast.fittingSize
        let bottomOffset = gitStripHeight + askBarHeight + answerBarHeight + quickReplyBarHeight + largePasteBarHeight + s(12)
        let x = ((bounds.width - size.width) / 2).rounded()
        let y = max(PaneHeader.height + s(8), bounds.height - bottomOffset - size.height)
        toast.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    var largePasteBarHeight: CGFloat {
        guard let bar = largePasteBar else { return 0 }
        return bar.preferredHeight + AskBar.margin
    }

    var largePasteBarFrame: NSRect {
        let h = largePasteBar?.preferredHeight ?? AskBar.height
        let bottomOffset = gitStripHeight + askBarHeight + answerBarHeight + quickReplyBarHeight
        return NSRect(x: AskBar.margin, y: bounds.height - bottomOffset - AskBar.margin - h,
                      width: max(0, bounds.width - AskBar.margin * 2), height: h)
    }

    /// Shows a non-blocking inline bar offering `"Paste inline"` vs `"Paste as File"` for pastes > 10 KiB.
    func showLargePastePrompt(text: String, onInline: @escaping () -> Void, onAsFile: @escaping () -> Void) {
        dismissLargePastePrompt()
        let kb = max(1, (text.utf8.count + 512) / 1024)
        let bar = LargePasteBar(
            kb: kb,
            onInline: { [weak self] in
                self?.dismissLargePastePrompt()
                onInline()
            },
            onAsFile: { [weak self] in
                self?.dismissLargePastePrompt()
                onAsFile()
            },
            onCancel: { [weak self] in
                self?.dismissLargePastePrompt()
            }
        )
        addSubview(bar)
        largePasteBar = bar
        needsLayout = true
    }

    func dismissLargePastePrompt() {
        guard let bar = largePasteBar else { return }
        bar.removeFromSuperview()
        largePasteBar = nil
        needsLayout = true
    }

    /// Toggles Vim Keyboard Copy Mode (`⇧⌘X`) on this pane.
    func toggleCopyMode() {
        if copyMode != nil { exitCopyMode() } else { enterCopyMode() }
    }

    func enterCopyMode() {
        guard copyMode == nil else { return }
        let controller = PaneCopyModeController(host: self)
        controller.onExit = { [weak self] in self?.exitCopyMode() }
        controller.onYank = { [weak self] text in
            guard let self, !text.isEmpty else { return }
            if let writer = self.terminal.writeClipboard {
                writer(text)
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            self.showToast("Copied")
        }
        copyMode = controller
        addSubview(controller.overlay)
        addSubview(controller.badge)
        let top = controller.badge.topAnchor.constraint(equalTo: topAnchor, constant: Self.belowHeader)
        belowHeaderConstraints.add(top)
        NSLayoutConstraint.activate([
            top,
            controller.badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PaneFindBar.trailingInset),
        ])
        controller.render()
    }

    func exitCopyMode() {
        guard let controller = copyMode else { return }
        copyMode = nil
        controller.overlay.removeFromSuperview()
        controller.badge.removeFromSuperview()
    }
}

/// Subtle non-blocking capsule toast pill floating over a pane (`"Copied"`, `"Copied (Clean)"`, etc.).
final class PaneToastView: NSView {
    let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        // The Pane frames the toast by hand, and it has no size until the Pane's first layout: the far
        // edges give way then instead of being a conflict (a padded label can't fit in no room).
        let bottom = label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        let trailing = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        bottom.priority = .yieldingEdge
        trailing.priority = .yieldingEdge
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            bottom,
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            trailing,
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setText(_ text: String) {
        label.stringValue = DiffText.display(text)
    }

    func applyColors() {
        withAppearance {
            layer?.backgroundColor = Theme.raised.withAlphaComponent(0.95).cgColor
            layer?.borderColor = Theme.border.cgColor
            label.textColor = Theme.foreground
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}

/// Non-blocking inline bar offering `"Paste inline"` vs `"Paste as File"` for pastes > 10 KiB.
final class LargePasteBar: NSView {
    let label = NSTextField(labelWithString: "")
    let pasteInlineButton = NSButton(title: "Paste inline", target: nil, action: nil)
    let pasteAsFileButton = NSButton(title: "Paste as File", target: nil, action: nil)
    let cancelButton = NSButton(title: "", target: nil, action: nil)

    var preferredHeight: CGFloat { max(28, s(30)) }
    override var isFlipped: Bool { true }

    init(kb: Int, onInline: @escaping () -> Void, onAsFile: @escaping () -> Void, onCancel: @escaping () -> Void) {
        super.init(frame: .zero)
        wantsLayer = true
        label.stringValue = "Large paste (\(kb) KB)"
        label.font = .systemFont(ofSize: s(11.5), weight: .medium)
        label.textColor = Theme.foreground
        label.lineBreakMode = .byTruncatingTail

        pasteInlineButton.bezelStyle = .rounded
        pasteInlineButton.controlSize = .small
        pasteInlineButton.refusesFirstResponder = true
        pasteInlineButton.onClick(onInline)

        pasteAsFileButton.bezelStyle = .rounded
        pasteAsFileButton.controlSize = .small
        pasteAsFileButton.bezelColor = .controlAccentColor
        pasteAsFileButton.refusesFirstResponder = true
        pasteAsFileButton.onClick(onAsFile)

        cancelButton.isBordered = false
        cancelButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Cancel")?
            .withSymbolConfiguration(.init(pointSize: s(10), weight: .semibold))
        cancelButton.contentTintColor = Theme.dimText
        cancelButton.refusesFirstResponder = true
        cancelButton.onClick(onCancel)

        for v in [label, pasteInlineButton, pasteAsFileButton, cancelButton] as [NSView] {
            addSubview(v)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = Theme.sidebar.cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(0.6).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
    }

    override func layout() {
        super.layout()
        let pad = s(8), gap = s(6), h = bounds.height
        func place(_ v: NSView, x: CGFloat, size: NSSize) {
            v.frame = NSRect(x: x, y: ((h - size.height) / 2).rounded(), width: max(0, size.width), height: size.height)
        }
        var right = bounds.width - pad
        let cancelSz = NSSize(width: s(18), height: s(18))
        right -= cancelSz.width
        place(cancelButton, x: right, size: cancelSz)
        right -= gap
        let fileSz = pasteAsFileButton.fittingSize
        right -= fileSz.width
        place(pasteAsFileButton, x: right, size: fileSz)
        right -= gap
        let inlineSz = pasteInlineButton.fittingSize
        right -= inlineSz.width
        place(pasteInlineButton, x: right, size: inlineSz)
        right -= gap
        let lblSz = label.textSize
        place(label, x: pad, size: NSSize(width: min(lblSz.width, max(0, right - pad)), height: lblSz.height))
    }
}
