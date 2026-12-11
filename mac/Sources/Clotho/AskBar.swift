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
    /// Opens an expandable popover showing the full multi-line command / tool input (`Space` / `⌥↓` / click).
    let inspectButton = NSButton(title: "", target: nil, action: nil)
    private(set) var detailPopover: NSPopover?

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

        inspectButton.isBordered = false
        inspectButton.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: "Inspect full command")?
            .withSymbolConfiguration(.init(pointSize: s(10), weight: .medium))
        inspectButton.contentTintColor = Theme.secondaryText
        inspectButton.toolTip = "Inspect full command (⌥↓)"
        inspectButton.refusesFirstResponder = true
        inspectButton.target = self
        inspectButton.action = #selector(toggleInspectPopover)

        reasonField.controlSize = .small
        reasonField.placeholderString = "Reason for denying (Return to send, Esc to cancel)…"
        reasonField.delegate = self
        reasonField.isHidden = true
        reasonSubmit.isHidden = true
        reasonCancel.isHidden = true

        for view in [inspectButton, label, more, denyWithReason, deny, allow, reasonField, reasonSubmit, reasonCancel] as [NSView] {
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
        let safeAsk = DiffText.display(request.askText)
        let safeTool = DiffText.display(request.tool)
        label.stringValue = safeAsk
        label.toolTip = safeAsk
        label.setAccessibilityLabel(safeAsk)
        more.stringValue = count > 0 ? "+\(count) more" : ""
        allow.setAccessibilityLabel(safeAsk)
        deny.setAccessibilityLabel("Deny \(safeTool)")
        denyWithReason.setAccessibilityLabel("Deny \(safeTool) with reason")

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
            let safeTitle = DiffText.display(title)
            let btn = NSButton(title: safeTitle, target: self, action: #selector(choiceTapped(_:)))
            btn.tag = index
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            btn.refusesFirstResponder = true
            btn.toolTip = "Send “\(safeTitle)”"
            addSubview(btn)
            choiceButtons.append(btn)
        }
        onLayoutChange?()
    }

    @objc private func choiceTapped(_ sender: NSButton) {
        guard isEnabled, choices.indices.contains(sender.tag) else { return }
        onChoose?(choices[sender.tag])
    }

    private func scheduleSettleCheck(generation: UInt, delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, settleGeneration == generation else { return }
            let remaining = decisionGuard.remainingSettle(at: Date())
            if remaining > 0 {
                scheduleSettleCheck(generation: generation, delay: remaining + 0.005)
                return
            }
            updateEnabled()
        }
    }

    /// Arms `DecisionGuard`'s settle delay for `requestID`.
    private func armSettle(for requestID: String) {
        settleGeneration &+= 1
        let generation = settleGeneration
        decisionGuard.reset()
        decisionGuard.show(requestID: requestID, now: Date(), settleDelay: Self.settleDelay)
        if Self.settleDelay > 0 {
            scheduleSettleCheck(generation: generation, delay: Self.settleDelay + 0.005)
        }
        updateEnabled()
    }

    var isEnabled: Bool { allow.isEnabled && decisionGuard.canDecide(requestID: request.id, at: Date()) }

    private func updateEnabled() {
        let enabled = decisionGuard.canDecide(requestID: request.id, at: Date())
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

    @objc private func allowTapped() { detailPopover?.performClose(nil); decide(.allow) }
    @objc private func denyTapped() { detailPopover?.performClose(nil); decide(.deny) }
    @objc private func denyWithReasonTapped() { detailPopover?.performClose(nil); beginDenyWithReason() }

    /// Shows or hides an expandable detail popover displaying the full multi-line command/tool input
    /// with Copy and `DecisionGuard`-protected Allow / Deny buttons.
    @objc func toggleInspectPopover() {
        if let pop = detailPopover, pop.isShown {
            pop.performClose(nil)
            detailPopover = nil
            return
        }
        let vc = NSViewController()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 210))
        let safeTool = DiffText.display(request.tool)
        let safeBody = DiffText.display(request.summary ?? request.askText)
        let header = NSTextField(labelWithString: "Permission Request · \(safeTool)")
        header.font = .systemFont(ofSize: 12, weight: .semibold)

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        textView.string = safeBody
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 6)

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let copyBtn = NSButton(title: "Copy", target: nil, action: nil)
        copyBtn.bezelStyle = .rounded
        copyBtn.controlSize = .small
        copyBtn.onClick { [text = safeBody] in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        let popDeny = NSButton(title: "Deny", target: nil, action: nil)
        popDeny.bezelStyle = .rounded
        popDeny.controlSize = .small
        popDeny.isEnabled = isEnabled
        popDeny.onClick { [weak self] in
            self?.detailPopover?.performClose(nil)
            self?.decide(.deny)
        }

        let popAllow = NSButton(title: "Allow", target: nil, action: nil)
        popAllow.bezelStyle = .rounded
        popAllow.controlSize = .small
        popAllow.bezelColor = .controlAccentColor
        popAllow.isEnabled = isEnabled
        popAllow.onClick { [weak self] in
            self?.detailPopover?.performClose(nil)
            self?.decide(.allow)
        }

        let bar = NSStackView(views: [copyBtn, NSView(), popDeny, popAllow])
        bar.orientation = .horizontal
        bar.spacing = 6

        for v in [header, scroll, bar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -10),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
        ])
        vc.view = root
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.contentSize = root.frame.size
        detailPopover = pop
        if let window, window.isVisible {
            pop.show(relativeTo: label.bounds, of: label, preferredEdge: .minY)
        }
    }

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
        let needsInspect = (right - leading >= s(110)) && ((request.summary?.contains("\n") == true) || labelSize.width > (right - leading))
        inspectButton.isHidden = !needsInspect
        let labelLeading: CGFloat
        if needsInspect {
            let btnW = s(18)
            placeInRow(inspectButton, x: leading - s(2), yOffset: 0, height: rowHeight, size: NSSize(width: btnW, height: s(18)))
            labelLeading = leading + btnW + s(2)
        } else {
            labelLeading = leading
        }
        placeInRow(label, x: labelLeading, yOffset: 0, height: rowHeight,
                   size: NSSize(width: min(labelSize.width.rounded(.up), max(0, right - labelLeading)), height: labelSize.height))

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

    // Clicking the request label opens the expandable command inspector; other clicks stay on the bar.
    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if label.frame.contains(pt) { toggleInspectPopover() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
}

