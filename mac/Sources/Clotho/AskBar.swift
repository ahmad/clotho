import AppKit
import ClothoKit

// A pane whose agent waits on a permission request, structured multiple-choice question (`AskUserQuestion`),
// or plan review (`ExitPlanMode`) shows the request in a bar at its bottom:
// - `.permission`: "Run: npm test" / "Edit file.swift", then Reason…, Deny, Allow ⌘↩
// - `.plan`: "Plan ready to review", Request Changes…, Approve Plan ⌘↩
// - `.question` (structured `questions`): sanitized question(s), clickable options with muted
//   descriptions, `multiSelect` checkboxes + Submit, multi-question `1 of N` Back/Next stepper,
//   inline "Other…" free-text input, and ⌘1/⌘2/⌘3 quick-select hotkeys.
//
// Safety is backed by ClothoKit's shared `DecisionGuard` (0.5 s settle delay on new requests and on
// pane/window focus changes, plus single-flight / retry-delay locking) on EVERY button AND hotkey.

final class AskBar: NSView, NSTextFieldDelegate {
    static var height: CGFloat { max(28, s(30)) }
    static var extraRowHeight: CGFloat { max(26, s(28)) }
    static var optionRowHeight: CGFloat { max(24, s(26)) }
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
    /// Opens inline Deny with Reason… (`⇧⌘.`). Hidden in narrow panes or in `.plan`/`.question` mode.
    let denyWithReason = NSButton(title: "Reason…", target: nil, action: nil)
    let deny = NSButton(title: "Deny", target: nil, action: nil)
    let allow = NSButton(title: "Allow", target: nil, action: nil)
    /// Opens an expandable popover showing the full multi-line command / tool input (`⌥↓` / click).
    let inspectButton = NSButton(title: "", target: nil, action: nil)
    private(set) var detailPopover: NSPopover?

    /// Inline Deny-with-Reason / Plan Request-Changes controls (shown when `isDenyingWithReason == true`).
    let reasonField = NSTextField()
    let reasonSubmit = NSButton(title: "Send Deny", target: nil, action: nil)
    let reasonCancel = NSButton(title: "Cancel", target: nil, action: nil)
    private(set) var isDenyingWithReason = false

    /// Legacy flat `choices` pills (for older daemons without structured `questions`).
    private(set) var choices: [String] = []
    private(set) var choiceButtons: [NSButton] = []

    /// Structured multiple-choice question UI (`agent.questions`, clothod 0.1.37).
    let questionStepLabel = NSTextField(labelWithString: "")
    let questionBackButton = NSButton(title: "Back", target: nil, action: nil)
    let questionNextButton = NSButton(title: "Next", target: nil, action: nil)
    let questionSubmitButton = NSButton(title: "Submit", target: nil, action: nil)
    let otherField = NSTextField()
    let otherSendButton = NSButton(title: "Send", target: nil, action: nil)
    private(set) var structuredOptionButtons: [NSButton] = []
    private(set) var structuredOptionDescriptions: [NSTextField] = []
    private(set) var questionIndex: Int = 0
    private(set) var selectedAnswers: [String: String] = [:]
    private(set) var multiSelections: [String: Set<String>] = [:]

    private(set) var request: PermissionRequest
    private(set) var decisionGuard = DecisionGuard()
    private var keyGuard = DecisionGuard()

    var onDecide: ((PermissionRequest, PermissionDecision, String?) -> Void)?
    var onAnswer: ((PermissionRequest, [String: String]) -> Void)?
    var onChoose: ((String) -> Void)?
    var onLayoutChange: (() -> Void)?
    var onReturnKeyboard: (() -> Void)?

    /// True when this request carries structured multiple-choice `questions`.
    var hasStructuredQuestions: Bool {
        request.reqKind == .question && !request.questions.isEmpty
    }

    var currentQuestion: AskQuestion? {
        guard hasStructuredQuestions, request.questions.indices.contains(questionIndex) else { return nil }
        return request.questions[questionIndex]
    }

