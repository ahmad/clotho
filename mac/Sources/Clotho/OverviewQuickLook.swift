import AppKit
import ClothoKit

// Overview 2.0 Spacebar Quick Look Drawer:
// Opens on the right edge of `OverviewView` when the user presses Space on a selected agent card.
// Displays:
// - Full permission ask details (with `DecisionGuard` 0.5s settle guard on Allow / Deny / Deny with Reason…)
// - `AskUserQuestion` choice pills + inline Quick Reply input (`pane.keys`)
// - 12-line live terminal peek (`PeekLines.detailRequested`) through `DiffText.display`
// - Clickable changed files list (`git.changes`) jumping straight to `ChangesDiffView`

/// A changed file paired with its `GitChangeGroup` so clicking opens the right diff group.
struct OverviewQuickLookFile: Equatable {
    var file: GitChangedFile
    var group: GitChangeGroup
}

/// Live details supplied by `AppDelegate` for the currently Quick-Looked card.
struct OverviewQuickLookDetail {
    var card: OverviewCard
    var agent: AgentInfo?
    var canDecide: Bool
    var canReply: Bool
    var peekLines: [String]
    var changedFiles: [OverviewQuickLookFile]
}

@MainActor
final class OverviewQuickLookDrawer: NSView, NSTextFieldDelegate {
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")
    let askContainer = NSView()
    let askTitleLabel = NSTextField(wrappingLabelWithString: "")
    let askDetailScroll = NSScrollView()
    let askDetailView = NSTextView()
    let choicesStack = NSStackView()
    let reasonField = NSTextField()
    let allowButton = NSButton(title: "Allow", target: nil, action: nil)
    let denyButton = NSButton(title: "Deny", target: nil, action: nil)
    let denyReasonButton = NSButton(title: "Deny with Reason…", target: nil, action: nil)
    let replyField = NSTextField()
    let peekHeading = NSTextField(labelWithString: "TERMINAL PEEK (LIVE)")
    let peekScroll = NSScrollView()
    let peekTextView = NSTextView()
    let filesHeading = NSTextField(labelWithString: "CHANGED FILES")
    let filesStack = NSStackView()

    /// How long Allow / Deny stays locked before recovering if an RPC fails or drops.
    static var retryDelay: TimeInterval = DecisionGuard.defaultRetryDelay
    /// Shared 0.5s settle guard protecting Allow / Deny against accidental taps/keypresses.
    private(set) var decisionGuard = DecisionGuard()
    private var settleTimer: Timer?
    private var retryTimer: Timer?
    private var activeObserver: NSObjectProtocol?
    private(set) var currentDetail: OverviewQuickLookDetail?
    private(set) var showingReasonInput = false

    var onClose: (() -> Void)?
    var onOpenPane: ((PaneKey) -> Void)?
    var onDecide: ((PaneKey, String, PermissionDecision, String?) -> Void)?
    var onReply: ((PaneKey, String) -> Void)?
    var onOpenChangedFile: ((PaneKey, GitChangedFile, GitChangeGroup) -> Void)?

    static var drawerWidth: CGFloat { s(420) }