/// Non-modal inline Quick-Reply Bar docked at the bottom of a pane for freeform `asksUser` questions
/// and agent replies (retiring the window-blocking modal `NSAlert`).
final class QuickReplyBar: NSView, NSTextFieldDelegate {
    static var height: CGFloat { max(30, s(32)) }
    static var margin: CGFloat { s(8) }

    let field = NSTextField()
    let sendButton = NSButton(title: "Send", target: nil, action: nil)
    let cancelButton = NSButton(title: "", target: nil, action: nil)
    private(set) var choiceButtons: [NSButton] = []
    private(set) var choices: [String] = []

    var onSend: ((String) -> Void)?
    var onCancel: (() -> Void)?

    override var isFlipped: Bool { true }

    var preferredHeight: CGFloat {
        Self.height + (choiceButtons.isEmpty ? 0 : AskBar.extraRowHeight)
    }

    init(placeholder: String, choices: [String] = []) {
        super.init(frame: .zero)
        wantsLayer = true
        field.controlSize = .small
        field.font = .systemFont(ofSize: s(12))
        field.placeholderString = placeholder
        field.delegate = self

        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .small
        sendButton.bezelColor = .controlAccentColor
        sendButton.target = self
        sendButton.action = #selector(sendTapped)

        cancelButton.isBordered = false
        cancelButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?
            .withSymbolConfiguration(.init(pointSize: s(10), weight: .semibold))
        cancelButton.contentTintColor = Theme.dimText
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)

