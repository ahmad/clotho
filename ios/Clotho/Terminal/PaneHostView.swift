import ClothoKit
import SwiftTerm
import UIKit

// One pane: a SwiftTerm TerminalView fed by the backend's stream for that pane, following
// mac/Sources/Clotho/PaneView.swift.
//
// Glance-First Mode (Phase 1): opening an existing pane starts in Read/Glance Mode (`glanceMode = true`):
// - `subscribe` passes `viewport: nil`
// - `becomeFirstResponder()`, `sendViewportIfNeeded()`, and `noteFocus()` are ALL suppressed
// - Your desktop Mac PTY layout stays completely untouched during glances!
// Tapping the terminal to type (or tapping "Fit to phone") exits Glance Mode, sends `setViewport` + `focusPane`,
// and (for tap-to-type) raises the keyboard.

final class PaneTerminalView: TerminalView {
    nonisolated(unsafe) var isFeeding = false
    /// Showing a saved screen (the machine isn't live yet): nothing typed goes anywhere, and the keyboard
    /// doesn't come up. Scrolling and selecting still work.
    nonisolated(unsafe) var readOnly = false
    /// Glance Mode: scrolling, zooming, and selection work, but nothing raises the keyboard or resizes the
    /// remote PTY until the user explicitly taps to type or fits to phone.
    nonisolated(unsafe) var glanceMode = true

    static let builtInProgressBarClass = "TerminalProgressBarView"

    var builtInProgressBar: UIView? {
        subviews.first { String(describing: type(of: $0)) == Self.builtInProgressBarClass }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        dropBuiltInProgressBar()
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: KeyBar.pasteTypeIdentifiers)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        dropBuiltInProgressBar()
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: KeyBar.pasteTypeIdentifiers)
    }

    private func dropBuiltInProgressBar() {
        builtInProgressBar?.removeFromSuperview()
        progressReportTimeout = nil
    }

    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        if isFeeding || readOnly { return }
        super.send(source: source, data: data)
    }

    override var canBecomeFirstResponder: Bool { !readOnly && !glanceMode && super.canBecomeFirstResponder }

    /// The terminal took the keyboard (or was asked to again): the pane has the user's attention.
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocus?() }
        return became
    }

    /// Paste with an image and no text on the clipboard; the host uploads it and pastes its path.
    var onImagePaste: ((Data) -> Void)?
    /// Smart text paste handler (routes multi-line/>1 KiB via `pane.paste`, prompts >10 KiB, records history).
    var onTextPaste: ((String) -> Void)?
    /// Paste delivered via `UIPasteControl` `NSItemProvider`s (single clipboard read, zero permission alert).
    var onPasteItemProviders: (([NSItemProvider]) -> Void)?
    /// Called whenever SwiftTerm's native selection activates or deactivates (drives output freeze/flush).
    var onSelectionActiveChanged: ((Bool) -> Void)?
    /// Called when the user copies from SwiftTerm's native selection menu.
    var onUserCopy: (() -> Void)?

    var kittyKeyboard: Bool { !keyboardEnhancementFlags.isEmpty }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let kitty = kittyKeyboard
        var rest = Set<UIPress>()
        for press in presses {
            if let key = press.key, let bytes = EditingKeys.bytes(keyCode: key.keyCode, modifiers: key.modifierFlags, kitty: kitty) {
                send(bytes)
            } else {
                rest.insert(press)
            }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func paste(_ sender: Any?) {
        if readOnly { return }
        // Single pasteboard read (eliminates triple hasStrings/hasImages/string IPC).
        guard let payload = ImagePaste.readClipboardOnce() else { return }
        switch payload {
        case .text(let text):
            if let onTextPaste {
                onTextPaste(text)
            } else {
                pasteText(text)
            }
        case .imageData(let data):
            onImagePaste?(data)
        }
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if readOnly { return }
        onPasteItemProviders?(itemProviders)
    }

    override func copy(_ sender: Any?) {
        super.copy(sender)
        onSelectionActiveChanged?(false)
        onUserCopy?()
    }

    override func selectAll(_ sender: Any?) {
        super.selectAll(sender)
        onSelectionActiveChanged?(hasActiveSelection)
    }

    nonisolated override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.onSelectionActiveChanged?(self.hasActiveSelection)
        }
    }

    func feedFromBackend(_ bytes: Data) {
        isFeeding = true
        bytes.withUnsafeBytes { raw in feed(byteArray: ArraySlice(raw.bindMemory(to: UInt8.self))) }
        isFeeding = false
    }

    func resizeFromBackend(cols: Int, rows: Int) {
        isFeeding = true
        resize(cols: cols, rows: rows)
        isFeeding = false
    }
}