    override init(frame: NSRect) {
        let initial = (frame.width > 0 && frame.height > 0)
            ? frame
            : NSRect(x: 0, y: 0, width: Self.drawerWidth, height: 480)
        super.init(frame: initial)
        wantsLayer = true
        setAccessibilityIdentifier("OverviewQuickLook")
        setAccessibilityLabel("Quick Look")

        titleLabel.font = .systemFont(ofSize: s(13.5), weight: .semibold)
        titleLabel.textColor = Theme.foreground
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.font = .systemFont(ofSize: s(11))
        subtitleLabel.textColor = Theme.dimText
        subtitleLabel.lineBreakMode = .byTruncatingTail

        let openBtn = ClosureButton(title: "Open Pane") { [weak self] in
            guard let self, let key = currentDetail?.card.key else { return }
            onOpenPane?(key)
        }
        openBtn.bezelStyle = .rounded
        openBtn.controlSize = .small

        let closeBtn = QuietButton(symbol: "xmark", label: "Close Quick Look", pointSize: s(11)) { [weak self] in
            self?.onClose?()
        }
        closeBtn.toolTip = "Close Quick Look (Space or Esc)"

        let headerRow = NSStackView(views: [titleLabel, NSView(), openBtn, closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = s(6)

        // Ask / Permission section
        askContainer.wantsLayer = true
        askContainer.layer?.cornerRadius = s(8)
        askContainer.layer?.cornerCurve = .continuous
        askContainer.layer?.borderWidth = 1

        askTitleLabel.font = .systemFont(ofSize: s(12), weight: .semibold)
        askTitleLabel.textColor = Theme.caution
        askTitleLabel.isSelectable = true

        askDetailView.isEditable = false
        askDetailView.isSelectable = true
        askDetailView.drawsBackground = false
        askDetailView.font = AppDelegate.terminalFont(size: s(10.5))
        askDetailView.textColor = Theme.foreground
        askDetailView.textContainerInset = NSSize(width: s(4), height: s(4))
        askDetailScroll.documentView = askDetailView
        askDetailScroll.hasVerticalScroller = true
        askDetailScroll.drawsBackground = false
        askDetailScroll.borderType = .noBorder

        choicesStack.orientation = .horizontal
        choicesStack.spacing = s(6)

        allowButton.bezelStyle = .rounded
        allowButton.controlSize = .small
        allowButton.contentTintColor = Theme.success
        allowButton.target = self
        allowButton.action = #selector(allowClicked)

        denyButton.bezelStyle = .rounded
        denyButton.controlSize = .small
        denyButton.contentTintColor = Theme.danger
        denyButton.target = self
        denyButton.action = #selector(denyClicked)

        denyReasonButton.bezelStyle = .rounded
        denyReasonButton.controlSize = .small
        denyReasonButton.target = self
        denyReasonButton.action = #selector(toggleReasonClicked)

        reasonField.placeholderString = "Reason for denying… (↩ sends)"
        reasonField.font = .systemFont(ofSize: s(11.5))
        reasonField.controlSize = .small
        reasonField.delegate = self
        reasonField.isHidden = true

        let buttonsRow = NSStackView(views: [allowButton, denyButton, denyReasonButton, NSView()])
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = s(6)

        let askStack = NSStackView(views: [askTitleLabel, askDetailScroll, choicesStack, buttonsRow, reasonField])
        askStack.orientation = .vertical
        askStack.alignment = .leading
        askStack.spacing = s(6)
        askStack.edgeInsets = NSEdgeInsets(top: s(8), left: s(10), bottom: s(8), right: s(10))
        askStack.translatesAutoresizingMaskIntoConstraints = false
        askContainer.addSubview(askStack)
        NSLayoutConstraint.activate([
            askStack.topAnchor.constraint(equalTo: askContainer.topAnchor),
            askStack.bottomAnchor.constraint(equalTo: askContainer.bottomAnchor),
            askStack.leadingAnchor.constraint(equalTo: askContainer.leadingAnchor),
            askStack.trailingAnchor.constraint(equalTo: askContainer.trailingAnchor),
            askDetailScroll.widthAnchor.constraint(equalTo: askStack.widthAnchor, constant: -s(20)),
            askDetailScroll.heightAnchor.constraint(lessThanOrEqualToConstant: s(92)),
            askDetailScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: s(32)),
            buttonsRow.widthAnchor.constraint(equalTo: askStack.widthAnchor, constant: -s(20)),
            reasonField.widthAnchor.constraint(equalTo: askStack.widthAnchor, constant: -s(20)),
        ])

        // Live 12-line peek section
        peekHeading.font = .systemFont(ofSize: s(10), weight: .semibold)
        peekHeading.textColor = Theme.dimText

        peekTextView.isEditable = false
        peekTextView.isSelectable = true
        peekTextView.drawsBackground = true
        peekTextView.font = AppDelegate.terminalFont(size: s(10.5))
        peekTextView.textColor = Theme.foreground
        peekTextView.textContainerInset = NSSize(width: s(6), height: s(6))
        peekScroll.documentView = peekTextView
        peekScroll.hasVerticalScroller = true
        peekScroll.drawsBackground = false
        peekScroll.borderType = .noBorder
        peekScroll.wantsLayer = true
        peekScroll.layer?.cornerRadius = s(6)
        peekScroll.layer?.cornerCurve = .continuous
        peekScroll.layer?.borderWidth = 1

        // Changed files section
        filesHeading.font = .systemFont(ofSize: s(10), weight: .semibold)
        filesHeading.textColor = Theme.dimText
        filesStack.orientation = .vertical
        filesStack.alignment = .leading
        filesStack.spacing = s(3)

        // Inline Quick Reply bar
        replyField.placeholderString = "Quick reply to agent… (↩)"
        replyField.font = .systemFont(ofSize: s(11.5))
        replyField.delegate = self

        let sendReplyBtn = ClosureButton(title: "Send") { [weak self] in self?.submitReply() }
        sendReplyBtn.bezelStyle = .rounded
        sendReplyBtn.controlSize = .small

        let replyRow = NSStackView(views: [replyField, sendReplyBtn])
        replyRow.orientation = .horizontal
        replyRow.spacing = s(6)

        let leftRule = NSBox()
        leftRule.boxType = .custom
        leftRule.borderWidth = 0
        leftRule.fillColor = Theme.divider
        leftRule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leftRule)

        let body = NSStackView(views: [headerRow, subtitleLabel, askContainer, peekHeading, peekScroll, filesHeading, filesStack, replyRow])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = s(8)
        body.edgeInsets = NSEdgeInsets(top: s(12), left: s(14), bottom: s(12), right: s(14))
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)