        for view in [field, sendButton, cancelButton] as [NSView] { addSubview(view) }
        updateChoices(choices)
    }

    required init?(coder: NSCoder) { fatalError() }

    func updateChoices(_ newChoices: [String]) {
        guard newChoices != choices else { return }
        choices = newChoices
        choiceButtons.forEach { $0.removeFromSuperview() }
        choiceButtons.removeAll()
        for (idx, title) in choices.prefix(6).enumerated() {
            let safeTitle = DiffText.display(title)
            let btn = NSButton(title: safeTitle, target: self, action: #selector(choiceTapped(_:)))
            btn.tag = idx
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            btn.toolTip = "Send “\(safeTitle)”"
            addSubview(btn)
            choiceButtons.append(btn)
        }
        needsLayout = true
    }

    @objc private func choiceTapped(_ sender: NSButton) {
        guard choices.indices.contains(sender.tag) else { return }
        onSend?(choices[sender.tag])
    }

    @objc private func sendTapped() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        field.stringValue = ""
        onSend?(text)
    }

    @objc private func cancelTapped() { onCancel?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            sendTapped()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            cancelTapped()
            return true
        }
        return false
    }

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
        let pad = s(8), gap = s(6)
        var y: CGFloat = 0
        if !choiceButtons.isEmpty {
            var cx = pad
            for btn in choiceButtons {
                let sz = btn.fittingSize
                let avail = bounds.width - pad - cx
                if avail < s(30) { btn.isHidden = true; continue }
                btn.isHidden = false
                let w = min(sz.width, avail)
                btn.frame = NSRect(x: cx, y: ((AskBar.extraRowHeight - sz.height) / 2).rounded(), width: w, height: sz.height)
                cx += w + gap
            }
            y += AskBar.extraRowHeight
        }
        let cancelSize = NSSize(width: s(20), height: s(20))
        let sendSize = sendButton.fittingSize
        let rowH = Self.height
        let cancelX = bounds.width - pad - cancelSize.width
        let sendX = cancelX - gap - sendSize.width
        cancelButton.frame = NSRect(x: cancelX, y: y + ((rowH - cancelSize.height) / 2).rounded(), width: cancelSize.width, height: cancelSize.height)
        sendButton.frame = NSRect(x: sendX, y: y + ((rowH - sendSize.height) / 2).rounded(), width: sendSize.width, height: sendSize.height)
        let fieldH = min(rowH - s(6), field.fittingSize.height)
        field.frame = NSRect(x: pad, y: y + ((rowH - fieldH) / 2).rounded(), width: max(s(40), sendX - gap - pad), height: fieldH)
    }
}

extension PaneHostView {
    func beginQuickReply() {
        let placeholder = chrome.agent.map { "Reply to \($0.shortKindName) (Return to send, Esc to close)…" }
            ?? "Send reply (Return to send, Esc to close)…"
        let choices = chrome.agent?.pendingChoices ?? []
        if let bar = quickReplyBar {
            bar.updateChoices(choices)
            window?.makeFirstResponder(bar.field)
            return
        }
        let bar = QuickReplyBar(placeholder: placeholder, choices: choices)
        bar.onSend = { [weak self] text in
            self?.onChoose?(text)
            self?.endQuickReply(restoreKeyboard: true)
        }
        bar.onCancel = { [weak self] in
            self?.endQuickReply(restoreKeyboard: true)
        }
        addSubview(bar)
        quickReplyBar = bar
        needsLayout = true
        window?.makeFirstResponder(bar.field)
    }

    func endQuickReply(restoreKeyboard: Bool) {
        guard let bar = quickReplyBar else { return }
        bar.removeFromSuperview()
        quickReplyBar = nil
        needsLayout = true
        if restoreKeyboard { onReturnKeyboard?() }
    }

    var quickReplyBarHeight: CGFloat {
        guard let bar = quickReplyBar else { return 0 }
        return bar.preferredHeight + QuickReplyBar.margin
    }

    var quickReplyBarFrame: NSRect {
        let h = quickReplyBar?.preferredHeight ?? QuickReplyBar.height
        let bottomOffset = gitStripHeight + askBarHeight
        return NSRect(x: QuickReplyBar.margin, y: bounds.height - bottomOffset - QuickReplyBar.margin - h,
                      width: max(0, bounds.width - QuickReplyBar.margin * 2), height: h)
    }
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
        if mods == [.option], event.keyCode == 125 { // ⌥↓ inspects full command
            if !event.isARepeat { bar.toggleInspectPopover() }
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
