import AppKit
import ClothoKit

// A pane whose agent waits on a permission request the daemon can answer (`agent.decide`) shows the
// request in a bar at its bottom: "Allow Bash: npm test", then Reason…, Deny, and Allow. With the
// keyboard in that pane, ⌘↩ allows, ⌘. denies, and ⇧⌘. opens inline Deny with Reason…. When the
// request or agent carries structured `choices` (`AskUserQuestion`, clothod 0.1.34), clickable choice
// pills appear cleanly in a second row.
//
// Safety is backed by ClothoKit's shared `DecisionGuard` (0.5 s settle delay on new requests and on
// pane/window focus changes, plus single-flight / retry-delay locking).

final class AskBar: NSView, NSTextFieldDelegate {
    static var height: CGFloat { max(28, s(30)) }
    static var extraRowHeight: CGFloat { max(26, s(28)) }
    /// From the pane's sides, and from its bottom.
    static var margin: CGFloat { s(8) }
    /// How long the buttons stay off after a press whose request didn't leave the model (a failed decide).
    static var retryDelay: TimeInterval = DecisionGuard.defaultRetryDelay
    /// How long a request shows before it can be answered: the buttons and keys stay off that long after
    /// the bar shows a request, and the keys after they come to mean this bar.
    static var settleDelay: TimeInterval = DecisionGuard.defaultSettleDelay

    let label = NSTextField(labelWithString: "")
    /// "+1 more", when other requests wait behind this one.
    let more = NSTextField(labelWithString: "")
    /// Opens inline Deny with Reason… (`⇧⌘.`). Hidden in narrow panes where `⇧⌘.` still works.
    let denyWithReason = NSButton(title: "Reason…", target: nil, action: nil)
    let deny = NSButton(title: "Deny", target: nil, action: nil)
    let allow = NSButton(title: "Allow", target: nil, action: nil)

    /// Inline Deny-with-Reason controls (shown only when `isDenyingWithReason == true`).
    let reasonField = NSTextField()
    let reasonSubmit = NSButton(title: "Send Deny", target: nil, action: nil)
    let reasonCancel = NSButton(title: "Cancel", target: nil, action: nil)
    private(set) var isDenyingWithReason = false

    /// Clickable `AskUserQuestion` choice pills (`agent.rich`, clothod 0.1.34).
    private(set) var choices: [String] = []
    private(set) var choiceButtons: [NSButton] = []

    private(set) var request: PermissionRequest
    private(set) var decisionGuard = DecisionGuard()
    private var keyGuard = DecisionGuard()

    var onDecide: ((PermissionRequest, PermissionDecision, String?) -> Void)?
    var onChoose: ((String) -> Void)?
    var onLayoutChange: (() -> Void)?
    var onReturnKeyboard: (() -> Void)?

    /// The pane is the focused one: only there do ⌘↩, ⌘. and ⇧⌘. work, so only there is ⌘↩ shown.
    var isFocused = false {
        didSet { if isFocused != oldValue { updateAllowTitle() } }
    }

    /// The request a press answered, until it leaves the model or `retryDelay` passes.
    var sent: String? {
        if case .sending(let id, _) = decisionGuard.phase { return id }
        return nil
    }

    /// The request that just showed, until `settleDelay` passes.
    var settling: String? {
        decisionGuard.isSettling() ? decisionGuard.requestID : nil
    }

    /// Counts the settles and the presses: a timer acts only when none came after the one that set it.
    private var settleGeneration: UInt = 0
    private var sentGeneration: UInt = 0

    /// Height this bar wants right now (grows cleanly for inline Deny-with-Reason or `choices` pills).
    var preferredHeight: CGFloat {
        var total = Self.height
        if !choiceButtons.isEmpty { total += Self.extraRowHeight }
        if isDenyingWithReason { total += Self.extraRowHeight }
        return total
    }

    override var isFlipped: Bool { true }