        let peekMinHeight = peekScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: s(120))
        peekMinHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            leftRule.topAnchor.constraint(equalTo: topAnchor),
            leftRule.bottomAnchor.constraint(equalTo: bottomAnchor),
            leftRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftRule.widthAnchor.constraint(equalToConstant: 1),
            body.topAnchor.constraint(equalTo: topAnchor),
            body.bottomAnchor.constraint(equalTo: bottomAnchor),
            body.leadingAnchor.constraint(equalTo: leftRule.trailingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerRow.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            askContainer.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            peekScroll.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            peekMinHeight,
            filesStack.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            replyRow.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            closeBtn.widthAnchor.constraint(equalToConstant: s(20)),
            closeBtn.heightAnchor.constraint(equalToConstant: s(20)),
        ])

        applyColors()
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHidden,
                      let req = self.currentDetail?.agent?.pendingRequests.first else { return }
                let now = Date()
                self.decisionGuard.becameActive(now: now)
                self.scheduleSettleRefresh(now: now)
                self.refreshDecisionButtons(requestID: req.id, now: now)
            }
        }
    }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        settleTimer?.invalidate()
        retryTimer?.invalidate()
    }

    /// Resets transient Quick Look state on close/hide so reopening re-arms the 0.5s settle guard.
    func reset() {
        settleTimer?.invalidate()
        settleTimer = nil
        retryTimer?.invalidate()
        retryTimer = nil
        currentDetail = nil
        decisionGuard.reset()
        showingReasonInput = false
        reasonField.stringValue = ""
        reasonField.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func applyColors() {
        withAppearance {
            layer?.backgroundColor = Theme.sidebar.cgColor
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.3
            layer?.shadowRadius = 16
            layer?.shadowOffset = CGSize(width: -2, height: 0)
            askContainer.layer?.backgroundColor = Theme.caution.withAlphaComponent(0.10).cgColor
            askContainer.layer?.borderColor = Theme.caution.withAlphaComponent(0.45).cgColor
            peekTextView.backgroundColor = Theme.background
            peekScroll.layer?.borderColor = Theme.divider.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Updates Quick Look with the latest card state, permission request, 12-line peek, and changed files.
    func update(_ detail: OverviewQuickLookDetail, now: Date = Date()) {
        let prevRequestID = currentDetail?.agent?.pendingRequests.first?.id
        currentDetail = detail

        titleLabel.stringValue = detail.card.place
        subtitleLabel.stringValue = [detail.card.sub, detail.card.age.isEmpty ? nil : detail.card.age].compactMap { $0 }.joined(separator: " · ")

        let request = detail.canDecide ? detail.agent?.pendingRequests.first : nil
        if let request {
            askContainer.isHidden = false
            askTitleLabel.stringValue = "Permission requested: \(DiffText.display(request.tool))"
            let fullBody = DiffText.display(request.summary ?? request.askText)
            askDetailView.string = fullBody
            if request.id != prevRequestID {
                retryTimer?.invalidate()
                retryTimer = nil
                showingReasonInput = false
                reasonField.stringValue = ""
                reasonField.isHidden = true
                decisionGuard.show(requestID: request.id, now: now)
                scheduleSettleRefresh(now: now)
            }
            refreshDecisionButtons(requestID: request.id, now: now)

            // AskUserQuestion choice pills if present.
            for view in choicesStack.arrangedSubviews {
                choicesStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            let choices = request.choices ?? detail.agent?.choices ?? []
            choicesStack.isHidden = choices.isEmpty || !detail.canReply
            for choice in choices.prefix(4) {
                let safeChoice = DiffText.display(choice)
                let btn = ClosureButton(title: safeChoice) { [weak self] in
                    guard let self, let key = currentDetail?.card.key else { return }
                    onReply?(key, choice)
                }
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                choicesStack.addArrangedSubview(btn)
            }
        } else {
            askContainer.isHidden = true
            settleTimer?.invalidate()
            settleTimer = nil
            retryTimer?.invalidate()
            retryTimer = nil
            decisionGuard.reset()
            showingReasonInput = false
            reasonField.isHidden = true
        }

        // Live 12-line peek through DiffText.display.
        let safePeek = detail.peekLines.suffix(PeekLines.detailRequested).map(DiffText.display).joined(separator: "\n")
        peekTextView.string = safePeek.isEmpty ? "Waiting for terminal output…" : safePeek
        peekTextView.textColor = safePeek.isEmpty ? Theme.dimText : Theme.foreground

        // Changed files list.
        for view in filesStack.arrangedSubviews {
            filesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let files = detail.changedFiles
        filesHeading.isHidden = files.isEmpty
        filesStack.isHidden = files.isEmpty
        for entry in files.prefix(8) {
            let safePath = DiffText.display(entry.file.path)
            let btn = ClosureButton(title: "\(entry.file.status.letter)  \(safePath)") { [weak self] in
                guard let self, let key = currentDetail?.card.key else { return }
                onOpenChangedFile?(key, entry.file, entry.group)
            }
            btn.bezelStyle = .inline
            btn.isBordered = false
            btn.attributedTitle = NSAttributedString(string: "\(entry.file.status.letter)  \(safePath)", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: s(11), weight: .regular),
                .foregroundColor: Theme.accent,
            ])
            filesStack.addArrangedSubview(btn)
        }

        // Inline Quick Reply only when agent accepts replies.
        let canReply = detail.canReply && detail.agent?.acceptsReplies == true
        replyField.superview?.isHidden = !canReply
    }

    private func scheduleSettleRefresh(now: Date = Date()) {
        settleTimer?.invalidate()
        let delay = decisionGuard.remainingSettle(at: now)
        guard delay > 0 else { return }
        settleTimer = Timer.scheduledTimer(withTimeInterval: delay + 0.02, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let req = self.currentDetail?.agent?.pendingRequests.first else { return }
                self.refreshDecisionButtons(requestID: req.id)
            }
        }
    }

    func refreshDecisionButtons(requestID: String, now: Date = Date()) {
        let ready = decisionGuard.canDecide(requestID: requestID, at: now)
        allowButton.isEnabled = ready
        denyButton.isEnabled = ready
        denyReasonButton.isEnabled = ready
    }

    @objc private func allowClicked() {
        submitDecision(.allow, message: nil)
    }

    @objc private func denyClicked() {
        submitDecision(.deny, message: nil)
    }

    @objc private func toggleReasonClicked() {
        showingReasonInput.toggle()
        reasonField.isHidden = !showingReasonInput
        if showingReasonInput {
            window?.makeFirstResponder(reasonField)
        }
    }

    /// Runs `DecisionGuard.beginDecision` before sending Allow / Deny, and arms a `retryDelay`
    /// recovery timer so failed/dropped RPCs unlock the buttons instead of wedging in `.sending`.
    @discardableResult
    func submitDecision(_ decision: PermissionDecision, message: String?, now: Date = Date()) -> Bool {
        guard let detail = currentDetail,
              let request = detail.agent?.pendingRequests.first,
              decisionGuard.beginDecision(requestID: request.id, decision: decision, now: now) else {
            return false
        }
        refreshDecisionButtons(requestID: request.id, now: now)
        let requestID = request.id
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: Self.retryDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retryTimer = nil
                guard self.currentDetail?.agent?.pendingRequests.first?.id == requestID,
                      case .sending(let sendingID, _) = self.decisionGuard.phase, sendingID == requestID else { return }
                self.decisionGuard.reset()
                self.decisionGuard.show(requestID: requestID, now: Date(), settleDelay: 0)
                self.refreshDecisionButtons(requestID: requestID)
            }
        }
        onDecide?(detail.card.key, requestID, decision, message)
        return true
    }

    private func submitReply() {
        guard let key = currentDetail?.card.key else { return }
        let text = replyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        replyField.stringValue = ""
        onReply?(key, text)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if control === reasonField {
                let note = reasonField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = submitDecision(.deny, message: note.isEmpty ? nil : note)
                showingReasonInput = false
                reasonField.isHidden = true
                reasonField.stringValue = ""
                return true
            }
            if control === replyField {
                submitReply()
                return true
            }
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            if control === reasonField {
                showingReasonInput = false
                reasonField.isHidden = true
                return true
            }
            onClose?()
            return true
        }
        return false
    }
}
