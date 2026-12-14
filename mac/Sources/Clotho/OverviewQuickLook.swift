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
    /// How the question the agent's picker shows may be answered (an Antigravity that asks with
    /// `ask_question`; `agent.answer`), from the app's `AgentAnswerCenter`; nil for any other agent. With
    /// whether an answer is on its way and how the last one was refused.
    var answerPolicy: AgentAnswerPolicy? = nil
    var answerSending = false
    var answerFailure: AgentAnswerFailure? = nil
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
    let structuredQuestionStack = NSStackView()
    let reasonField = NSTextField()
    let allowButton = NSButton(title: "Allow", target: nil, action: nil)
    let denyButton = NSButton(title: "Deny", target: nil, action: nil)
    let denyReasonButton = NSButton(title: "Deny with Reason…", target: nil, action: nil)
    let replyField = NSTextField()
    /// The question an Antigravity agent's picker shows: its text and the shared answer controls.
    let answerContainer = NSView()
    let answerTitleLabel = NSTextField(labelWithString: "Question")
    /// "Question 1 of 2", above the question, when the picker asks several a step at a time
    /// (`agent.answer.steps`); hidden otherwise.
    let answerPositionLabel = NSTextField(labelWithString: "")
    let answerPromptLabel = NSTextField(wrappingLabelWithString: "")
    let answerView = AgentAnswerView()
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
    /// The same 0.5 s settle for the picker question's controls, keyed by the question's id.
    private(set) var answerGuard = DecisionGuard()
    private var answerSettleTimer: Timer?
    private var retryTimer: Timer?
    private var activeObserver: NSObjectProtocol?
    private(set) var currentDetail: OverviewQuickLookDetail?
    private(set) var showingReasonInput = false
    private(set) var questionStep: Int = 0
    private(set) var questionAnswers: [String: String] = [:]
    private(set) var questionMulti: [String: Set<String>] = [:]
    private var renderedStructuredQuestions: [AskQuestion]?
    private var structuredActionButtons: [NSButton] = []
    private(set) var structuredSubmitButton: NSButton?
    private(set) var structuredOtherField: NSTextField?
    private var structuredOtherSubmit: (() -> Void)?

    var onClose: (() -> Void)?
    var onOpenPane: ((PaneKey) -> Void)?
    var onDecide: ((PaneKey, String, PermissionDecision, String?) -> Void)?
    var onAnswer: ((PaneKey, String, [String: String]) -> Void)?
    var onReply: ((PaneKey, String) -> Void)?
    /// Answers the picker question (`agent.answer`): the question, and its step with `agent.answer.steps`.
    var onAnswerQuestion: ((PaneKey, AgentAnswerTarget, AgentAnswer) -> Void)?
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

        structuredQuestionStack.orientation = .vertical
        structuredQuestionStack.alignment = .leading
        structuredQuestionStack.spacing = s(6)
        structuredQuestionStack.isHidden = true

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

        let askStack = NSStackView(views: [askTitleLabel, askDetailScroll, structuredQuestionStack, choicesStack, buttonsRow, reasonField])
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
            structuredQuestionStack.widthAnchor.constraint(equalTo: askStack.widthAnchor, constant: -s(20)),
            buttonsRow.widthAnchor.constraint(equalTo: askStack.widthAnchor, constant: -s(20)),
            reasonField.widthAnchor.constraint(equalTo: askStack.widthAnchor, constant: -s(20)),
        ])

        // Picker question section (Antigravity's `ask_question`)
        answerContainer.wantsLayer = true
        answerContainer.layer?.cornerRadius = s(8)
        answerContainer.layer?.cornerCurve = .continuous
        answerContainer.layer?.borderWidth = 1
        answerContainer.isHidden = true
        answerTitleLabel.font = .systemFont(ofSize: s(12), weight: .semibold)
        answerTitleLabel.textColor = Theme.caution
        answerPromptLabel.font = .systemFont(ofSize: s(12), weight: .medium)
        answerPromptLabel.textColor = Theme.foreground
        answerPromptLabel.isSelectable = true
        answerPositionLabel.font = .systemFont(ofSize: s(10.5), weight: .medium)
        answerPositionLabel.textColor = Theme.secondaryText
        answerPositionLabel.isHidden = true
        answerView.onAnswer = { [weak self] target, answer in self?.answerPressed(target, answer) }
        answerView.onOpenPane = { [weak self] in
            guard let self, let key = currentDetail?.card.key else { return }
            onOpenPane?(key)
        }
        answerView.onEscape = { [weak self] in
            guard let self else { return }
            window?.makeFirstResponder(superview)
        }
        let answerStack = NSStackView(views: [answerTitleLabel, answerPositionLabel, answerPromptLabel, answerView])
        answerStack.orientation = .vertical
        answerStack.alignment = .leading
        answerStack.spacing = s(6)
        answerStack.edgeInsets = NSEdgeInsets(top: s(8), left: s(10), bottom: s(8), right: s(10))
        answerStack.translatesAutoresizingMaskIntoConstraints = false
        answerContainer.addSubview(answerStack)
        NSLayoutConstraint.activate([
            answerStack.topAnchor.constraint(equalTo: answerContainer.topAnchor),
            answerStack.bottomAnchor.constraint(equalTo: answerContainer.bottomAnchor),
            answerStack.leadingAnchor.constraint(equalTo: answerContainer.leadingAnchor),
            answerStack.trailingAnchor.constraint(equalTo: answerContainer.trailingAnchor),
            answerPromptLabel.widthAnchor.constraint(equalTo: answerStack.widthAnchor, constant: -s(20)),
            answerView.widthAnchor.constraint(equalTo: answerStack.widthAnchor, constant: -s(20)),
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

        let body = NSStackView(views: [headerRow, subtitleLabel, askContainer, answerContainer, peekHeading, peekScroll, filesHeading, filesStack, replyRow])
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
            answerContainer.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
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
                guard let self, !self.isHidden else { return }
                self.answerGuard.becameActive(now: Date())
                self.refreshAnswer()
                guard let req = self.currentDetail?.agent?.pendingRequests.first else { return }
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
        answerSettleTimer?.invalidate()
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
        answerSettleTimer?.invalidate()
        answerSettleTimer = nil
        answerGuard.reset()
        answerContainer.isHidden = true
        showingReasonInput = false
        reasonField.stringValue = ""
        reasonField.isHidden = true
        questionStep = 0
        questionAnswers.removeAll()
        questionMulti.removeAll()
        renderedStructuredQuestions = nil
        structuredActionButtons.removeAll()
        structuredSubmitButton = nil
        structuredOtherField = nil
        structuredOtherSubmit = nil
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
            answerContainer.layer?.backgroundColor = Theme.caution.withAlphaComponent(0.10).cgColor
            answerContainer.layer?.borderColor = Theme.caution.withAlphaComponent(0.45).cgColor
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
        let prevPaneKey = currentDetail?.card.key
        currentDetail = detail

        titleLabel.stringValue = detail.card.place
        subtitleLabel.stringValue = [detail.card.sub, detail.card.age.isEmpty ? nil : detail.card.age].compactMap { $0 }.joined(separator: " · ")

        let request = detail.canDecide ? detail.agent?.pendingRequests.first : nil
        if let request {
            askContainer.isHidden = false
            let paneChanged = detail.card.key != prevPaneKey
            let requestChanged = request.id != prevRequestID || paneChanged
            if requestChanged {
                retryTimer?.invalidate()
                retryTimer = nil
                showingReasonInput = false
                reasonField.stringValue = ""
                reasonField.isHidden = true
                questionStep = 0
                questionAnswers.removeAll()
                questionMulti.removeAll()
                if paneChanged {
                    decisionGuard.reset()
                }
                decisionGuard.show(requestID: request.id, now: now)
                scheduleSettleRefresh(now: now)
            }

            let buttonsRow = allowButton.superview
            switch request.reqKind {
            case .question where !request.questions.isEmpty:
                askTitleLabel.stringValue = request.questions.count > 1
                    ? "Question \(questionStep + 1) of \(request.questions.count)"
                    : "Question"
                askDetailScroll.isHidden = true
                choicesStack.isHidden = true
                buttonsRow?.isHidden = true
                structuredQuestionStack.isHidden = false
                let contentChanged = renderedStructuredQuestions != request.questions
                    || structuredQuestionStack.arrangedSubviews.isEmpty
                if requestChanged || (contentChanged && !isEditingStructuredOtherField) {
                    rebuildStructuredQuestions(for: request, now: now)
                }

            case .plan:
                if let oldField = structuredOtherField { window?.endEditing(for: oldField) }
                structuredQuestionStack.isHidden = true
                renderedStructuredQuestions = nil
                structuredActionButtons.removeAll()
                structuredSubmitButton = nil
                structuredOtherField = nil
                structuredOtherSubmit = nil
                askDetailScroll.isHidden = false
                choicesStack.isHidden = true
                buttonsRow?.isHidden = false
                askTitleLabel.stringValue = "Plan ready to review"
                let fullBody = DiffText.display(request.summary ?? "Review the proposed plan before proceeding.")
                askDetailView.string = fullBody
                allowButton.title = "Approve Plan"
                denyButton.isHidden = true
                denyReasonButton.title = "Request Changes…"
                reasonField.placeholderString = "Changes requested for the plan… (↩ sends)"

            case .permission, .question:
                if let oldField = structuredOtherField { window?.endEditing(for: oldField) }
                structuredQuestionStack.isHidden = true
                renderedStructuredQuestions = nil
                structuredActionButtons.removeAll()
                structuredSubmitButton = nil
                structuredOtherField = nil
                structuredOtherSubmit = nil
                askDetailScroll.isHidden = false
                buttonsRow?.isHidden = false
                allowButton.title = "Allow"
                denyButton.isHidden = false
                denyReasonButton.title = "Deny with Reason…"
                reasonField.placeholderString = "Reason for denying… (↩ sends)"
                askTitleLabel.stringValue = DiffText.display(request.askText)
                let fullBody = DiffText.display(request.summary ?? request.askText)
                askDetailView.string = fullBody

                // Legacy AskUserQuestion flat choice pills if present.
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
            }
            refreshDecisionButtons(requestID: request.id, now: now)
        } else {
            if let oldField = structuredOtherField { window?.endEditing(for: oldField) }
            askContainer.isHidden = true
            structuredQuestionStack.isHidden = true
            renderedStructuredQuestions = nil
            structuredActionButtons.removeAll()
            structuredSubmitButton = nil
            structuredOtherField = nil
            structuredOtherSubmit = nil
            settleTimer?.invalidate()
            settleTimer = nil
            retryTimer?.invalidate()
            retryTimer = nil
            decisionGuard.reset()
            showingReasonInput = false
            reasonField.isHidden = true
        }

        // The picker question, where there is no request to decide (Antigravity has none).
        if request == nil, detail.answerPolicy != nil {
            if detail.card.key != prevPaneKey { answerGuard.reset() }
            answerGuard.show(requestID: detail.answerPolicy.flatMap { TriagePopoverController.answerGuardID($0) }, now: now)
            answerContainer.isHidden = false
        } else {
            answerGuard.reset()
            answerContainer.isHidden = true
        }
        refreshAnswer(now: now)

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

    /// Draws the picker question's controls as they are at `now`: off until the settle has passed.
    func refreshAnswer(now: Date = Date()) {
        answerSettleTimer?.invalidate()
        answerSettleTimer = nil
        guard !answerContainer.isHidden, let detail = currentDetail, let policy = detail.answerPolicy else { return }
        let prompt = DiffText.display(policy.prompt)
        if answerPromptLabel.stringValue != prompt { answerPromptLabel.stringValue = prompt }
        // A step past the questions listed has no question to show: no empty row under its position.
        answerPromptLabel.isHidden = prompt.isEmpty
        let position = policy.positionText ?? ""
        if answerPositionLabel.stringValue != position { answerPositionLabel.stringValue = position }
        answerPositionLabel.isHidden = policy.positionText == nil
        let guardID = TriagePopoverController.answerGuardID(policy)
        let ready = guardID.map { answerGuard.canDecide(requestID: $0, at: now) } ?? false
        answerView.configure(policy: policy, enabled: ready, sending: detail.answerSending, failure: detail.answerFailure,
                             style: .drawer, agentName: detail.agent?.shortKindName ?? "")
        let remaining = answerGuard.remainingSettle(at: now)
        guard remaining > 0 else { return }
        answerSettleTimer = Timer.scheduledTimer(withTimeInterval: remaining + 0.02, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAnswer() }
        }
    }

    /// One press on the picker question's controls: sent once the settle of `target` (the question, or
    /// its step) has passed, never twice.
    func answerPressed(_ target: AgentAnswerTarget, _ answer: AgentAnswer, now: Date = Date()) {
        guard let detail = currentDetail, let policy = detail.answerPolicy, policy.answerTarget == target,
              !detail.answerSending,
              answerGuard.canDecide(requestID: target.settleID, at: now) else { return }
        onAnswerQuestion?(detail.card.key, target, answer)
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

    private var isEditingStructuredOtherField: Bool {
        guard let field = structuredOtherField,
              let editor = window?.firstResponder as? NSTextView else { return false }
        return editor.delegate as AnyObject? === field
    }

    func refreshDecisionButtons(requestID: String, now: Date = Date()) {
        let ready = decisionGuard.canDecide(requestID: requestID, at: now)
        allowButton.isEnabled = ready
        denyButton.isEnabled = ready
        denyReasonButton.isEnabled = ready
        structuredActionButtons.forEach { $0.isEnabled = ready }
        let hasOtherText = !(structuredOtherField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        structuredSubmitButton?.isEnabled = ready && (!questionAnswers.isEmpty || hasOtherText)
    }

    private func rebuildStructuredQuestions(for request: PermissionRequest, now: Date) {
        if let oldField = structuredOtherField { window?.endEditing(for: oldField) }
        for view in structuredQuestionStack.arrangedSubviews {
            structuredQuestionStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        renderedStructuredQuestions = request.questions
        structuredActionButtons.removeAll()
        structuredSubmitButton = nil
        structuredOtherField = nil
        structuredOtherSubmit = nil

        guard !request.questions.isEmpty else { return }
        if questionStep >= request.questions.count { questionStep = 0 }
        let total = request.questions.count
        let q = request.questions[questionStep]
        let isMultiQuestion = total > 1
        let isLastQuestion = questionStep == total - 1
        let ready = decisionGuard.canDecide(requestID: request.id, at: now)

        let headerPrefix = q.header.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : DiffText.display($0) }
        let qText = (headerPrefix.map { "\($0): " } ?? "") + DiffText.display(q.question)
        let qLabel = NSTextField(wrappingLabelWithString: qText)
        qLabel.font = .systemFont(ofSize: s(12), weight: .medium)
        qLabel.textColor = Theme.foreground
        qLabel.isSelectable = true
        structuredQuestionStack.addArrangedSubview(qLabel)

        let selectedMulti = questionMulti[q.question] ?? []
        let singleSelected = questionAnswers[q.question]

        for option in q.options.prefix(6) {
            let safeLabel = DiffText.display(option.label)
            let optStack = NSStackView()
            optStack.orientation = .vertical
            optStack.alignment = .leading
            optStack.spacing = 1

            let btn: NSButton
            if q.multiSelect {
                btn = NSButton(checkboxWithTitle: safeLabel, target: nil, action: nil)
                btn.controlSize = .small
                btn.font = .systemFont(ofSize: s(11.5), weight: .medium)
                btn.state = selectedMulti.contains(option.label) ? .on : .off
                btn.isEnabled = ready
                btn.onClick { [weak self] in
                    guard let self else { return }
                    var set = self.questionMulti[q.question] ?? []
                    if set.contains(option.label) { set.remove(option.label) } else { set.insert(option.label) }
                    self.questionMulti[q.question] = set
                    let ordered = q.options.map(\.label).filter { set.contains($0) }
                    if ordered.isEmpty { self.questionAnswers.removeValue(forKey: q.question) }
                    else { self.questionAnswers[q.question] = ordered.joined(separator: ", ") }
                    self.rebuildStructuredQuestions(for: request, now: Date())
                }
            } else {
                btn = ClosureButton(title: safeLabel) { [weak self] in
                    guard let self else { return }
                    self.questionAnswers[q.question] = option.label
                    if total == 1 {
                        _ = self.submitAnswers(self.questionAnswers)
                    } else if self.questionStep + 1 < total {
                        self.questionStep += 1
                        self.askTitleLabel.stringValue = "Question \(self.questionStep + 1) of \(total)"
                        self.rebuildStructuredQuestions(for: request, now: Date())
                    } else {
                        let allAnswered = request.questions.allSatisfy { !(self.questionAnswers[$0.question] ?? "").isEmpty }
                        if allAnswered {
                            _ = self.submitAnswers(self.questionAnswers)
                        } else {
                            self.rebuildStructuredQuestions(for: request, now: Date())
                        }
                    }
                }
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                btn.isEnabled = ready
                if singleSelected == option.label { btn.bezelColor = .controlAccentColor }
            }
            structuredActionButtons.append(btn)
            optStack.addArrangedSubview(btn)

            if let desc = option.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                let descLabel = NSTextField(wrappingLabelWithString: DiffText.display(desc))
                descLabel.font = .systemFont(ofSize: s(10.5))
                descLabel.textColor = Theme.dimText
                optStack.addArrangedSubview(descLabel)
            }
            structuredQuestionStack.addArrangedSubview(optStack)
        }

        let otherField = NSTextField(string: "")
        otherField.placeholderString = "Other… (↩ sends)"
        otherField.controlSize = .small
        otherField.font = .systemFont(ofSize: s(11))
        otherField.delegate = self
        structuredOtherField = otherField

        let submitOther: () -> Void = { [weak self, weak otherField] in
            guard let self, let field = otherField else { return }
            let custom = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !custom.isEmpty else { return }
            if q.multiSelect, let prev = self.questionAnswers[q.question], !prev.isEmpty {
                self.questionAnswers[q.question] = "\(prev), \(custom)"
            } else {
                self.questionAnswers[q.question] = custom
            }
            field.stringValue = ""
            if self.questionStep + 1 < total {
                self.questionStep += 1
                self.askTitleLabel.stringValue = "Question \(self.questionStep + 1) of \(total)"
                self.rebuildStructuredQuestions(for: request, now: Date())
            } else {
                _ = self.submitAnswers(self.questionAnswers)
            }
        }
        structuredOtherSubmit = submitOther

        let sendOtherBtn = ClosureButton(title: (isMultiQuestion && !isLastQuestion) ? "Next" : "Send") { submitOther() }
        sendOtherBtn.bezelStyle = .rounded
        sendOtherBtn.controlSize = .small
        sendOtherBtn.isEnabled = ready
        structuredActionButtons.append(sendOtherBtn)

        let otherRow = NSStackView(views: [otherField, sendOtherBtn])
        otherRow.orientation = .horizontal
        otherRow.spacing = s(6)
        structuredQuestionStack.addArrangedSubview(otherRow)
        otherRow.widthAnchor.constraint(equalTo: structuredQuestionStack.widthAnchor).isActive = true

        if isMultiQuestion || q.multiSelect {
            let navRow = NSStackView()
            navRow.orientation = .horizontal
            navRow.spacing = s(6)
            if isMultiQuestion {
                let backBtn = ClosureButton(title: "Back") { [weak self] in
                    guard let self else { return }
                    self.questionStep = max(0, self.questionStep - 1)
                    self.askTitleLabel.stringValue = "Question \(self.questionStep + 1) of \(total)"
                    self.rebuildStructuredQuestions(for: request, now: Date())
                }
                backBtn.bezelStyle = .rounded
                backBtn.controlSize = .small
                backBtn.isEnabled = questionStep > 0
                navRow.addArrangedSubview(backBtn)

                if !isLastQuestion {
                    let nextBtn = ClosureButton(title: "Next") { [weak self] in
                        guard let self else { return }
                        self.questionStep = min(total - 1, self.questionStep + 1)
                        self.askTitleLabel.stringValue = "Question \(self.questionStep + 1) of \(total)"
                        self.rebuildStructuredQuestions(for: request, now: Date())
                    }
                    nextBtn.bezelStyle = .rounded
                    nextBtn.controlSize = .small
                    navRow.addArrangedSubview(nextBtn)
                }
            }
            let submitBtn = ClosureButton(title: "Submit") { [weak self] in
                guard let self else { return }
                var finalAnswers = self.questionAnswers
                if let custom = self.structuredOtherField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                   !custom.isEmpty {
                    if q.multiSelect, let prev = finalAnswers[q.question], !prev.isEmpty {
                        finalAnswers[q.question] = "\(prev), \(custom)"
                    } else {
                        finalAnswers[q.question] = custom
                    }
                }
                _ = self.submitAnswers(finalAnswers)
            }
            submitBtn.bezelStyle = .rounded
            submitBtn.controlSize = .small
            submitBtn.bezelColor = .controlAccentColor
            let hasOtherText = !(structuredOtherField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            submitBtn.isEnabled = ready && (!questionAnswers.isEmpty || hasOtherText)
            structuredSubmitButton = submitBtn
            navRow.addArrangedSubview(submitBtn)
            structuredQuestionStack.addArrangedSubview(navRow)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as AnyObject?) === structuredOtherField,
           let reqID = currentDetail?.agent?.pendingRequests.first?.id {
            refreshDecisionButtons(requestID: reqID)
        }
    }

    /// Runs `DecisionGuard.beginDecision` before sending structured question answers.
    @discardableResult
    func submitAnswers(_ answers: [String: String], now: Date = Date()) -> Bool {
        let nonEmpty = answers.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty,
              let detail = currentDetail,
              let request = detail.agent?.pendingRequests.first,
              decisionGuard.beginDecision(requestID: request.id, decision: .allow, now: now) else {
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
        onAnswer?(detail.card.key, requestID, nonEmpty)
        return true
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
            if control === structuredOtherField {
                structuredOtherSubmit?()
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