final class PaneHostView: UIView, PaneDataSink, TerminalViewDelegate {
    static let padding: CGFloat = 4

    let paneID: PaneID
    let terminal: PaneTerminalView
    private let store: ModelStore
    private var backend: SessionBackend { store.backend }
    let keyBar: KeyBar

    /// The seq this view's terminal has applied up to; nil until the first snapshot.
    private(set) var haveSeq: UInt64?
    /// The PTY size, which the terminal always matches.
    private(set) var paneSize: Size
    /// How the last subscribe resumed (live, replay or snapshot).
    private(set) var lastMode: Subscription.Mode?
    /// Read/Glance Mode: `subscribe(viewport: nil)`, no auto-keyboard, no `setViewport`, no `focusPane`.
    private(set) var glanceMode: Bool = true
    /// True when the user has scrolled up into scrollback (drives the floating "↓ Bottom" button).
    private(set) var isScrolledBack: Bool = false

    /// Display-paced 120Hz output coalescing interval (~8.33ms); flushes immediately when idle >= 8ms so
    /// interactive keystrokes incur 0ms added latency.
    static let outputCoalesceInterval: CFTimeInterval = 1.0 / 120.0
    /// Cap on output buffered while native SwiftTerm selection is active (512 KiB).
    static let maxSelectionBufferBytes = 512 * 1024

    /// Whether SwiftTerm's Metal GPU renderer is currently active on this pane.
    private(set) var isMetalActive = false
    /// Number of flushed output batches (for unit tests verifying burst coalescing & 0ms idle echo).
    private(set) var outputFlushCount = 0
    /// Deterministic test hook overriding `terminal.hasActiveSelection` for selection-freeze unit tests.
    var selectionFrozenOverride: Bool?
    /// True while incoming output is being buffered so live output doesn't clear native selection handles.
    var isOutputFrozenForSelection: Bool { selectionFrozenOverride ?? terminal.hasActiveSelection }
    /// Current number of bytes buffered while selection is active (for unit tests).
    var deferredSelectionByteCount: Int { deferredSelectionOutput.count }
    /// True if output during selection exceeded `maxSelectionBufferBytes` and requires resync on end.
    private(set) var deferredSelectionOverflowed = false