    init(_ request: PermissionRequest, choices: [String] = []) {
        self.request = request
        super.init(frame: .zero)
        wantsLayer = true
        label.lineBreakMode = .byTruncatingTail
        label.textColor = Theme.foreground
        more.textColor = Theme.secondaryText
        more.lineBreakMode = .byClipping

        for (button, action) in [
            (denyWithReason, #selector(denyWithReasonTapped)),
            (deny, #selector(denyTapped)),
            (allow, #selector(allowTapped)),
            (reasonSubmit, #selector(submitReasonTapped)),
            (reasonCancel, #selector(cancelReasonTapped)),
        ] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.target = self
            button.action = action
            // A click on a button leaves the keyboard in the terminal (except when opening reason input).
            button.refusesFirstResponder = true
        }
        allow.bezelColor = .controlAccentColor
        denyWithReason.toolTip = "Deny with Reason… (⇧⌘.)"
        deny.toolTip = "Deny (⌘.)"
        allow.toolTip = "Allow (⌘↩)"

        reasonField.controlSize = .small
        reasonField.placeholderString = "Reason for denying (Return to send, Esc to cancel)…"
        reasonField.delegate = self
        reasonField.isHidden = true
        reasonSubmit.isHidden = true
        reasonCancel.isHidden = true

        for view in [label, more, denyWithReason, deny, allow, reasonField, reasonSubmit, reasonCancel] as [NSView] {
            addSubview(view)
        }
        applyScale()
        show(request, more: 0, choices: choices)
        armSettle(for: request.id)
        updateAllowTitle()
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        if let window, notification.object as AnyObject? === window { becameKeyTarget() }
    }

    /// ⌘↩, ⌘. and ⇧⌘. now mean this bar (its pane's terminal took the keyboard, or its window became key):
    /// re-arm the key settle window via `DecisionGuard`. Mouse buttons stay on since clicks target the bar.
    func becameKeyTarget() {
        keyGuard.show(requestID: request.id, now: Date(), settleDelay: 0)
        keyGuard.becameActive(now: Date(), settleDelay: Self.settleDelay)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Fonts at the current zoom.
    func applyScale() {
        label.font = .monospacedSystemFont(ofSize: s(11.5), weight: .regular)
        more.font = .systemFont(ofSize: s(11))
        reasonField.font = .systemFont(ofSize: s(11.5))
        needsLayout = true
    }

    /// Shows the oldest request, how many wait behind it, and any structured `choices`.
    func show(_ request: PermissionRequest, more count: Int, choices: [String] = []) {
        let requestChanged = request.id != self.request.id
        if requestChanged {
            self.request = request
            if isDenyingWithReason { endDenyWithReason(restoreKeyboard: false) }
            armSettle(for: request.id)
        }
        self.request = request
        label.stringValue = request.askText
        label.toolTip = request.askText
        label.setAccessibilityLabel(request.askText)
        more.stringValue = count > 0 ? "+\(count) more" : ""
        allow.setAccessibilityLabel(request.askText)
        deny.setAccessibilityLabel("Deny \(request.tool)")
        denyWithReason.setAccessibilityLabel("Deny \(request.tool) with reason")

        let effectiveChoices = !(request.choices ?? []).isEmpty ? (request.choices ?? []) : choices
        updateChoices(effectiveChoices)
        needsLayout = true
    }

    private func updateChoices(_ newChoices: [String]) {
        guard newChoices != choices else { return }
        choices = newChoices
        choiceButtons.forEach { $0.removeFromSuperview() }
        choiceButtons.removeAll()
        for (index, title) in choices.prefix(6).enumerated() {
            let btn = NSButton(title: title, target: self, action: #selector(choiceTapped(_:)))
            btn.tag = index
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            btn.refusesFirstResponder = true
            btn.toolTip = "Send “\(title)”"
            addSubview(btn)
            choiceButtons.append(btn)
        }
        onLayoutChange?()
    }

    @objc private func choiceTapped(_ sender: NSButton) {
        guard isEnabled, choices.indices.contains(sender.tag) else { return }
        onChoose?(choices[sender.tag])
    }

    /// Arms `DecisionGuard`'s settle delay for `requestID`.
    private func armSettle(for requestID: String) {
        settleGeneration &+= 1
        let generation = settleGeneration
        decisionGuard.reset()
        decisionGuard.show(requestID: requestID, now: Date(), settleDelay: Self.settleDelay)
        if Self.settleDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) { [weak self] in
                guard let self, settleGeneration == generation else { return }
                updateEnabled()
            }
        }
        updateEnabled()
    }

    var isEnabled: Bool { decisionGuard.canDecide(requestID: request.id, at: Date()) }

    private func updateEnabled() {
        let enabled = isEnabled
        allow.isEnabled = enabled
        deny.isEnabled = enabled
        denyWithReason.isEnabled = enabled
        reasonSubmit.isEnabled = enabled
        choiceButtons.forEach { $0.isEnabled = enabled }
    }

    /// Allow's title with room for it: with its key on the focused pane.
    private var allowTitle: String { isFocused ? "Allow ⌘↩" : "Allow" }

    private func updateAllowTitle() {
        allow.title = allowTitle
        needsLayout = true
    }

    @objc private func allowTapped() { decide(.allow) }
    @objc private func denyTapped() { decide(.deny) }
    @objc private func denyWithReasonTapped() { beginDenyWithReason() }

    @objc private func submitReasonTapped() {
        let reason = reasonField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        endDenyWithReason(restoreKeyboard: true)
        decide(.deny, message: reason.isEmpty ? nil : reason)
    }

    @objc private func cancelReasonTapped() {
        endDenyWithReason(restoreKeyboard: true)
    }

    /// Opens the inline Deny-with-Reason text field (`⇧⌘.` or "Reason…" button).
    func beginDenyWithReason(byKey: Bool = false) {
        guard isEnabled else { return }
        if byKey, !keyGuard.canDecide(requestID: request.id, at: Date()), keyGuard.requestID == request.id { return }
        guard !isDenyingWithReason else {
            window?.makeFirstResponder(reasonField)
            return
        }
        isDenyingWithReason = true
        reasonField.stringValue = ""
        reasonField.isHidden = false
        reasonSubmit.isHidden = false
        reasonCancel.isHidden = false
        onLayoutChange?()
        needsLayout = true
        window?.makeFirstResponder(reasonField)
    }

    func endDenyWithReason(restoreKeyboard: Bool) {
        guard isDenyingWithReason else { return }
        isDenyingWithReason = false
        reasonField.isHidden = true
        reasonSubmit.isHidden = true
        reasonCancel.isHidden = true
        onLayoutChange?()
        needsLayout = true
        if restoreKeyboard { onReturnKeyboard?() }
    }

    // Return submits Deny with Reason; Esc cancels.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            submitReasonTapped()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            cancelReasonTapped()
            return true
        }
        return false
    }

    /// Answers the request shown, once: guarded by `DecisionGuard` until the request leaves the model or
    /// `retryDelay` elapses. `byKey` also enforces `keyGuard`'s focus-settle window.
    func decide(_ decision: PermissionDecision, byKey: Bool = false, message: String? = nil) {
        let now = Date()
        if byKey, keyGuard.requestID == request.id, !keyGuard.canDecide(requestID: request.id, at: now) { return }
        guard decisionGuard.beginDecision(requestID: request.id, decision: decision, now: now) else { return }
        sentGeneration &+= 1
        let generation = sentGeneration
        let decidedID = request.id
        updateEnabled()
        onDecide?(request, decision, message)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, sentGeneration == generation, case .sending(let id, _) = decisionGuard.phase, id == decidedID else { return }
            decisionGuard.reset()
            decisionGuard.show(requestID: request.id, now: Date(), settleDelay: 0)
            updateEnabled()
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let appearance: ClothoPalette.Appearance = effectiveAppearance.isDark ? .dark : .light
        let background = NSColor(hex: Theme.palette(for: effectiveAppearance).background)
        let amber = NSColor(hex: AgentMark.needsYou.hex(for: appearance))
        layer?.backgroundColor = (background.blended(withFraction: AgentMark.tintAlpha(for: appearance), of: amber) ?? background).cgColor
        layer?.borderColor = amber.cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Lays out top row (label, +N more, Reason…, Deny, Allow), optional choices row, and optional
    /// inline Deny-with-Reason row.
    override func layout() {
        super.layout()
        let rowHeight = Self.height
        func placeInRow(_ view: NSView, x: CGFloat, yOffset: CGFloat, height h: CGFloat, size: NSSize) {
            let frame = NSRect(x: x, y: yOffset + ((h - size.height) / 2).rounded(), width: max(0, size.width), height: size.height)
            if view.frame != frame { view.frame = frame }
        }
        func set(_ text: String) -> CGFloat {
            if label.stringValue != text { label.stringValue = text }
            return label.textSize.width
        }
        func title(_ title: String) {
            if allow.title != title { allow.title = title }
        }
        let inset = s(6), gap = s(6), leading = s(10)
        /// What the label gets with Allow and Deny alone.
        func room() -> CGFloat { bounds.width - inset - allow.fittingSize.width - gap - deny.fittingSize.width - gap - leading }
        title(allowTitle)
        if set(request.askText) > room(), set(request.askSubject) > room() {
            title("Allow")
        }
        var right = bounds.width - inset
        for button in [allow, deny] {
            let size = button.fittingSize
            right -= size.width
            placeInRow(button, x: right, yOffset: 0, height: rowHeight, size: size)
            right -= gap
        }

        // Show inline "Reason…" button only when there's comfortable room beside the request text.
        let reasonBtnSize = denyWithReason.fittingSize
        let withReasonBtn = right - leading - reasonBtnSize.width - gap
        let showsReasonBtn = !isDenyingWithReason && withReasonBtn >= max(label.textSize.width, s(220))
        denyWithReason.isHidden = !showsReasonBtn
        if showsReasonBtn {
            right -= reasonBtnSize.width
            placeInRow(denyWithReason, x: right, yOffset: 0, height: rowHeight, size: reasonBtnSize)
            right -= gap
        }

        let moreSize = more.textSize
        let withMore = right - leading - moreSize.width - gap
        let showsMore = !more.stringValue.isEmpty && withMore >= min(label.textSize.width, s(160))
        more.isHidden = !showsMore
        if showsMore {
            right -= moreSize.width
            placeInRow(more, x: right, yOffset: 0, height: rowHeight, size: moreSize)
            right -= gap
        }
        let labelSize = label.textSize
        placeInRow(label, x: leading, yOffset: 0, height: rowHeight,
                   size: NSSize(width: min(labelSize.width.rounded(.up), right - leading), height: labelSize.height))

        var y = rowHeight
        if !choiceButtons.isEmpty {
            var cx = leading
            for btn in choiceButtons {
                let sz = btn.fittingSize
                let avail = bounds.width - inset - cx
                if avail < s(32) {
                    btn.isHidden = true
                    continue
                }
                btn.isHidden = false
                let w = min(sz.width, avail)
                placeInRow(btn, x: cx, yOffset: y, height: Self.extraRowHeight, size: NSSize(width: w, height: sz.height))
                cx += w + gap
            }
            y += Self.extraRowHeight
        }

        if isDenyingWithReason {
            var rx = bounds.width - inset
            for btn in [reasonSubmit, reasonCancel] {
                let sz = btn.fittingSize
                rx -= sz.width
                placeInRow(btn, x: rx, yOffset: y, height: Self.extraRowHeight, size: sz)
                rx -= gap
            }
            let fieldW = max(s(40), rx - leading)
            let fieldH = min(Self.extraRowHeight - s(4), reasonField.fittingSize.height)
            placeInRow(reasonField, x: leading, yOffset: y, height: Self.extraRowHeight, size: NSSize(width: fieldW, height: fieldH))
        }
    }

    // Clicks on the bar (outside its buttons/field) stay here, not the terminal under the pane.
    override func mouseDown(with event: NSEvent) {}
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
}

extension PaneHostView {
    /// Shows, updates or removes the bar for `chrome`: the oldest request the daemon can answer.
    func updateAskBar() {
        let asks = chrome.asks
        guard let first = asks.first else {
            guard let bar = askBar else { return }
            bar.removeFromSuperview()
            askBar = nil
            // The terminal gets its rows back (layout sends the viewport).
            needsLayout = true
            return
        }
        let choices = chrome.agent?.pendingChoices ?? []
        let bar = askBar ?? {
            // Every new bar starts off (`AskBar.settleDelay`): the user hasn't read its request yet.
            let bar = AskBar(first, choices: choices)
            bar.onDecide = { [weak self] request, decision, message in self?.onDecide?(request.id, decision, message) }
            bar.onChoose = { [weak self] choice in self?.onChoose?(choice) }
            bar.onLayoutChange = { [weak self] in self?.needsLayout = true }
            bar.onReturnKeyboard = { [weak self] in self?.onReturnKeyboard?() }
            addSubview(bar)
            askBar = bar
            needsLayout = true
            return bar
        }()
        let prevHeight = bar.preferredHeight
        bar.show(first, more: asks.count - 1, choices: choices)
        bar.isFocused = isFocusedPane
        if bar.preferredHeight != prevHeight { needsLayout = true }
    }

    /// Room the bar takes at the pane's bottom, with its margin.
    var askBarHeight: CGFloat {
        guard let bar = askBar else { return 0 }
        return bar.preferredHeight + AskBar.margin
    }

    /// Where the bar goes (flipped).
    var askBarFrame: NSRect {
        let h = askBar?.preferredHeight ?? AskBar.height
        return NSRect(x: AskBar.margin, y: bounds.height - gitStripHeight - AskBar.margin - h,
                      width: max(0, bounds.width - AskBar.margin * 2), height: h)
    }

    /// ⌘↩ allows, ⌘. denies, and ⇧⌘. opens inline Deny with Reason… for the request shown in the pane
    /// whose terminal has the keyboard. True when the key was handled (caller drops the event); anything
    /// else goes on untouched so ⌘. still reaches the terminal as ESC when no request shows.
    static func handleAskKey(_ event: NSEvent, firstResponder: NSResponder?) -> Bool {
        guard let terminal = firstResponder as? PaneTerminalView, let host = terminal.superview as? PaneHostView,
              let bar = host.askBar else { return false }
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if mods == [.command, .shift] {
            let isPeriod = event.keyCode == 47 || event.charactersIgnoringModifiers == "." || event.charactersIgnoringModifiers == ">"
            guard isPeriod else { return false }
            if !event.isARepeat { bar.beginDenyWithReason(byKey: true) }
            return true
        }
        guard mods == .command else { return false }
        let decision: PermissionDecision
        if [36, 76].contains(event.keyCode) {
            decision = .allow
        } else if event.charactersIgnoringModifiers == "." {
            decision = .deny
        } else {
            return false
        }
        // A held key is swallowed and never answers: its repeats can arrive after the next request has
        // taken this one's place.
        if !event.isARepeat { bar.decide(decision, byKey: true) }
        return true
    }
}

extension PermissionRequest {
    /// "Bash: npm test": the request without its "Allow ", for beside an Allow button with little room.
    var askSubject: String {
        let text = askText
        return text.hasPrefix("Allow ") ? String(text.dropFirst("Allow ".count)) : text
    }
}