    /// The pane is the focused one: only there do hotkeys work, so only there are hotkey hints shown.
    var isFocused = false {
        didSet {
            if isFocused != oldValue {
                updateAllowTitle()
                if hasStructuredQuestions { rebuildStructuredQuestionViews() }
            }
        }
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

    /// Height this bar wants right now (grows cleanly for structured questions, choices pills, or reason input).
    var preferredHeight: CGFloat {
        var total = Self.height
        if hasStructuredQuestions {
            total += CGFloat(structuredOptionButtons.count) * Self.optionRowHeight
            total += Self.extraRowHeight // Inline "Other…" row
        } else if !choiceButtons.isEmpty {
            total += Self.extraRowHeight
        }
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
        questionStepLabel.textColor = Theme.secondaryText
        questionStepLabel.lineBreakMode = .byClipping
        questionStepLabel.isHidden = true

        for (button, action) in [
            (denyWithReason, #selector(denyWithReasonTapped)),
            (deny, #selector(denyTapped)),
            (allow, #selector(allowTapped)),
            (reasonSubmit, #selector(submitReasonTapped)),
            (reasonCancel, #selector(cancelReasonTapped)),
            (questionBackButton, #selector(questionBackTapped)),
            (questionNextButton, #selector(questionNextTapped)),
            (questionSubmitButton, #selector(questionSubmitTapped)),
            (otherSendButton, #selector(otherSendTapped)),
        ] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.target = self
            button.action = action
            button.refusesFirstResponder = true
        }
        allow.bezelColor = .controlAccentColor
        questionSubmitButton.bezelColor = .controlAccentColor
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

        otherField.controlSize = .small
        otherField.placeholderString = "Other… (Return to send)"
        otherField.delegate = self
        otherField.isHidden = true
        otherSendButton.isHidden = true
        questionBackButton.isHidden = true
        questionNextButton.isHidden = true
        questionSubmitButton.isHidden = true

        for view in [
            inspectButton, label, more, questionStepLabel,
            questionBackButton, questionNextButton, questionSubmitButton,
            denyWithReason, deny, allow,
            otherField, otherSendButton,
            reasonField, reasonSubmit, reasonCancel,
        ] as [NSView] {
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

    /// Re-arms the key settle window via `DecisionGuard` when focus comes to this bar.
    func becameKeyTarget() {
        keyGuard.show(requestID: request.id, now: Date(), settleDelay: 0)
        keyGuard.becameActive(now: Date(), settleDelay: Self.settleDelay)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Fonts at the current zoom.
    func applyScale() {
        label.font = hasStructuredQuestions || request.reqKind == .plan
            ? .systemFont(ofSize: s(12), weight: .medium)
            : .monospacedSystemFont(ofSize: s(11.5), weight: .regular)
        more.font = .systemFont(ofSize: s(11))
        questionStepLabel.font = .monospacedDigitSystemFont(ofSize: s(11), weight: .medium)
        reasonField.font = .systemFont(ofSize: s(11.5))
        otherField.font = .systemFont(ofSize: s(11.5))
        needsLayout = true
    }

    /// Shows the oldest request, how many wait behind it, and any legacy flat `choices`.
    func show(_ request: PermissionRequest, more count: Int, choices: [String] = []) {
        let requestChanged = request.id != self.request.id
        let questionsChanged = request.questions != self.request.questions || request.reqKind != self.request.reqKind
        if requestChanged {
            self.request = request
            questionIndex = 0
            selectedAnswers.removeAll()
            multiSelections.removeAll()
            otherField.stringValue = ""
            if isDenyingWithReason { endDenyWithReason(restoreKeyboard: false) }
            armSettle(for: request.id)
        }
        self.request = request
        if questionIndex >= request.questions.count { questionIndex = 0 }

        label.font = hasStructuredQuestions || request.reqKind == .plan
            ? .systemFont(ofSize: s(12), weight: .medium)
            : .monospacedSystemFont(ofSize: s(11.5), weight: .regular)

        let safeAsk: String
        if let q = currentQuestion {
            let safeQ = DiffText.display(q.question)
            if let header = q.header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
                safeAsk = "\(DiffText.display(header)): \(safeQ)"
            } else {
                safeAsk = safeQ
            }
        } else {
            safeAsk = DiffText.display(request.askText)
        }
        let safeTool = DiffText.display(request.tool)
        label.stringValue = safeAsk
        label.toolTip = safeAsk
        label.setAccessibilityLabel(safeAsk)
        more.stringValue = count > 0 ? "+\(count) more" : ""

        switch request.reqKind {
        case .plan:
            allow.setAccessibilityLabel("Approve Plan")
            deny.title = "Request Changes…"
            deny.toolTip = "Request Changes… (⇧⌘.)"
            deny.setAccessibilityLabel("Request Plan Changes")
            allow.toolTip = "Approve Plan (⌘↩)"
            reasonField.placeholderString = "Changes requested for the plan (Return to send, Esc to cancel)…"
            reasonSubmit.title = "Send Feedback"
        case .question:
            allow.setAccessibilityLabel("Submit Answer")
            deny.title = "Dismiss"
            deny.toolTip = "Dismiss (⌘.)"
            deny.setAccessibilityLabel("Dismiss question")
            allow.toolTip = "Allow (⌘↩)"
            reasonField.placeholderString = "Reason for denying (Return to send, Esc to cancel)…"
            reasonSubmit.title = "Send Deny"
        case .permission:
            allow.setAccessibilityLabel(safeAsk)
            deny.title = "Deny"
            deny.toolTip = "Deny (⌘.)"
            deny.setAccessibilityLabel("Deny \(safeTool)")
            denyWithReason.setAccessibilityLabel("Deny \(safeTool) with reason")
            allow.toolTip = "Allow (⌘↩)"
            reasonField.placeholderString = "Reason for denying (Return to send, Esc to cancel)…"
            reasonSubmit.title = "Send Deny"
        }
        updateAllowTitle()

        if hasStructuredQuestions {
            updateChoices([])
            if requestChanged || questionsChanged || structuredOptionButtons.isEmpty {
                rebuildStructuredQuestionViews()
            } else {
                updateStructuredQuestionControls()
            }
        } else {
            clearStructuredQuestionViews()
            let effectiveChoices = !(request.choices ?? []).isEmpty ? (request.choices ?? []) : choices
            updateChoices(effectiveChoices)
        }
        updateEnabled()
        needsLayout = true
    }

    // MARK: Structured Multiple-Choice Question Views

    private func clearStructuredQuestionViews() {
        let hadViews = !structuredOptionButtons.isEmpty || !otherField.isHidden
        structuredOptionButtons.forEach { $0.removeFromSuperview() }
        structuredOptionButtons.removeAll()
        structuredOptionDescriptions.forEach { $0.removeFromSuperview() }
        structuredOptionDescriptions.removeAll()
        questionStepLabel.isHidden = true
        questionBackButton.isHidden = true
        questionNextButton.isHidden = true
        questionSubmitButton.isHidden = true
        otherField.isHidden = true
        otherSendButton.isHidden = true
        if hadViews { onLayoutChange?() }
    }

    private func rebuildStructuredQuestionViews() {
        structuredOptionButtons.forEach { $0.removeFromSuperview() }
        structuredOptionButtons.removeAll()
        structuredOptionDescriptions.forEach { $0.removeFromSuperview() }
        structuredOptionDescriptions.removeAll()

        guard let q = currentQuestion else {
            clearStructuredQuestionViews()
            return
        }

        let safeQ = DiffText.display(q.question)
        if let header = q.header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
            label.stringValue = "\(DiffText.display(header)): \(safeQ)"
        } else {
            label.stringValue = safeQ
        }
        label.toolTip = label.stringValue
        label.setAccessibilityLabel(label.stringValue)

        let selectedSet = multiSelections[q.question] ?? []
        let singleSelected = selectedAnswers[q.question]

        for (index, option) in q.options.prefix(6).enumerated() {
            let safeLabel = DiffText.display(option.label)
            let btn: NSButton
            if q.multiSelect {
                btn = NSButton(checkboxWithTitle: safeLabel, target: self, action: #selector(structuredOptionTapped(_:)))
                btn.state = selectedSet.contains(option.label) ? .on : .off
                btn.controlSize = .small
                btn.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            } else {
                let hotkeySuffix = (isFocused && index < 3) ? " ⌘\(index + 1)" : ""
                btn = NSButton(title: "\(index + 1). \(safeLabel)\(hotkeySuffix)", target: self, action: #selector(structuredOptionTapped(_:)))
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                btn.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: singleSelected == option.label ? .semibold : .regular)
                if singleSelected == option.label {
                    btn.bezelColor = .controlAccentColor
                }
            }
            btn.tag = index
            btn.refusesFirstResponder = true
            btn.setAccessibilityLabel(safeLabel)
            btn.toolTip = option.description.map { DiffText.display($0) } ?? safeLabel
            addSubview(btn)
            structuredOptionButtons.append(btn)

            let descField = NSTextField(labelWithString: option.description.map { DiffText.display($0) } ?? "")
            descField.font = .systemFont(ofSize: s(11))
            descField.textColor = Theme.secondaryText
            descField.lineBreakMode = .byTruncatingTail
            descField.isHidden = (option.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            addSubview(descField)
            structuredOptionDescriptions.append(descField)
        }

        // Restore any custom "Other…" text if user previously typed a non-option answer for this question.
        let optionLabels = Set(q.options.map(\.label))
        if let saved = selectedAnswers[q.question], !q.multiSelect, !optionLabels.contains(saved) {
            otherField.stringValue = saved
        } else if !isEditingOtherField {
            otherField.stringValue = ""
        }

        updateStructuredQuestionControls()
        updateEnabled()
        onLayoutChange?()
        needsLayout = true
    }

    private var isEditingOtherField: Bool {
        guard let editor = window?.firstResponder as? NSTextView else { return false }
        return editor.delegate as AnyObject? === otherField
    }

    private func updateStructuredQuestionControls() {
        guard let q = currentQuestion else { return }
        let total = request.questions.count
        let isMultiQuestion = total > 1
        let isLastQuestion = questionIndex == total - 1

        questionStepLabel.isHidden = !isMultiQuestion
        questionStepLabel.stringValue = isMultiQuestion ? "\(questionIndex + 1) of \(total)" : ""

        questionBackButton.isHidden = !isMultiQuestion
        questionBackButton.isEnabled = questionIndex > 0

        questionNextButton.isHidden = !(isMultiQuestion && !isLastQuestion)
        let showSubmit = q.multiSelect || isMultiQuestion
        questionSubmitButton.isHidden = !showSubmit

        otherField.isHidden = false
        otherSendButton.isHidden = false
        otherSendButton.title = (isMultiQuestion && !isLastQuestion) ? "Next" : "Send"
    }

    @objc private func structuredOptionTapped(_ sender: NSButton) {
        selectStructuredOption(at: sender.tag, byKey: false)
    }

    /// Selects or toggles option `index` on the current structured question, enforcing `DecisionGuard`
    /// (and `keyGuard` when triggered via `⌘1`/`⌘2`/`⌘3`).
    @discardableResult
    func selectStructuredOption(at index: Int, byKey: Bool = false) -> Bool {
        guard hasStructuredQuestions, let q = currentQuestion, q.options.indices.contains(index) else { return false }
        let now = Date()
        guard decisionGuard.canDecide(requestID: request.id, at: now) else { return false }
        if byKey, keyGuard.requestID == request.id, !keyGuard.canDecide(requestID: request.id, at: now) { return false }

        let chosenLabel = q.options[index].label
        if q.multiSelect {
            var set = multiSelections[q.question] ?? []
            if set.contains(chosenLabel) {
                set.remove(chosenLabel)
            } else {
                set.insert(chosenLabel)
            }
            multiSelections[q.question] = set
            let ordered = q.options.map(\.label).filter { set.contains($0) }
            if ordered.isEmpty {
                selectedAnswers.removeValue(forKey: q.question)
            } else {
                selectedAnswers[q.question] = ordered.joined(separator: ", ")
            }
            if structuredOptionButtons.indices.contains(index) {
                structuredOptionButtons[index].state = set.contains(chosenLabel) ? .on : .off
            }
            updateEnabled()
            return true
        }

        // Single-select question.
        selectedAnswers[q.question] = chosenLabel
        if request.questions.count == 1 {
            return submitStructuredAnswers(byKey: byKey)
        }
        if questionIndex + 1 < request.questions.count {
            questionIndex += 1
            rebuildStructuredQuestionViews()
        } else {
            rebuildStructuredQuestionViews()
            // Submit immediately if every question now has an answer.
            if allQuestionsAnswered {
                return submitStructuredAnswers(byKey: byKey)
            }
        }
        return true
    }

    private var allQuestionsAnswered: Bool {
        request.questions.allSatisfy { q in
            if let val = selectedAnswers[q.question], !val.isEmpty { return true }
            return false
        }
    }

    private func collectCurrentOtherIfNeeded() {
        guard let q = currentQuestion else { return }
        let custom = otherField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !custom.isEmpty else { return }
        if q.multiSelect {
            let existing = selectedAnswers[q.question] ?? ""
            if existing.isEmpty {
                selectedAnswers[q.question] = custom
            } else if !existing.contains(custom) {
                selectedAnswers[q.question] = "\(existing), \(custom)"
            }
        } else {
            selectedAnswers[q.question] = custom
        }
    }

    @objc private func questionBackTapped() {
        guard hasStructuredQuestions, questionIndex > 0 else { return }
        collectCurrentOtherIfNeeded()
        questionIndex -= 1
        rebuildStructuredQuestionViews()
    }

    @objc private func questionNextTapped() {
        guard hasStructuredQuestions, questionIndex + 1 < request.questions.count else { return }
        collectCurrentOtherIfNeeded()
        questionIndex += 1
        rebuildStructuredQuestionViews()
    }

    @objc private func questionSubmitTapped() {
        _ = submitStructuredAnswers(byKey: false)
    }

    @objc private func otherSendTapped() {
        guard hasStructuredQuestions, let q = currentQuestion else { return }
        let custom = otherField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !custom.isEmpty else { return }
        if q.multiSelect {
            collectCurrentOtherIfNeeded()
        } else {
            selectedAnswers[q.question] = custom
        }
        if questionIndex + 1 < request.questions.count {
            otherField.stringValue = ""
            questionIndex += 1
            rebuildStructuredQuestionViews()
        } else {
            _ = submitStructuredAnswers(byKey: false)
        }
    }

    /// Submits structured `answers` via `agent.decide(decision: .allow, answers:)`, strictly enforcing
    /// `DecisionGuard` (and `keyGuard` when triggered by keyboard).
    @discardableResult
    func submitStructuredAnswers(byKey: Bool = false) -> Bool {
        guard hasStructuredQuestions else { return false }
        collectCurrentOtherIfNeeded()
        let answers = selectedAnswers.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !answers.isEmpty else { return false }

        let now = Date()
        if byKey, keyGuard.requestID == request.id, !keyGuard.canDecide(requestID: request.id, at: now) { return false }
        guard decisionGuard.beginDecision(requestID: request.id, decision: .allow, now: now) else { return false }
        sentGeneration &+= 1
        let generation = sentGeneration
        let decidedID = request.id
        updateEnabled()
        onAnswer?(request, answers)
        if onAnswer == nil {
            // Backwards-compatible fallback when only `onDecide` is wired.
            onDecide?(request, .allow, nil)
        }
        onReturnKeyboard?()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, sentGeneration == generation, case .sending(let id, _) = decisionGuard.phase, id == decidedID else { return }
            decisionGuard.reset()
            decisionGuard.show(requestID: request.id, now: Date(), settleDelay: 0)
            updateEnabled()
        }
        return true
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

    var isEnabled: Bool {
        if hasStructuredQuestions {
            return decisionGuard.canDecide(requestID: request.id, at: Date())
        }
        return allow.isEnabled && decisionGuard.canDecide(requestID: request.id, at: Date())
    }

    private func updateEnabled() {
        let enabled = decisionGuard.canDecide(requestID: request.id, at: Date())
        allow.isEnabled = enabled
        deny.isEnabled = enabled
        denyWithReason.isEnabled = enabled
        reasonSubmit.isEnabled = enabled
        choiceButtons.forEach { $0.isEnabled = enabled }
        structuredOptionButtons.forEach { $0.isEnabled = enabled }
        otherSendButton.isEnabled = enabled
        let hasAnyAnswer = !selectedAnswers.isEmpty || !otherField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        questionSubmitButton.isEnabled = enabled && hasAnyAnswer
    }

    /// Primary button's title with room for it: with its key on the focused pane.
    private var allowTitle: String {
        switch request.reqKind {
        case .plan: return isFocused ? "Approve Plan ⌘↩" : "Approve Plan"
        case .question, .permission: return isFocused ? "Allow ⌘↩" : "Allow"
        }
    }

    private func updateAllowTitle() {
        allow.title = allowTitle
        needsLayout = true
    }

    @objc private func allowTapped() { detailPopover?.performClose(nil); decide(.allow) }
    @objc private func denyTapped() {
        detailPopover?.performClose(nil)
        if request.reqKind == .plan {
            beginDenyWithReason()
        } else {
            decide(.deny)
        }
    }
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
        let headerTitle = request.reqKind == .plan ? "Plan Review" : "Permission Request · \(safeTool)"
        let header = NSTextField(labelWithString: headerTitle)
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

        let popDeny = NSButton(title: request.reqKind == .plan ? "Request Changes" : "Deny", target: nil, action: nil)
        popDeny.bezelStyle = .rounded
        popDeny.controlSize = .small
        popDeny.isEnabled = isEnabled
        popDeny.onClick { [weak self] in
            self?.detailPopover?.performClose(nil)
            self?.decide(.deny)
        }

        let popAllow = NSButton(title: request.reqKind == .plan ? "Approve Plan" : "Allow", target: nil, action: nil)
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

    /// Opens the inline Deny-with-Reason / Request-Changes text field (`⇧⌘.` or button).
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

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as AnyObject?) === otherField {
            updateEnabled()
        }
    }

    // Return submits Deny with Reason or Other… answer; Esc cancels.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if control === otherField {
                otherSendTapped()
                return true
            }
            submitReasonTapped()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            if control === otherField {
                otherField.stringValue = ""
                onReturnKeyboard?()
                return true
            }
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

    /// Lays out top row, optional structured question rows + Other… row, legacy choices row, and optional
    /// inline Deny-with-Reason / Plan Feedback row.
    override func layout() {
        super.layout()
        let rowHeight = Self.height
        func placeInRow(_ view: NSView, x: CGFloat, yOffset: CGFloat, height h: CGFloat, size: NSSize) {
            let frame = NSRect(x: x, y: yOffset + ((h - size.height) / 2).rounded(), width: max(0, size.width), height: size.height)
            if view.frame != frame { view.frame = frame }
        }

        let inset = s(6), gap = s(6), leading = s(10)

        if hasStructuredQuestions {
            allow.isHidden = true
            denyWithReason.isHidden = true
            inspectButton.isHidden = true
            deny.isHidden = false

            var right = bounds.width - inset
            let trailingButtons: [NSButton] = [questionSubmitButton, questionNextButton, questionBackButton, deny]
            for btn in trailingButtons where !btn.isHidden {
                let sz = btn.fittingSize
                right -= sz.width
                placeInRow(btn, x: right, yOffset: 0, height: rowHeight, size: sz)
                right -= gap
            }
            if !questionStepLabel.isHidden {
                let stepSz = questionStepLabel.textSize
                right -= stepSz.width
                placeInRow(questionStepLabel, x: right, yOffset: 0, height: rowHeight, size: stepSz)
                right -= gap
            }
            more.isHidden = more.stringValue.isEmpty || (right - leading < s(180))
            if !more.isHidden {
                let moreSz = more.textSize
                right -= moreSz.width
                placeInRow(more, x: right, yOffset: 0, height: rowHeight, size: moreSz)
                right -= gap
            }
            let labelSize = label.textSize
            placeInRow(label, x: leading, yOffset: 0, height: rowHeight,
                       size: NSSize(width: min(labelSize.width.rounded(.up), max(0, right - leading)), height: labelSize.height))

            var y = rowHeight
            for (idx, btn) in structuredOptionButtons.enumerated() {
                let btnSize = btn.fittingSize
                let maxBtnW = max(s(60), bounds.width - leading - inset)
                let btnW = min(btnSize.width, maxBtnW)
                placeInRow(btn, x: leading, yOffset: y, height: Self.optionRowHeight, size: NSSize(width: btnW, height: btnSize.height))

                if structuredOptionDescriptions.indices.contains(idx) {
                    let desc = structuredOptionDescriptions[idx]
                    let descX = leading + btnW + s(8)
                    let descAvail = bounds.width - inset - descX
                    if !desc.stringValue.isEmpty, descAvail >= s(60) {
                        desc.isHidden = false
                        let dsz = desc.textSize
                        placeInRow(desc, x: descX, yOffset: y, height: Self.optionRowHeight,
                                   size: NSSize(width: min(dsz.width.rounded(.up), descAvail), height: dsz.height))
                    } else {
                        desc.isHidden = true
                    }
                }
                y += Self.optionRowHeight
            }

            // Inline "Other…" input row
            let sendSz = otherSendButton.fittingSize
            let sendX = bounds.width - inset - sendSz.width
            placeInRow(otherSendButton, x: sendX, yOffset: y, height: Self.extraRowHeight, size: sendSz)
            let fieldW = max(s(40), sendX - gap - leading)
            let fieldH = min(Self.extraRowHeight - s(4), otherField.fittingSize.height)
            placeInRow(otherField, x: leading, yOffset: y, height: Self.extraRowHeight, size: NSSize(width: fieldW, height: fieldH))
            y += Self.extraRowHeight

            if isDenyingWithReason {
                layoutReasonRow(y: y, leading: leading, inset: inset, gap: gap)
            }
            return
        }

        // Standard `.permission` or `.plan` mode.
        allow.isHidden = false
        deny.isHidden = false
        questionStepLabel.isHidden = true
        questionBackButton.isHidden = true
        questionNextButton.isHidden = true
        questionSubmitButton.isHidden = true
        otherField.isHidden = true
        otherSendButton.isHidden = true

        func set(_ text: String) -> CGFloat {
            if label.stringValue != text { label.stringValue = text }
            return label.textSize.width
        }
        func title(_ title: String) {
            if allow.title != title { allow.title = title }
        }
        func room() -> CGFloat { bounds.width - inset - allow.fittingSize.width - gap - deny.fittingSize.width - gap - leading }
        title(allowTitle)
        let safeAsk = DiffText.display(request.askText)
        let safeSubject = DiffText.display(request.askSubject)
        if set(safeAsk) > room(), set(safeSubject) > room() {
            title(request.reqKind == .plan ? "Approve Plan" : "Allow")
        }
        var right = bounds.width - inset
        for button in [allow, deny] {
            let size = button.fittingSize
            right -= size.width
            placeInRow(button, x: right, yOffset: 0, height: rowHeight, size: size)
            right -= gap
        }

        // Show inline "Reason…" button only for standard `.permission` when there's comfortable room.
        let reasonBtnSize = denyWithReason.fittingSize
        let withReasonBtn = right - leading - reasonBtnSize.width - gap
        let showsReasonBtn = request.reqKind == .permission && !isDenyingWithReason && withReasonBtn >= max(label.textSize.width, s(220))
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
            layoutReasonRow(y: y, leading: leading, inset: inset, gap: gap)
        }
    }

    private func layoutReasonRow(y: CGFloat, leading: CGFloat, inset: CGFloat, gap: CGFloat) {
        func placeInRow(_ view: NSView, x: CGFloat, yOffset: CGFloat, height h: CGFloat, size: NSSize) {
            let frame = NSRect(x: x, y: yOffset + ((h - size.height) / 2).rounded(), width: max(0, size.width), height: size.height)
            if view.frame != frame { view.frame = frame }
        }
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

    // Clicking the request label opens the expandable command inspector; other clicks stay on the bar.
    override func mouseDown(with event: NSEvent) {
        guard !hasStructuredQuestions else { return }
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

// A Pane whose Antigravity agent waits on a question in its picker (`ask_question`) shows the question
// in a bar at its bottom, where the ask bar would be: the options as the picker lists them, Write-in and
// Skip, each sent as `agent.answer` (never as typed text), or read-only with "Go to Terminal" when the
// daemon lists no way to answer it. The controls are the shared `AgentAnswerView`; the bar adds the
// question's text and the same rule the ask bar has: nothing can be pressed until the question has been
// this bar's for `AskBar.settleDelay`, and again after the keyboard comes to the Pane. It has no hotkeys.
// With `agent.answer.steps` each step the picker shows is a question of its own here: "Question 1 of 2"
// above it, and the settle starts over with every new step.

final class AgentAnswerBar: NSView {
    /// "Question 1 of 2", above the question, when the picker asks several a step at a time; hidden
    /// otherwise. In a compact bar it goes before the question, in the question's row.
    let positionLabel = NSTextField(labelWithString: "")
    let label = NSTextField(wrappingLabelWithString: "")
    let answerView = AgentAnswerView()
    /// "Go to Terminal", in a Pane too short for the options (`isCompact`).
    let goButton = NSButton(title: AgentAnswerView.Style.bar.openPaneTitle, target: nil, action: nil)

    private(set) var policy: AgentAnswerPolicy
    private(set) var sending = false
    private(set) var failure: AgentAnswerFailure?
    private(set) var agentName = ""
    private(set) var decisionGuard = DecisionGuard()
    /// The Pane is too short for the options: the bar is one row, the question and "Go to Terminal".
    private(set) var isCompact = false

    /// What the press answers (the question, and its step with `agent.answer.steps`) and the answer
    /// pressed, once the settle has passed.
    var onAnswer: ((AgentAnswerTarget, AgentAnswer) -> Void)?
    var onReturnKeyboard: (() -> Void)?
    var onLayoutChange: (() -> Void)?

    private var settleGeneration: UInt = 0
    private var measured: (width: CGFloat, height: CGFloat)?

    override var isFlipped: Bool { true }

    init(_ policy: AgentAnswerPolicy, sending: Bool, failure: AgentAnswerFailure?, agentName: String) {
        self.policy = policy
        super.init(frame: .zero)
        wantsLayer = true
        label.textColor = Theme.foreground
        // Wrapping: a tail-truncating label is one line however many it may take.
        label.maximumNumberOfLines = Self.questionLines
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.isSelectable = false
        positionLabel.textColor = Theme.secondaryText
        positionLabel.lineBreakMode = .byTruncatingTail
        positionLabel.isHidden = true
        goButton.bezelStyle = .rounded
        goButton.controlSize = .small
        goButton.target = self
        goButton.action = #selector(goTapped)
        goButton.isHidden = true
        for view in [positionLabel, label, answerView, goButton] as [NSView] { addSubview(view) }
        answerView.onAnswer = { [weak self] target, answer in self?.pressed(target, answer) }
        answerView.onOpenPane = { [weak self] in self?.onReturnKeyboard?() }
        answerView.onEscape = { [weak self] in self?.onReturnKeyboard?() }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        applyScale()
        show(policy, sending: sending, failure: failure, agentName: agentName, force: true)
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func windowBecameKey(_ notification: Notification) {
        if let window, notification.object as AnyObject? === window { becameKeyTarget() }
    }

    @objc private func goTapped() { onReturnKeyboard?() }

    /// What the settle guard is keyed by: the question's id (or its step's) while it can be answered,
    /// nothing otherwise. A new step changes it, so the settle starts over.
    private var guardID: String? { TriagePopoverController.answerGuardID(policy) }

    /// Whether a press answers right now.
    var canAnswer: Bool {
        guard let guardID else { return false }
        return decisionGuard.canDecide(requestID: guardID, at: Date())
    }

    /// The question that just showed, until `AskBar.settleDelay` passes.
    var isSettling: Bool { decisionGuard.isSettling() }

    /// Fonts at the current zoom.
    func applyScale() {
        label.font = .systemFont(ofSize: s(12), weight: .medium)
        positionLabel.font = .systemFont(ofSize: s(10.5), weight: .medium)
        answerView.applyScale()
        measured = nil
        needsLayout = true
    }

    /// Shows the question as it is now. A new question id (or step) arms the settle again.
    func show(_ policy: AgentAnswerPolicy, sending: Bool, failure: AgentAnswerFailure?, agentName: String, force: Bool = false) {
        let previousID = guardID
        let changed = force || policy != self.policy || sending != self.sending || failure != self.failure || agentName != self.agentName
        self.policy = policy
        self.sending = sending
        self.failure = failure
        self.agentName = agentName
        if force || guardID != previousID {
            armSettle()
        } else if changed {
            refresh()
        }
    }

    /// The keyboard came to this Pane (or its window became key): a press aimed at getting here must not
    /// answer, so the settle starts over.
    func becameKeyTarget() {
        guard guardID != nil else { return }
        settleGeneration &+= 1
        decisionGuard.becameActive(now: Date(), settleDelay: AskBar.settleDelay)
        scheduleSettleCheck(generation: settleGeneration)
        refresh()
    }

    private func armSettle() {
        settleGeneration &+= 1
        decisionGuard.reset()
        decisionGuard.show(requestID: guardID, now: Date(), settleDelay: AskBar.settleDelay)
        scheduleSettleCheck(generation: settleGeneration)
        refresh()
    }

    private func scheduleSettleCheck(generation: UInt) {
        let remaining = decisionGuard.remainingSettle(at: Date())
        guard remaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.005) { [weak self] in
            guard let self, settleGeneration == generation else { return }
            if decisionGuard.remainingSettle(at: Date()) > 0 {
                scheduleSettleCheck(generation: generation)
            } else {
                refresh()
            }
        }
    }

    /// "Question 1 of 2", or nil.
    private var positionText: String? { policy.positionText }

    /// What the question's label shows: the question, after its position in a compact bar. A step past
    /// the questions listed has none: a compact bar shows just its position.
    private var shownQuestion: String {
        let text = DiffText.display(policy.prompt)
        guard isCompact, let positionText else { return text }
        return text.isEmpty ? positionText : "\(positionText): \(text)"
    }

    private func refresh() {
        let text = DiffText.display(policy.prompt)
        if label.stringValue != shownQuestion { label.stringValue = shownQuestion }
        label.toolTip = text
        let position = positionText ?? ""
        if positionLabel.stringValue != position { positionLabel.stringValue = position }
        positionLabel.isHidden = positionText == nil || isCompact
        answerView.configure(policy: policy, enabled: canAnswer, sending: sending, failure: failure, style: .bar, agentName: agentName)
        let asks = positionText.map { "asks, \($0)" } ?? "asks"
        setAccessibilityLabel(text.isEmpty ? "\(DiffText.display(agentName)) \(asks)" : "\(DiffText.display(agentName)) \(asks): \(text)")
        measured = nil
        needsLayout = true
        onLayoutChange?()
    }

    private func pressed(_ target: AgentAnswerTarget, _ answer: AgentAnswer) {
        guard !isCompact, !sending, policy.answerTarget == target, canAnswer else { return }
        onAnswer?(target, answer)
        // A Write-in was typed here: the keyboard goes back to the terminal with the answer.
        if case .text = answer { onReturnKeyboard?() }
    }

    /// Gives the keyboard to the Write-in field, when the bar shows one that takes it.
    @discardableResult
    func focusWriteIn() -> Bool {
        !isCompact && answerView.focusWriteIn()
    }

    // MARK: Size

    private var pad: CGFloat { s(10) }
    private var vpad: CGFloat { s(7) }
    private var gap: CGFloat { s(5) }

    /// The most lines of the question the bar shows before the last ends in "…" (the tooltip has it all).
    static let questionLines = 4

    /// One line of the question.
    private var questionLineHeight: CGFloat {
        ceil(NSLayoutManager().defaultLineHeight(for: label.font ?? .systemFont(ofSize: s(12))))
    }

    /// The question's height when it wraps at `width`, at most `questionLines` lines. Measured from the
    /// text itself, so it is the same whichever way the label is drawing just now (one row when compact).
    /// 0 when there is no question to show (a step past the questions listed): no empty row.
    private func labelHeight(forWidth width: CGFloat) -> CGFloat {
        guard !policy.prompt.isEmpty else { return 0 }
        let font = label.font ?? .systemFont(ofSize: s(12))
        // A label's cell keeps 2 pt clear at each side of its text.
        let wanted = (DiffText.display(policy.prompt) as NSString).boundingRect(
            with: NSSize(width: max(width - 4, 1), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
        let line = questionLineHeight
        return ceil(min(max(wanted, line), line * CGFloat(Self.questionLines)))
    }

    /// How many lines the question takes in the bar as it is laid out now.
    var shownQuestionLines: Int { max(1, Int((label.frame.height / questionLineHeight).rounded())) }

    /// The position line's height, with the gap under it: 0 without one.
    private var positionHeight: CGFloat {
        guard positionText != nil else { return 0 }
        return ceil(NSLayoutManager().defaultLineHeight(for: positionLabel.font ?? .systemFont(ofSize: s(10.5)))) + s(2)
    }

    /// The height the whole question takes at `width`.
    func fullHeight(forWidth width: CGFloat) -> CGFloat {
        if let measured, measured.width == width { return measured.height }
        let inner = max(1, width - pad * 2)
        let height = ceil(vpad + positionHeight + labelHeight(forWidth: inner) + gap
                          + answerView.preferredHeight(forWidth: inner) + vpad)
        measured = (width, height)
        return height
    }

    /// The bar's height at `width` when it may take at most `limit` of the Pane: the whole question, or
    /// one row with "Go to Terminal" where that doesn't fit.
    func fit(width: CGFloat, limit: CGFloat) -> CGFloat {
        guard width > 0 else { return AskBar.height }
        let full = fullHeight(forWidth: width)
        let compact = full > limit
        if compact != isCompact {
            isCompact = compact
            // A field that goes out of sight gives the keyboard back.
            if compact, answerView.writeInHasKeyboard { onReturnKeyboard?() }
            needsLayout = true
        }
        return compact ? AskBar.height : full
    }

    override func layout() {
        super.layout()
        answerView.isHidden = isCompact
        goButton.isHidden = !isCompact
        // One row: the position goes before the question, in its label.
        positionLabel.isHidden = isCompact || positionText == nil
        if label.stringValue != shownQuestion { label.stringValue = shownQuestion }
        label.maximumNumberOfLines = isCompact ? 1 : Self.questionLines
        label.lineBreakMode = isCompact ? .byTruncatingTail : .byWordWrapping
        let inner = max(0, bounds.width - pad * 2)
        if isCompact {
            let size = goButton.fittingSize
            goButton.frame = NSRect(x: bounds.width - pad - size.width, y: ((bounds.height - size.height) / 2).rounded(),
                                    width: size.width, height: size.height)
            let line = questionLineHeight
            label.isHidden = false
            label.frame = NSRect(x: pad, y: ((bounds.height - line) / 2).rounded(),
                                 width: max(0, goButton.frame.minX - gap - pad), height: line)
            return
        }
        let position = positionHeight
        if position > 0 {
            positionLabel.frame = NSRect(x: pad, y: vpad, width: inner, height: position - s(2))
        }
        let labelHeight = labelHeight(forWidth: inner)
        label.isHidden = labelHeight == 0
        label.frame = NSRect(x: pad, y: vpad + position, width: inner, height: labelHeight)
        let top = vpad + position + labelHeight + gap
        answerView.frame = NSRect(x: pad, y: top, width: inner, height: max(0, bounds.height - top - vpad))
    }

    override var wantsUpdateLayer: Bool { true }

    /// The ask bar's look: the Needs you tint and border.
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
        answerView.applyScale()
    }
}

extension PaneHostView {
    /// Shows, updates or removes the bar for the question the agent's picker shows (`chrome.answer`).
    func updateAnswerBar() {
        // No typed reply may go to an agent that asks with its picker: a Quick Reply that was open closes.
        if chrome.agent?.holdsPickerQuestion == true, let reply = quickReplyBar {
            let typing = (window?.firstResponder as? NSTextView)?.delegate as AnyObject? === reply.field
            endQuickReply(restoreKeyboard: typing)
        }
        guard let policy = chrome.answer else {
            guard let bar = answerBar else { return }
            let typing = bar.answerView.writeInHasKeyboard
            bar.removeFromSuperview()
            answerBar = nil
            needsLayout = true
            if typing { onReturnKeyboard?() }
            return
        }
        let name = chrome.agent?.shortKindName ?? ""
        if let bar = answerBar {
            bar.show(policy, sending: chrome.answerSending, failure: chrome.answerFailure, agentName: name)
            return
        }
        let bar = AgentAnswerBar(policy, sending: chrome.answerSending, failure: chrome.answerFailure, agentName: name)
        bar.onAnswer = { [weak self] target, answer in self?.onAnswerQuestion?(target, answer) }
        bar.onReturnKeyboard = { [weak self] in self?.onReturnKeyboard?() }
        bar.onLayoutChange = { [weak self] in self?.needsLayout = true }
        addSubview(bar)
        answerBar = bar
        needsLayout = true
    }

    private var answerBarWidth: CGFloat { max(0, bounds.width - AskBar.margin * 2) }

    /// The most of the Pane the answer bar may take: half of what the header and the git strip leave.
    private var answerBarLimit: CGFloat { max(AskBar.height, (bounds.height - PaneHeader.height - gitStripHeight) / 2) }

    /// Room the answer bar takes at the pane's bottom, with its margin.
    var answerBarHeight: CGFloat {
        guard let bar = answerBar else { return 0 }
        return bar.fit(width: answerBarWidth, limit: answerBarLimit) + AskBar.margin
    }

    /// Where the answer bar goes (flipped): the ask bar's place. The two never show together.
    var answerBarFrame: NSRect {
        guard let bar = answerBar else { return .zero }
        let h = bar.fit(width: answerBarWidth, limit: answerBarLimit)
        return NSRect(x: AskBar.margin, y: bounds.height - gitStripHeight - askBarHeight - AskBar.margin - h,
                      width: answerBarWidth, height: h)
    }

    func beginQuickReply() {
        // An agent that asks with its picker takes no typed reply (`pane.keys` would be refused with
        // `question_pending`): the keyboard goes to its Write-in field when the bar has one, and nowhere
        // otherwise.
        if chrome.agent?.holdsPickerQuestion == true {
            answerBar?.focusWriteIn()
            return
        }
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
        let bottomOffset = gitStripHeight + askBarHeight + answerBarHeight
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
            needsLayout = true
            return
        }
        let choices = chrome.agent?.pendingChoices ?? []
        let bar = askBar ?? {
            let bar = AskBar(first, choices: choices)
            bar.onDecide = { [weak self] request, decision, message in self?.onDecide?(request.id, decision, message) }
            bar.onAnswer = { [weak self] request, answers in self?.onAnswer?(request.id, answers) }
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

    /// Handles hotkeys for the active pane's AskBar:
    /// - `⌘1` / `⌘2` / `⌘3`: quick-select options 1–3 on structured `.question` requests (DecisionGuard-protected!)
    /// - `⌘↩`: allows permission, approves plan, or submits structured question answers
    /// - `⌘.`: denies request
    /// - `⇧⌘.`: opens inline Deny with Reason / Request Changes feedback
    /// - `⌥↓`: inspects full command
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
        // ⌘1 / ⌘2 / ⌘3 quick-select for structured multiple-choice questions (with 0.5s DecisionGuard).
        if bar.hasStructuredQuestions, let q = bar.currentQuestion,
           let ch = event.charactersIgnoringModifiers, let idx = ["1", "2", "3"].firstIndex(of: ch),
           idx < q.options.count {
            if !event.isARepeat { _ = bar.selectStructuredOption(at: idx, byKey: true) }
            return true
        }
        if [36, 76].contains(event.keyCode) {
            if !event.isARepeat {
                if bar.hasStructuredQuestions {
                    _ = bar.submitStructuredAnswers(byKey: true)
                } else {
                    bar.decide(.allow, byKey: true)
                }
            }
            return true
        }
        if event.charactersIgnoringModifiers == "." {
            if !event.isARepeat { bar.decide(.deny, byKey: true) }
            return true
        }
        return false
    }
}

extension PermissionRequest {
    /// Subject without a leading `"Allow "` for compact permission bars with little room.
    var askSubject: String {
        let text = askText
        return text.hasPrefix("Allow ") ? String(text.dropFirst("Allow ".count)) : text
    }
}