    var onModeChange: ((Subscription.Mode) -> Void)?
    var onCopy: (() -> Void)?
    var onOutput: (() -> Void)?
    var onScroll: (() -> Void)?
    var onScrolledBackChange: ((Bool) -> Void)?
    var onGlanceModeChange: ((Bool) -> Void)?
    var onPastePhoto: (() -> Void)? {
        didSet { keyBar.onPastePhoto = onPastePhoto }
    }
    var onCopyText: (() -> Void)? {
        didSet { keyBar.onCopyText = onCopyText }
    }
    var onCommandJump: ((CommandJump.Direction) -> Void)? {
        didSet { keyBar.onCommandJump = onCommandJump }
    }
    /// Called when smart text paste encounters >10 KiB (`fileOnly == false`) or >2 MiB (`fileOnly == true`).
    var onLargePastePrompt: ((String, Bool) -> Void)?
    /// Subtle HUD toast message surfaced in `PaneScreen`.
    var onToast: ((String) -> Void)?
    /// Routed smart text paste handler wired by `MachineConnection`.
    var onSmartTextPaste: ((String) -> Void)?
    var onLeave: ((PaneHostView) -> Void)?
    var onSwipeTab: ((Int) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var onTappedLeaf: (() -> Void)?

    private var pinchStartSize: CGFloat = Theme.fontSize
    /// Read-only while the machine shows its saved model.
    var readOnly = false {
        didSet {
            guard readOnly != oldValue else { return }
            terminal.readOnly = readOnly
            if readOnly {
                _ = terminal.resignFirstResponder()
            } else if window != nil && !glanceMode {
                _ = terminal.becomeFirstResponder()
            }
            setNeedsLayout()
        }
    }
    /// Where pane copies go; tests swap in their own.
    var pasteboard: PaneClipboard.Target = PaneClipboard.general
    private(set) var sentViewport: Size?
    private var focusWork: DispatchWorkItem?
    static let focusDelay: TimeInterval = 0.3
    /// Each `focusPane` sent, for tests.
    var onFocusSent: (() -> Void)?
    /// Each `subscribe` viewport sent, for tests.
    var onSubscribeViewport: ((Size?) -> Void)?
    private var subscribed = false
    private var wantsSubscription = false
    private var pending = Data()
    private var flushScheduled = false
    private var lastOutputFlushTime: CFTimeInterval = 0
    private var pendingFlushWork: DispatchWorkItem?
    private let displayLinkDriver = DisplayLinkDriver()
    private var deferredSelectionOutput = Data()
    private var deferredSelectionSnapshot: (seq: UInt64, cols: Int, rows: Int, bytes: Data)?

    init(pane: Pane, store: ModelStore) {
        paneID = pane.id
        self.store = store
        paneSize = Size(cols: pane.cols, rows: pane.rows)
        terminal = PaneTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        keyBar = KeyBar(frame: CGRect(x: 0, y: 0, width: 390, height: KeyBar.height))
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = Theme.background

        terminal.terminalDelegate = self
        terminal.font = Theme.font
        terminal.glanceMode = glanceMode
        applyPalette()
        terminal.optionAsMetaKey = true
        keyBar.terminal = terminal
        terminal.inputAccessoryView = keyBar
        terminal.resizeFromBackend(cols: pane.cols, rows: pane.rows)
        applyMetalRenderer()
        addSubview(terminal)
        terminal.addInteraction(UIPointerInteraction(delegate: self))
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: PaneHostView, _: UITraitCollection) in
            self.applyPalette()
        }
        store.register(self, for: pane.id)
        addGestures()
        terminal.onFocus = { [weak self] in self?.noteFocus() }
        terminal.onTextPaste = { [weak self] text in self?.handleSmartTextPaste(text) }
        terminal.onPasteItemProviders = { [weak self] providers in self?.handlePasteItemProviders(providers) }
        terminal.onSelectionActiveChanged = { [weak self] active in self?.handleSelectionActiveChanged(active) }
        terminal.onUserCopy = { [weak self] in self?.onCopy?() }
        keyBar.onPasteItemProviders = { [weak self] providers in self?.handlePasteItemProviders(providers) }
        keyBar.onPasteText = { [weak self] text in self?.handleSmartTextPaste(text) }
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged),
                                               name: .terminalThemeChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(metalPreferenceChanged),
                                               name: .terminalMetalPreferenceChanged, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func becameActive() {
        if window != nil && !glanceMode { noteFocus() }
    }

    @objc private func themeChanged() {
        applyPalette()
    }

    @objc private func metalPreferenceChanged() {
        applyMetalRenderer()
    }

    /// Enables or disables SwiftTerm's Metal GPU renderer based on `TerminalPreferences.useMetal`,
    /// falling back safely to CoreGraphics when Metal is unavailable (e.g. headless CI or software GPU).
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

    private func handleSmartTextPaste(_ text: String) {
        guard !readOnly, !text.isEmpty else { return }
        if let onSmartTextPaste {
            onSmartTextPaste(text)
        } else {
            terminal.pasteText(text)
        }
    }

    private func handlePasteItemProviders(_ providers: [NSItemProvider]) {
        guard !readOnly, !providers.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, let payload = await ImagePaste.loadFromItemProviders(providers) else { return }
            switch payload {
            case .text(let text):
                self.handleSmartTextPaste(text)
            case .imageData(let data):
                self.terminal.onImagePaste?(data)
            }
        }
    }

    /// Reads visible screen + scrollback lines as plain text for `CopyTextSheet`.
    func readAllBufferText() -> String {
        if !isOutputFrozenForSelection { flush() }
        return TerminalBufferExtractor.readAllText(from: terminal.swiftTermTerminal)
    }

    /// Updates selection-freeze state (used by `PaneTerminalView` callbacks and unit tests) and flushes
    /// buffered output cleanly the instant selection ends.
    func handleSelectionActiveChanged(_ active: Bool) {
        guard !active else { return }
        flushDeferredSelectionOutput()
    }

    func setSelectionFrozenForTesting(_ frozen: Bool?) {
        selectionFrozenOverride = frozen
        if frozen == false {
            flushDeferredSelectionOutput()
        }
    }

    private func appendDeferredSelection(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        if !deferredSelectionOverflowed && deferredSelectionOutput.count + bytes.count <= Self.maxSelectionBufferBytes {
            deferredSelectionOutput.append(bytes)
        } else {
            deferredSelectionOverflowed = true
            deferredSelectionOutput.removeAll(keepingCapacity: false)
        }
    }

    private func flushDeferredSelectionOutput() {
        if deferredSelectionOverflowed {
            deferredSelectionSnapshot = nil
            deferredSelectionOutput.removeAll(keepingCapacity: false)
            deferredSelectionOverflowed = false
            haveSeq = nil
            resyncAfterSelectionOverflow()
            return
        }
        if let snap = deferredSelectionSnapshot {
            deferredSelectionSnapshot = nil
            applySnapshotNow(seq: snap.seq, cols: snap.cols, rows: snap.rows, bytes: snap.bytes)
        }
        guard !deferredSelectionOutput.isEmpty else { return }
        let bytes = deferredSelectionOutput
        deferredSelectionOutput = Data()
        terminal.feedFromBackend(bytes)
        haveSeq = (haveSeq ?? 0) + UInt64(bytes.count)
        lastOutputFlushTime = CFAbsoluteTimeGetCurrent()
        outputFlushCount += 1
        onOutput?()
    }

    private func resyncAfterSelectionOverflow() {
        guard subscribed else { return }
        let id = paneID
        let viewport: Size? = (readOnly || glanceMode) ? nil : fittedSize()
        Task { [backend] in
            try? await backend.subscribe(id, haveSeq: nil, scrollback: 1000, viewport: viewport)
        }
    }

    private func applyPalette() {
        let theme = ThemeChoice.resolveTheme(for: traitCollection)
        let palette = theme.palette
        backgroundColor = UIColor(hex: palette.background)
        palette.apply(to: terminal)
        backend.setTerminalColors(theme.terminalColors)
    }

    // MARK: Glance / Interactive Mode

    /// Exits Glance Mode: allows keyboard focus and sends this phone's viewport + `focusPane` to the daemon.
    func engageInteractive(showKeyboard: Bool) {
        guard !readOnly else { return }
        let changed = glanceMode
        glanceMode = false
        terminal.glanceMode = false
        if changed { onGlanceModeChange?(false) }
        if showKeyboard {
            _ = terminal.becomeFirstResponder()
        }
        sendViewportIfNeeded()
        noteFocus()
    }

    /// Re-enters Read/Glance Mode (for example when leaving `PaneScreen`) so the next glance leaves desktop
    /// PTY dimensions untouched.
    func enterGlanceMode() {
        focusWork?.cancel()
        focusWork = nil
        let changed = !glanceMode
        glanceMode = true
        terminal.glanceMode = true
        _ = terminal.resignFirstResponder()
        if changed { onGlanceModeChange?(true) }
    }

    /// Scrolls the terminal smoothly to the newest output line and clears the floating "↓ Bottom" button.
    func scrollToBottom() {
        terminal.scroll(toPosition: 1.0)
        updateScrolledBack(false)
    }

    private func updateScrolledBack(_ value: Bool) {
        guard value != isScrolledBack else { return }
        isScrolledBack = value
        onScrolledBackChange?(value)
    }

    // MARK: Gestures

    private func addGestures() {
        // Single tap in Glance Mode engages interactive typing and brings up the keyboard.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedInGlanceMode(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = self
        addGestureRecognizer(tap)

        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            swipe.numberOfTouchesRequired = 2
            swipe.delegate = self
            addGestureRecognizer(swipe)
        }
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    @objc private func tappedInGlanceMode(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended else { return }
        onTappedLeaf?()
        guard glanceMode, !readOnly else { return }
        engageInteractive(showKeyboard: true)
    }

    @objc private func swiped(_ swipe: UISwipeGestureRecognizer) {
        UISelectionFeedbackGenerator().selectionChanged()
        onSwipeTab?(swipe.direction == .left ? 1 : -1)
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            pinchStartSize = terminal.font.pointSize
        case .changed:
            let scale = min(max(pinch.scale, Self.minFont / pinchStartSize), Self.maxFont / pinchStartSize)
            terminal.transform = CGAffineTransform(scaleX: scale, y: scale)
        case .ended:
            let size = Self.zoomedSize(from: pinchStartSize, scale: pinch.scale)
            setNeedsLayout()
            if size != pinchStartSize {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onZoom?(size)
            }
        default:
            setNeedsLayout()
        }
    }

    static let minFont: CGFloat = 7
    static let maxFont: CGFloat = 28

    static func zoomedSize(from start: CGFloat, scale: CGFloat) -> CGFloat {
        min(max((start * scale).rounded(), minFont), maxFont)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Subscription

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            subscribe()
            // Brand-new interactive panes (`glanceMode == false`) may have been installed before the SwiftUI
            // push/split transition attached the container to `window`; ensure keyboard focus lands reliably.
            if !glanceMode && !readOnly {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window != nil, !self.glanceMode, !self.readOnly else { return }
                    _ = self.terminal.becomeFirstResponder()
                }
            }
        } else {
            onLeave?(self)
            unsubscribe()
            enterGlanceMode()
        }
    }

    // MARK: Saved screens

    func showSaved(_ screen: SavedScreen) {
        guard haveSeq == nil, screen.cols > 0, screen.rows > 0 else { return }
        applySize(Size(cols: screen.cols, rows: screen.rows))
        terminal.feedFromBackend(ScreenCapture.replay(screen))
    }

    func capture() -> SavedScreen? {
        guard haveSeq != nil, let emulator = terminal.swiftTermTerminal else { return nil }
        flush()
        return ScreenCapture.capture(emulator)
    }

    func subscribe() {
        guard !subscribed else { return }
        guard bounds.width > 0, bounds.height > 0 else {
            wantsSubscription = true
            setNeedsLayout()
            return
        }
        wantsSubscription = false
        subscribed = true
        store.beginSubscription(for: paneID, by: self)
        // Read-only (saved model) and Glance Mode both subscribe with `viewport: nil` so desktop PTYs are
        // never shrunk when glancing from iPhone/iPad.
        let id = paneID, have = haveSeq, viewport: Size? = (readOnly || glanceMode) ? nil : fittedSize()
        sentViewport = viewport
        onSubscribeViewport?(viewport)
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
        cancelScheduledFlush()
        guard subscribed else { return }
        subscribed = false
        flush()
        let id = paneID
        guard store.endSubscription(for: id, by: self) else { return }
        Task { [backend] in try? await backend.unsubscribe(id) }
    }

    func detach() {
        cancelScheduledFlush()
        unsubscribe()
        store.unregister(self, for: paneID)
        removeFromSuperview()
    }

    // MARK: PaneDataSink

    func paneSubscribed(_ subscription: Subscription) {
        flush()
        log("pane \(paneID) subscribed: \(subscription.mode) at \(subscription.seq) (had \(haveSeq.map(String.init) ?? "nothing"))")
        lastMode = subscription.mode
        onModeChange?(subscription.mode)
        applySize(Size(cols: subscription.cols, rows: subscription.rows))
    }

    func paneOutput(seq: UInt64, bytes: Data) {
        if isOutputFrozenForSelection {
            if !pending.isEmpty || flushScheduled {
                cancelScheduledFlush()
                if !pending.isEmpty {
                    let drained = pending
                    pending = Data()
                    appendDeferredSelection(drained)
                }
            }
            if deferredSelectionSnapshot == nil && haveSeq == nil {
                haveSeq = seq
            }
            appendDeferredSelection(bytes)
            return
        }
        if !deferredSelectionOutput.isEmpty || deferredSelectionOverflowed || deferredSelectionSnapshot != nil {
            flushDeferredSelectionOutput()
        }
        if let have = haveSeq, seq != have + UInt64(pending.count) {
            log("pane \(paneID): output at \(seq), expected \(have + UInt64(pending.count))")
        }
        if haveSeq == nil { haveSeq = seq }
        pending.append(bytes)
        guard !flushScheduled else { return }
        flushScheduled = true
        let elapsed = CFAbsoluteTimeGetCurrent() - lastOutputFlushTime
        if elapsed >= Self.outputCoalesceInterval {
            // Idle >= ~8ms: flush immediately on the next main turn for 0ms added keystroke echo latency.
            let work = DispatchWorkItem { [weak self] in self?.flush() }
            pendingFlushWork = work
            DispatchQueue.main.async(execute: work)
        } else if window != nil {
            // Active burst on screen: pace flush cleanly at up to 120Hz via CADisplayLink.
            displayLinkDriver.scheduleNextFrame { [weak self] in
                self?.flush()
            }
        } else {
            // Active burst while offscreen / headless unit tests: pace via ~8ms timer.
            let delay = max(0.001, Self.outputCoalesceInterval - elapsed)
            let work = DispatchWorkItem { [weak self] in self?.flush() }
            pendingFlushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func paneSnapshot(seq: UInt64, cols: Int, rows: Int, bytes: Data) {
        cancelScheduledFlush()
        pending.removeAll()
        if isOutputFrozenForSelection {
            deferredSelectionOutput.removeAll(keepingCapacity: false)
            deferredSelectionOverflowed = false
            deferredSelectionSnapshot = (seq, cols, rows, bytes)
            return
        }
        applySnapshotNow(seq: seq, cols: cols, rows: rows, bytes: bytes)
    }

    private func applySnapshotNow(seq: UInt64, cols: Int, rows: Int, bytes: Data) {
        applySize(Size(cols: cols, rows: rows))
        terminal.feedFromBackend(bytes)
        haveSeq = seq
        lastOutputFlushTime = CFAbsoluteTimeGetCurrent()
        outputFlushCount += 1
        onOutput?()
    }

    func paneResized(cols: Int, rows: Int, seq: UInt64) {
        if !isOutputFrozenForSelection { flush() }
        applySize(Size(cols: cols, rows: rows))
    }

    func paneClipboard(text: String, selection: Bool) {
        copyFromPane(text, selection: selection)
    }

    func paneResync() {
        cancelScheduledFlush()
        pending.removeAll()
        deferredSelectionOutput.removeAll(keepingCapacity: false)
        deferredSelectionOverflowed = false
        deferredSelectionSnapshot = nil
    }

    func paneReset() {
        cancelScheduledFlush()
        pending.removeAll()
        deferredSelectionOutput.removeAll(keepingCapacity: false)
        deferredSelectionOverflowed = false
        deferredSelectionSnapshot = nil
        haveSeq = nil
        terminal.feedFromBackend(Data([0x1b, 0x63]))
    }

    private func cancelScheduledFlush() {
        flushScheduled = false
        pendingFlushWork?.cancel()
        pendingFlushWork = nil
        displayLinkDriver.cancel()
    }

    func flush() {
        cancelScheduledFlush()
        guard !pending.isEmpty else { return }
        if isOutputFrozenForSelection {
            let drained = pending
            pending = Data()
            appendDeferredSelection(drained)
            return
        }
        let bytes = pending
        pending = Data()
        terminal.feedFromBackend(bytes)
        haveSeq = (haveSeq ?? 0) + UInt64(bytes.count)
        lastOutputFlushTime = CFAbsoluteTimeGetCurrent()
        outputFlushCount += 1
        onOutput?()
    }

    // MARK: Size

    var cellSize: CGSize {
        let optimal = terminal.getOptimalFrameSize()
        return CGSize(width: max(1, optimal.width / CGFloat(max(1, paneSize.cols))),
                      height: max(1, optimal.height / CGFloat(max(1, paneSize.rows))))
    }

    func fittedSize() -> Size {
        let cell = cellSize
        let width = bounds.width - Self.padding * 2
        let height = bounds.height - Self.padding * 2
        return Size(cols: max(2, Int(width / cell.width)), rows: max(1, Int(height / cell.height)))
    }

    private func applySize(_ size: Size) {
        let current = terminal.terminalDimensions
        guard size != paneSize || current.cols != size.cols || current.rows != size.rows else { return }
        paneSize = size
        terminal.resizeFromBackend(cols: size.cols, rows: size.rows)
        setNeedsLayout()
    }

    func setFont(_ font: UIFont) {
        terminal.font = font
        terminal.resizeFromBackend(cols: paneSize.cols, rows: paneSize.rows)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let optimal = terminal.getOptimalFrameSize()
        let size = CGSize(width: optimal.width + 0.5, height: optimal.height + 0.5)
        let room = CGSize(width: bounds.width - Self.padding * 2, height: bounds.height - Self.padding * 2)
        let scale = min(1, room.width / max(1, size.width), room.height / max(1, size.height))
        if terminal.bounds.size != size { terminal.bounds = CGRect(origin: .zero, size: size) }
        terminal.transform = scale < 1 ? CGAffineTransform(scaleX: scale, y: scale) : .identity
        terminal.center = CGPoint(x: Self.padding + size.width * scale / 2, y: Self.padding + size.height * scale / 2)
        if wantsSubscription, bounds.width > 0, bounds.height > 0 { subscribe() }
        sendViewportIfNeeded()
    }

    private func sendViewportIfNeeded() {
        guard subscribed, !readOnly, !glanceMode, bounds.width > 0, bounds.height > 0 else { return }
        let viewport = fittedSize()
        guard viewport != sentViewport else { return }
        sentViewport = viewport
        let id = paneID
        Task { [backend] in try? await backend.setViewport(id, viewport) }
    }

    // MARK: Focus

    /// Reports viewport focus (`pane.focus`) only once the user has left Glance Mode.
    func noteFocus() {
        guard window != nil, !readOnly, !glanceMode else { return }
        focusWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.sendFocus() }
        focusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusDelay, execute: work)
    }

    private func sendFocus() {
        focusWork = nil
        guard subscribed, !readOnly, !glanceMode, window != nil, UIApplication.shared.applicationState == .active,
              bounds.width > 0, bounds.height > 0 else { return }
        let id = paneID, viewport = fittedSize(), resend = viewport != sentViewport
        sentViewport = viewport
        onFocusSent?()
        Task { [store] in
            if resend { try? await store.backend.setViewport(id, viewport) }
            do { try await store.focusPane(id) } catch { log("focus pane \(id) failed: \(error)") }
        }
    }

    // Taps in the padding exit Glance Mode and focus the terminal too.
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        onTappedLeaf?()
        if glanceMode {
            engageInteractive(showKeyboard: true)
        } else {
            _ = terminal.becomeFirstResponder()
        }
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        backend.sendInput(paneID, Data(data))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {
        onScroll?()
        let hasOverflow = terminal.contentSize.height > terminal.bounds.height + cellSize.height
        updateScrolledBack(hasOverflow && position < 0.995)
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) else { return }
        UIApplication.shared.open(url)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard store.hello?.features.contains(.paneClipboard) != true,
              let text = String(data: content, encoding: .utf8) else { return }
        copyFromPane(text, selection: false)
    }

    func copyFromPane(_ text: String, selection: Bool) {
        let foreground = UIApplication.shared.applicationState != .background
        guard PaneClipboard.copy(text, selection: selection, visible: foreground && window != nil && subscribed,
                                 to: pasteboard) else { return }
        onCopy?()
    }
}

