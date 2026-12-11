import AppKit
import ClothoKit

// Menu Bar Command Center Popover: unblock `Needs you` agents (with 0.5s DecisionGuard-protected
// Allow / Deny / Deny with Reason / Quick Reply) and review or resolve `Done` turns from any Space.

@MainActor
final class TriagePopoverController: NSViewController, NSTextFieldDelegate {
    /// How long Allow / Deny stays locked before recovering if an RPC fails or drops.
    static var retryDelay: TimeInterval = DecisionGuard.defaultRetryDelay

    weak var app: AppDelegate?

    private let headerTitle = NSTextField(labelWithString: "Clotho")
    private let headerSubtitle = NSTextField(labelWithString: "All clear")
    private let pauseButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let openWindowButton = NSButton(title: "Open Window", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let stack = NSStackView()

    /// Tracks expanded cards (for multi-line commands/messages) keyed by `"machine|pane"`.
    private var expandedKeys: Set<String> = []
    /// Per-card `DecisionGuard` enforcing the 0.5 s settle window on every popover triage card.
    private(set) var guards: [String: DecisionGuard] = [:]
    private var settleTimer: Timer?
    private var retryTimers: [String: Timer] = [:]
    private var activeObserver: NSObjectProtocol?
    /// Set when `reload()` is deferred because the user is actively typing in a Deny Reason or Quick Reply field.
    private(set) var pendingReload = false
    /// Submit actions registered for active text fields so pressing Return submits cleanly.
    private var fieldSubmitHandlers: [ObjectIdentifier: () -> Void] = [:]
    private(set) var renderedNeedsYouCount = 0
    private(set) var renderedDoneCount = 0

    init(app: AppDelegate) {
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        settleTimer?.invalidate()
        retryTimers.values.forEach { $0.invalidate() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 372, height: 420))
        root.wantsLayer = true

        headerTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        headerTitle.textColor = .labelColor
        headerSubtitle.font = .systemFont(ofSize: 11)
        headerSubtitle.textColor = .secondaryLabelColor

        let titleBox = NSStackView(views: [headerTitle, headerSubtitle])
        titleBox.orientation = .vertical
        titleBox.alignment = .leading
        titleBox.spacing = 1

        pauseButton.controlSize = .small
        pauseButton.bezelStyle = .rounded
        pauseButton.setAccessibilityLabel("Pause Alerts")
        rebuildPauseMenu()

        openWindowButton.controlSize = .small
        openWindowButton.bezelStyle = .rounded
        openWindowButton.target = self
        openWindowButton.action = #selector(openMainWindow)

        let header = NSStackView(views: [titleBox, NSView(), pauseButton, openWindowButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        let divider = NSBox()
        divider.boxType = .separator

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let clipDoc = FlippedView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(stack)

        scrollView.documentView = clipDoc
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        for v in [header, divider, scrollView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            divider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            clipDoc.widthAnchor.constraint(equalTo: scrollView.widthAnchor),
            stack.topAnchor.constraint(equalTo: clipDoc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor),
        ])

        self.view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        let now = Date()
        for key in guards.keys {
            guards[key]?.becameActive(now: now)
        }
        if activeObserver == nil {
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.view.window != nil else { return }
                    let now = Date()
                    for key in self.guards.keys {
                        self.guards[key]?.becameActive(now: now)
                    }
                    self.reload()
                    self.scheduleSettleRefresh()
                }
            }
        }
        reload()
        scheduleSettleRefresh()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        settleTimer?.invalidate()
        settleTimer = nil
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
    }

    /// True while the user is actively typing in any `NSTextField` inside the popover (Deny Reason or Quick Reply).
    var isEditingTextField: Bool {
        guard let responder = view.window?.firstResponder as? NSTextView,
              let delegate = responder.delegate as? NSView else { return false }
        return delegate.isDescendant(of: stack)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard pendingReload else { return }
        pendingReload = false
        DispatchQueue.main.async { [weak self] in
            self?.reload()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if let handler = fieldSubmitHandlers[ObjectIdentifier(control)] {
                handler()
                return true
            }
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            view.window?.makeFirstResponder(nil)
            if pendingReload {
                pendingReload = false
                reload(force: true)
            }
            return true
        }
        return false
    }

    func rebuildPauseMenu() {
        pauseButton.removeAllItems()
        let pausedUntil = app?.globalAlertsPausedUntil
        let isPaused = pausedUntil.map { $0 > Date() } ?? false
        let title = isPaused ? "Paused" : "Pause"
        pauseButton.addItem(withTitle: title)
        let menu = pauseButton.menu ?? NSMenu()
        if isPaused {
            let resume = NSMenuItem(title: "Resume Alerts", action: #selector(resumeAlerts), keyEquivalent: "")
            resume.target = self
            menu.addItem(resume)
            menu.addItem(.separator())
        }
        let m15 = NSMenuItem(title: "Pause Alerts for 15 Minutes", action: #selector(pause15), keyEquivalent: "")
        m15.target = self
        menu.addItem(m15)
        let m60 = NSMenuItem(title: "Pause Alerts for 1 Hour", action: #selector(pause60), keyEquivalent: "")
        m60.target = self
        menu.addItem(m60)
    }

    func reload(force: Bool = false) {
        guard isViewLoaded else { return }
        rebuildPauseMenu()
        let entries = app?.agentEntries(monitoredOnly: false) ?? []
        let sections = AgentInbox.sections(entries)
        renderedNeedsYouCount = sections.needsYou.count
        renderedDoneCount = sections.done.count

        if sections.needsYou.isEmpty && sections.done.isEmpty {
            headerSubtitle.stringValue = sections.working.isEmpty
                ? "All agents are quiet"
                : "\(sections.working.count) working"
        } else {
            var parts: [String] = []
            if !sections.needsYou.isEmpty { parts.append("\(sections.needsYou.count) needs you") }
            if !sections.done.isEmpty { parts.append("\(sections.done.count) done") }
            if !sections.working.isEmpty { parts.append("\(sections.working.count) working") }
            headerSubtitle.stringValue = parts.joined(separator: " · ")
        }

        // Sync DecisionGuards for every active Needs You permission request.
        let now = Date()
        var activeKeys = Set<String>()
        for entry in sections.needsYou {
            let cardKey = "\(entry.machine)|\(entry.pane)"
            activeKeys.insert(cardKey)
            var guardState = guards[cardKey] ?? DecisionGuard()
            let prevRequestID = guardState.requestID
            let nextRequestID = entry.info.pendingRequests.first?.id
            if prevRequestID != nextRequestID {
                retryTimers.removeValue(forKey: cardKey)?.invalidate()
            }
            guardState.show(requestID: nextRequestID, now: now)
            guards[cardKey] = guardState
        }
        for staleKey in guards.keys where !activeKeys.contains(staleKey) {
            retryTimers.removeValue(forKey: staleKey)?.invalidate()
        }
        guards = guards.filter { activeKeys.contains($0.key) }

        // Defer destructive stack rebuild while the user is actively typing in a card's text field.
        if !force && isEditingTextField {
            pendingReload = true
            return
        }
        pendingReload = false
        fieldSubmitHandlers.removeAll()

        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        if sections.needsYou.isEmpty && sections.done.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: sections.working.isEmpty
                                    ? "No agents need your attention right now."
                                    : "\(sections.working.count) agent\(sections.working.count == 1 ? "" : "s") working quietly in the background.")
            empty.font = .systemFont(ofSize: 12)
            empty.textColor = .secondaryLabelColor
            empty.alignment = .center
            stack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
            return
        }

        if !sections.needsYou.isEmpty {
            addSectionHeader("Needs you (\(sections.needsYou.count))")
            for entry in sections.needsYou {
                let card = makeNeedsYouCard(entry)
                stack.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
            }
        }

        if !sections.done.isEmpty {
            addSectionHeader("Done (\(sections.done.count))")
            for entry in sections.done {
                let card = makeDoneCard(entry)
                stack.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
            }
        }

        if guards.values.contains(where: { $0.isSettling(at: now) }) {
            scheduleSettleRefresh()
        }
    }

    private func scheduleSettleRefresh() {
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(withTimeInterval: DecisionGuard.defaultSettleDelay + 0.05, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    private func addSectionHeader(_ title: String) {
        let label = NSTextField(labelWithString: title.uppercased())
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .secondaryLabelColor
        stack.addArrangedSubview(label)
    }

    private func makeCardContainer(borderColor: NSColor) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.layer?.borderColor = borderColor.withAlphaComponent(0.35).cgColor
        card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    private func makeNeedsYouCard(_ entry: AgentEntry) -> NSView {
        let cardKey = "\(entry.machine)|\(entry.pane)"
        let expanded = expandedKeys.contains(cardKey)
        let card = makeCardContainer(borderColor: entry.info.state == .error ? Theme.danger : Theme.caution)

        let placeText = DiffText.display(entry.place.isEmpty ? (entry.paneTitle ?? entry.info.kindName) : entry.place)
        let machineText = DiffText.display(entry.machineName)
        let age = entry.info.since.map { RelativeTime.compact(since: $0) } ?? ""
        let headerBtn = NSButton(title: "\(placeText) · \(machineText)\(age.isEmpty ? "" : " · \(age)")", target: nil, action: nil)
        headerBtn.isBordered = false
        headerBtn.font = .systemFont(ofSize: 12, weight: .semibold)
        headerBtn.contentTintColor = .labelColor
        headerBtn.alignment = .left
        headerBtn.onClick { [weak self] in
            self?.app?.openAgent(machine: entry.machine, pane: entry.pane)
            self?.app?.menuBarController?.closePopover()
        }

        let bodyStack = NSStackView()
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 6
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        bodyStack.addArrangedSubview(headerBtn)

        let rawFullText: String
        if let req = entry.info.pendingRequests.first {
            rawFullText = req.question
        } else {
            rawFullText = entry.info.headline ?? entry.info.message ?? entry.info.state.label
        }
        let fullText = DiffText.display(rawFullText)

        let headline = NSTextField(wrappingLabelWithString: fullText)
        headline.font = entry.info.pendingRequests.isEmpty
            ? .systemFont(ofSize: 11.5)
            : .monospacedSystemFont(ofSize: 11, weight: .regular)
        headline.textColor = .labelColor
        headline.maximumNumberOfLines = expanded ? 0 : 2
        headline.lineBreakMode = .byTruncatingTail
        headline.isSelectable = true
        bodyStack.addArrangedSubview(headline)

        if fullText.count > 70 || fullText.contains("\n") {
            let expandBtn = NSButton(title: expanded ? "Show Less" : "Expand Command…", target: nil, action: nil)
            expandBtn.isBordered = false
            expandBtn.font = .systemFont(ofSize: 10.5)
            expandBtn.contentTintColor = Theme.accent
            expandBtn.onClick { [weak self] in
                guard let self else { return }
                if expandedKeys.contains(cardKey) { expandedKeys.remove(cardKey) } else { expandedKeys.insert(cardKey) }
                reload()
            }
            bodyStack.addArrangedSubview(expandBtn)
        }

        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.spacing = 6

        let store = app?.connections[entry.machine]?.store
        let canDecide = store?.features.contains(.agentDecide) == true

        if let req = entry.info.pendingRequests.first, canDecide {
            let canAct = guards[cardKey]?.canDecide(requestID: req.id) ?? false
            let allowBtn = NSButton(title: "Allow", target: nil, action: nil)
            allowBtn.bezelStyle = .rounded
            allowBtn.controlSize = .small
            allowBtn.isEnabled = canAct
            allowBtn.onClick { [weak self] in self?.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .allow, message: nil) }

            let denyBtn = NSButton(title: "Deny", target: nil, action: nil)
            denyBtn.bezelStyle = .rounded
            denyBtn.controlSize = .small
            denyBtn.isEnabled = canAct
            denyBtn.onClick { [weak self] in self?.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .deny, message: nil) }

            let reasonField = NSTextField(string: "")
            reasonField.placeholderString = "Deny reason…"
            reasonField.controlSize = .small
            reasonField.font = .systemFont(ofSize: 11)
            reasonField.delegate = self
            reasonField.isHidden = true

            let submitReason: () -> Void = { [weak self, weak reasonField] in
                guard let self, let field = reasonField else { return }
                let msg = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                self.view.window?.makeFirstResponder(nil)
                _ = self.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .deny, message: msg.isEmpty ? nil : msg)
            }
            fieldSubmitHandlers[ObjectIdentifier(reasonField)] = submitReason

            let reasonBtn = NSButton(title: "Reason…", target: nil, action: nil)
            reasonBtn.bezelStyle = .rounded
            reasonBtn.controlSize = .small
            reasonBtn.isEnabled = canAct
            reasonBtn.onClick { [weak reasonField] in
                guard let field = reasonField else { return }
                if field.isHidden {
                    field.isHidden = false
                    field.window?.makeFirstResponder(field)
                } else {
                    submitReason()
                }
            }

            actionRow.addArrangedSubview(allowBtn)
            actionRow.addArrangedSubview(denyBtn)
            actionRow.addArrangedSubview(reasonBtn)
            bodyStack.addArrangedSubview(actionRow)
            bodyStack.addArrangedSubview(reasonField)
            reasonField.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
        } else if entry.canReply && entry.info.acceptsReplies {
            // Quick choices if present (AskUserQuestion)
            if !entry.info.pendingChoices.isEmpty {
                let choicesRow = NSStackView()
                choicesRow.orientation = .horizontal
                choicesRow.spacing = 4
                for choice in entry.info.pendingChoices.prefix(4) {
                    let chip = NSButton(title: DiffText.display(choice), target: nil, action: nil)
                    chip.bezelStyle = .rounded
                    chip.controlSize = .small
                    chip.onClick { [weak self] in
                        self?.app?.reply(machine: entry.machine, pane: entry.pane, text: choice, keys: ["enter"])
                    }
                    choicesRow.addArrangedSubview(chip)
                }
                bodyStack.addArrangedSubview(choicesRow)
            }

            let replyField = NSTextField(string: "")
            replyField.placeholderString = "Quick reply to \(entry.info.shortKindName)…"
            replyField.controlSize = .small
            replyField.font = .systemFont(ofSize: 11)
            replyField.delegate = self

            let submitReply: () -> Void = { [weak self, weak replyField] in
                guard let self, let field = replyField else { return }
                let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                field.stringValue = ""
                self.view.window?.makeFirstResponder(nil)
                self.app?.reply(machine: entry.machine, pane: entry.pane, text: text, keys: ["enter"])
                if self.pendingReload {
                    self.pendingReload = false
                    self.reload(force: true)
                }
            }
            fieldSubmitHandlers[ObjectIdentifier(replyField)] = submitReply

            let sendBtn = NSButton(title: "Reply", target: nil, action: nil)
            sendBtn.bezelStyle = .rounded
            sendBtn.controlSize = .small
            sendBtn.onClick { submitReply() }
            actionRow.addArrangedSubview(replyField)
            actionRow.addArrangedSubview(sendBtn)
            bodyStack.addArrangedSubview(actionRow)
            actionRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
        } else {
            let resolveBtn = NSButton(title: "Resolve", target: nil, action: nil)
            resolveBtn.bezelStyle = .rounded
            resolveBtn.controlSize = .small
            resolveBtn.onClick { [weak self] in self?.app?.resolveAgent(machine: entry.machine, pane: entry.pane) }
            actionRow.addArrangedSubview(resolveBtn)
            bodyStack.addArrangedSubview(actionRow)
        }

        card.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            bodyStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            bodyStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            bodyStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
        ])
        return card
    }

    private func makeDoneCard(_ entry: AgentEntry) -> NSView {
        let card = makeCardContainer(borderColor: Theme.success)
        let placeText = DiffText.display(entry.place.isEmpty ? (entry.paneTitle ?? entry.info.kindName) : entry.place)
        let paneGit = app?.connections[entry.machine].flatMap { app?.git(entry.pane, in: $0.store) }
        let delta = ChangeCountText.compact(paneGit?.changes)
        let meta = DiffText.display([entry.machineName, entry.info.shortKindName, delta].compactMap { $0 }.joined(separator: " · "))

        let titleLabel = NSTextField(labelWithString: placeText)
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail

        let subLabel = NSTextField(labelWithString: meta)
        subLabel.font = .systemFont(ofSize: 10.5)
        subLabel.textColor = .secondaryLabelColor
        subLabel.lineBreakMode = .byTruncatingTail

        let bodyStack = NSStackView(views: [titleLabel, subLabel])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 4
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        if let summary = entry.info.headline, !summary.isEmpty {
            let summaryLabel = NSTextField(wrappingLabelWithString: DiffText.display(summary))
            summaryLabel.font = .systemFont(ofSize: 11.5)
            summaryLabel.textColor = .secondaryLabelColor
            summaryLabel.maximumNumberOfLines = 2
            summaryLabel.lineBreakMode = .byTruncatingTail
            bodyStack.addArrangedSubview(summaryLabel)
        }

        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.spacing = 6

        let reviewBtn = NSButton(title: "Review Diff", target: nil, action: nil)
        reviewBtn.bezelStyle = .rounded
        reviewBtn.controlSize = .small
        reviewBtn.onClick { [weak self] in
            self?.app?.openAgent(machine: entry.machine, pane: entry.pane)
            self?.app?.showInspector(.changes, takeKeyboard: false)
            self?.app?.menuBarController?.closePopover()
        }

        let resolveBtn = NSButton(title: "Resolve", target: nil, action: nil)
        resolveBtn.bezelStyle = .rounded
        resolveBtn.controlSize = .small
        resolveBtn.onClick { [weak self] in self?.app?.resolveAgent(machine: entry.machine, pane: entry.pane) }

        actions.addArrangedSubview(reviewBtn)
        actions.addArrangedSubview(resolveBtn)
        bodyStack.addArrangedSubview(actions)

        card.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            bodyStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            bodyStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            bodyStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
        ])
        return card
    }

    /// Optional decision callback override (tests inspect decisions without a live backend).
    var onDecide: ((MachineKey, PaneID, String, PermissionDecision, String?) -> Void)?

    @discardableResult
    func performDecision(cardKey: String, entry: AgentEntry, request: PermissionRequest,
                         decision: PermissionDecision, message: String?, now: Date = Date()) -> Bool {
        var guardState = guards[cardKey] ?? DecisionGuard()
        guard guardState.beginDecision(requestID: request.id, decision: decision, now: now) else { return false }
        guards[cardKey] = guardState
        let requestID = request.id
        retryTimers[cardKey]?.invalidate()
        retryTimers[cardKey] = Timer.scheduledTimer(withTimeInterval: Self.retryDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retryTimers.removeValue(forKey: cardKey)
                guard var g = self.guards[cardKey],
                      case .sending(let sendingID, _) = g.phase, sendingID == requestID else { return }
                g.reset()
                g.show(requestID: requestID, now: Date(), settleDelay: 0)
                self.guards[cardKey] = g
                self.reload()
            }
        }
        if let onDecide {
            onDecide(entry.machine, entry.pane, requestID, decision, message)
        } else {
            app?.decide(machine: entry.machine, pane: entry.pane, request: requestID, decision, message: message)
        }
        reload(force: true)
        return true
    }

    /// Arms a card's `DecisionGuard` at an explicit timestamp (tests).
    func armGuard(cardKey: String, requestID: String?, now: Date) {
        var guardState = guards[cardKey] ?? DecisionGuard()
        guardState.show(requestID: requestID, now: now)
        guards[cardKey] = guardState
    }

    @objc private func pause15() {
        app?.pauseAllAlerts(minutes: 15)
        reload()
    }

    @objc private func pause60() {
        app?.pauseAllAlerts(minutes: 60)
        reload()
    }

    @objc private func resumeAlerts() {
        app?.resumeAllAlerts()
        reload()
    }

    @objc private func openMainWindow() {
        app?.menuBarController?.closePopover()
        app?.bringMainWindowForward()
    }
}

/// Lightweight closure action support for popover buttons.
private final class ButtonClosureBox: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke() { handler() }
}

private var buttonClosureKey: UInt8 = 0

extension NSButton {
    func onClick(_ handler: @escaping () -> Void) {
        let box = ButtonClosureBox(handler)
        objc_setAssociatedObject(self, &buttonClosureKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        target = box
        action = #selector(ButtonClosureBox.invoke)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