/// Clipboard writes coming from a pane (OSC 52, docs/protocol.md "Clipboard"). Writes only.
enum PaneClipboard {
    typealias Target = (String) -> Void
    static let general: Target = { UIPasteboard.general.string = $0 }

    @discardableResult
    static func copy(_ text: String, selection: Bool, visible: Bool, to pasteboard: Target) -> Bool {
        guard !selection, visible, !text.isEmpty else { return false }
        pasteboard(text)
        return true
    }
}

enum Theme {
    static let background = UIColor { UIColor(hex: TerminalPalette.current($0).background) }
    static let foreground = UIColor { UIColor(hex: TerminalPalette.current($0).foreground) }
    static let accent = UIColor { UIColor(hex: TerminalPalette.current($0).caret) }
    static let selection = UIColor(red: 0x6c / 255, green: 0x96 / 255, blue: 0xb4 / 255, alpha: 1)

    static var fontSize: CGFloat {
        let saved = UserDefaults.standard.double(forKey: "FontSize")
        return saved > 0 ? saved : (UIDevice.current.userInterfaceIdiom == .pad ? 14 : 11)
    }

    static var font: UIFont { UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular) }
}

extension PaneHostView: UIPointerInteractionDelegate {
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        UIPointerStyle(shape: .verticalBeam(length: terminal.font.lineHeight))
    }
}

extension PaneHostView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Leak-free, single-shot 120Hz `CADisplayLink` helper that runs only during active output bursts
/// and invalidates itself immediately upon firing, cancelling, or deallocation.
private final class DisplayLinkDriver: NSObject {
    private var link: CADisplayLink?
    private var onFrame: (() -> Void)?

    func scheduleNextFrame(_ handler: @escaping () -> Void) {
        onFrame = handler
        guard link == nil else { return }
        let displayLink = CADisplayLink(target: self, selector: #selector(tick))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        displayLink.add(to: .main, forMode: .common)
        link = displayLink
    }

    func cancel() {
        link?.invalidate()
        link = nil
        onFrame = nil
    }

    @objc private func tick() {
        let callback = onFrame
        cancel()
        callback?()
    }

    deinit {
        link?.invalidate()
    }
}
