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
    /// Per-card draft state for multi-question / multi-select `AskUserQuestion` prompts.
    struct QuestionDraft {
        var requestID: String
        var step: Int = 0
        var answers: [String: String] = [:]
        var multi: [String: Set<String>] = [:]
    }
    private(set) var questionDrafts: [String: QuestionDraft] = [:]
    /// Per-card `DecisionGuard` enforcing the 0.5 s settle window on every popover triage card.
    private(set) var guards: [String: DecisionGuard] = [:]
    private var settleTimer: Timer?
    private var retryTimers: [String: Timer] = [:]
    private var activeObserver: NSObjectProtocol?
    /// Set when `reload()` is deferred because the user is actively typing in a Deny Reason or Quick Reply field.
    private(set) var pendingReload = false
    /// Submit actions registered for active text fields so pressing Return submits cleanly.
    private var fieldSubmitHandlers: [ObjectIdentifier: () -> Void] = [:]
    /// The answer view of each card whose agent asks with its picker, by card key. Kept across reloads so
    /// a Write-in draft stays while the question is the same (`AgentAnswerView.configure` sees to that).
    private(set) var answerViews: [String: AgentAnswerView] = [:]
    /// The question's text on each such card, by card key (for tests and the review images).
    private(set) var pickerHeadlines: [String: NSTextField] = [:]
    /// "Question 1 of 2" above the headline of each card whose picker asks several questions a step at a
    /// time (`agent.answer.steps`), by card key.
    private(set) var pickerPositions: [String: NSTextField] = [:]
    /// The lines of a picker question a card shows before "Show More".
    static let pickerQuestionLines = 4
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

    /// True while the user is actively typing in any `NSTextField` inside the popover (Deny Reason, Quick
    /// Reply, or a picker question's Write-in).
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
            // A permission request first; else the picker question the card can answer (`agent.answer`),
            // so the settle arms when the question becomes the card's target and again when its id (or,
            // with `agent.answer.steps`, its step) changes.
            let nextRequestID = entry.info.pendingRequests.first?.id
                ?? answerPolicy(for: entry).flatMap { Self.answerGuardID($0) }
            if prevRequestID != nextRequestID {
                retryTimers.removeValue(forKey: cardKey)?.invalidate()
                questionDrafts.removeValue(forKey: cardKey)
            }
            guardState.show(requestID: nextRequestID, now: now)
            guards[cardKey] = guardState
        }
        for staleKey in guards.keys where !activeKeys.contains(staleKey) {
            retryTimers.removeValue(forKey: staleKey)?.invalidate()
            questionDrafts.removeValue(forKey: staleKey)
        }
        guards = guards.filter { activeKeys.contains($0.key) }
        // Before the deferral below: an answer view that is being typed in stays in `stack`, so its card is
        // in `activeKeys`; one whose card is gone is dropped with its draft.
        answerViews = answerViews.filter { activeKeys.contains($0.key) }
        pickerHeadlines = pickerHeadlines.filter { activeKeys.contains($0.key) }
        pickerPositions = pickerPositions.filter { activeKeys.contains($0.key) }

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

    /// A Needs you card's header: `place · kind · machine · age`. The kind is left out only where the
    /// place is already the kind's name (a Pane with no Workspace, Tab or title to show).
    static func needsYouHeaderTitle(_ entry: AgentEntry, place: String, machine: String, age: String) -> String {
        let kind = DiffText.display(entry.info.shortKindName)
        let placeIsKind = entry.place.isEmpty && entry.paneTitle == nil
        return [place, placeIsKind ? nil : kind, machine, age.isEmpty ? nil : age]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// The list's insets at each side of a card, and a card's own at each side of its text.
    static let listInset: CGFloat = 12
    static let cardInset: CGFloat = 10

    /// The width a card's text wraps at in a popover `width` wide: what the list's insets and the card's
    /// leave. (A label's frame reaches 2 pt past that at each side, which its cell keeps clear.)
    static func cardTextWidth(popoverWidth width: CGFloat) -> CGFloat {
        max(1, width - listInset * 2 - cardInset * 2)
    }

    /// The width this popover's cards wrap their text at now.
    var cardTextWidth: CGFloat {
        let width = scrollView.bounds.width > 0 ? scrollView.bounds.width : view.bounds.width
        return Self.cardTextWidth(popoverWidth: width)
    }

    /// How many lines `text` takes in `font` when it wraps at `width`.
    static func lineCount(of text: String, font: NSFont?, width: CGFloat) -> Int {
        let font = font ?? .systemFont(ofSize: 11.5)
        let height = (text as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                     attributes: [.font: font]).height
        return max(1, Int((height / NSLayoutManager().defaultLineHeight(for: font)).rounded()))
    }

    private func makeNeedsYouCard(_ entry: AgentEntry) -> NSView {
        let cardKey = "\(entry.machine)|\(entry.pane)"
        let expanded = expandedKeys.contains(cardKey)
        let card = makeCardContainer(borderColor: entry.info.state == .error ? Theme.danger : Theme.caution)

        let placeText = DiffText.display(entry.place.isEmpty ? (entry.paneTitle ?? entry.info.kindName) : entry.place)
        let machineText = DiffText.display(entry.machineName)
        let age = entry.info.since.map { RelativeTime.compact(since: $0) } ?? ""
        let headerBtn = NSButton(title: Self.needsYouHeaderTitle(entry, place: placeText, machine: machineText, age: age),
                                 target: nil, action: nil)
        headerBtn.isBordered = false
        headerBtn.font = .systemFont(ofSize: 12, weight: .semibold)
        headerBtn.contentTintColor = .labelColor
        headerBtn.alignment = .left
        // The agent's kind, as the Done card's meta line names it: the Tab's title is the terminal's own
        // ("zsh") and says nothing of who is asking. The symbol is decoration, the title carries the name.
        headerBtn.image = entry.info.kindImage(pointSize: 11, weight: .medium)
        headerBtn.imagePosition = .imageLeading
        headerBtn.imageHugsTitle = true
        headerBtn.lineBreakMode = .byTruncatingTail
        headerBtn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        let headReq = entry.info.pendingRequests.first
        let hasStructuredQuestions = headReq?.reqKind == .question && !(headReq?.questions.isEmpty ?? true)
        // A picker question (`agent.answer`) only where there is no request to decide: Antigravity has none.
        let pickerPolicy = headReq == nil ? answerPolicy(for: entry) : nil
        if pickerPolicy == nil { answerViews[cardKey] = nil }
        pickerHeadlines[cardKey] = nil
        pickerPositions[cardKey] = nil
        if let req = headReq {
            rawFullText = req.question
        } else if let pickerPolicy {
            rawFullText = pickerPolicy.prompt
        } else {
            rawFullText = entry.info.headline ?? entry.info.message ?? entry.info.shownState.label
        }
        let fullText = DiffText.display(rawFullText)

        // A step past the questions listed has no question to show: just its position, no empty row.
        let noPickerQuestion = pickerPolicy != nil && fullText.isEmpty
        if !hasStructuredQuestions {
            if let position = pickerPolicy?.positionText {
                // Which of the picker's questions the headline is (`agent.answer.steps`).
                let caption = NSTextField(labelWithString: position)
                caption.font = .systemFont(ofSize: 10.5, weight: .medium)
                caption.textColor = .secondaryLabelColor
                bodyStack.addArrangedSubview(caption)
                pickerPositions[cardKey] = caption
            }
        }
        if !hasStructuredQuestions, !noPickerQuestion {
            let headline = NSTextField(wrappingLabelWithString: fullText)
            headline.font = entry.info.pendingRequests.isEmpty || headReq?.reqKind == .plan
                ? .systemFont(ofSize: 11.5, weight: headReq?.reqKind == .plan ? .medium : .regular)
                : .monospacedSystemFont(ofSize: 11, weight: .regular)
            headline.textColor = .labelColor
            headline.maximumNumberOfLines = expanded ? 0 : 2
            headline.lineBreakMode = .byTruncatingTail
            if pickerPolicy != nil {
                // The question the options answer: it wraps (a tail-truncating label is one line however
                // many it may take), to four lines before "Show More".
                headline.maximumNumberOfLines = expanded ? 0 : Self.pickerQuestionLines
                headline.lineBreakMode = .byWordWrapping
                headline.cell?.truncatesLastVisibleLine = true
                headline.toolTip = fullText
            }
            headline.isSelectable = true
            bodyStack.addArrangedSubview(headline)
            if pickerPolicy != nil {
                headline.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
                pickerHeadlines[cardKey] = headline
            }

            // A picker question gets "Show More" only when it takes more lines than the card shows, measured
            // at the width the card gives its text.
            let pickerQuestionIsCut = pickerPolicy != nil
                && Self.lineCount(of: fullText, font: headline.font, width: cardTextWidth) > Self.pickerQuestionLines
            if pickerPolicy != nil ? pickerQuestionIsCut : (fullText.count > 70 || fullText.contains("\n")) {
                let collapsedTitle = pickerPolicy != nil ? "Show More" : "Expand Command…"
                let expandBtn = NSButton(title: expanded ? "Show Less" : collapsedTitle, target: nil, action: nil)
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
        }

        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.spacing = 6

        let store = app?.connections[entry.machine]?.store
        let canDecide = store?.features.contains(.agentDecide) == true

        if let req = headReq, canDecide {
            let canAct = guards[cardKey]?.canDecide(requestID: req.id) ?? false
            switch req.reqKind {
            case .question where !req.questions.isEmpty:
                buildStructuredQuestionCard(cardKey: cardKey, entry: entry, request: req, canAct: canAct, into: bodyStack)
            case .plan:
                let approveBtn = NSButton(title: "Approve Plan", target: nil, action: nil)
                approveBtn.bezelStyle = .rounded
                approveBtn.controlSize = .small
                approveBtn.bezelColor = .controlAccentColor
                approveBtn.isEnabled = canAct
                approveBtn.onClick { [weak self] in
                    _ = self?.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .allow, message: nil)
                }

                let feedbackField = NSTextField(string: "")
                feedbackField.placeholderString = "Changes requested for the plan…"
                feedbackField.controlSize = .small
                feedbackField.font = .systemFont(ofSize: 11)
                feedbackField.delegate = self
                feedbackField.isHidden = true

                let submitChanges: () -> Void = { [weak self, weak feedbackField] in
                    guard let self, let field = feedbackField else { return }
                    let msg = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.view.window?.makeFirstResponder(nil)
                    _ = self.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .deny, message: msg.isEmpty ? nil : msg)
                }
                fieldSubmitHandlers[ObjectIdentifier(feedbackField)] = submitChanges

                let changesBtn = NSButton(title: "Request Changes…", target: nil, action: nil)
                changesBtn.bezelStyle = .rounded
                changesBtn.controlSize = .small
                changesBtn.isEnabled = canAct
                changesBtn.onClick { [weak feedbackField] in
                    guard let field = feedbackField else { return }
                    if field.isHidden {
                        field.isHidden = false
                        field.window?.makeFirstResponder(field)
                    } else {
                        submitChanges()
                    }
                }

                actionRow.addArrangedSubview(approveBtn)
                actionRow.addArrangedSubview(changesBtn)
                bodyStack.addArrangedSubview(actionRow)
                bodyStack.addArrangedSubview(feedbackField)
                feedbackField.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

            case .permission, .question:
                let allowBtn = NSButton(title: "Allow", target: nil, action: nil)
                allowBtn.bezelStyle = .rounded
                allowBtn.controlSize = .small
                allowBtn.isEnabled = canAct
                allowBtn.onClick { [weak self] in _ = self?.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .allow, message: nil) }

                let denyBtn = NSButton(title: "Deny", target: nil, action: nil)
                denyBtn.bezelStyle = .rounded
                denyBtn.controlSize = .small
                denyBtn.isEnabled = canAct
                denyBtn.onClick { [weak self] in _ = self?.performDecision(cardKey: cardKey, entry: entry, request: req, decision: .deny, message: nil) }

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
            }
        } else if let policy = pickerPolicy {
            // An Antigravity picker question (`agent.answer`): the options as the picker lists them, Write-in
            // and Skip, or read-only with Open Pane. Never a chip or a reply field: typed text would land on
            // whichever line the picker highlights. Not Resolve either: the question is still up.
            addAnswerView(policy, cardKey: cardKey, entry: entry, into: bodyStack)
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

    // MARK: Picker questions (`agent.answer`)

    /// How the entry's picker question may be answered; nil unless its agent holds one (an Antigravity
    /// without `questions`, as an older daemon reports it, is nil and keeps today's reply field).
    private func answerPolicy(for entry: AgentEntry) -> AgentAnswerPolicy? {
        guard let app else { return nil }
        return app.agentAnswers.policy(for: entry.info, machine: entry.machine, pane: entry.pane,
                                       canAnswer: app.canAnswerQuestions(on: entry.machine),
                                       steps: app.canAnswerSteps(on: entry.machine))
    }

    /// What a card's `DecisionGuard` is keyed by while its question can be answered from here; nil for a
    /// view-only question, which has nothing to settle. With `agent.answer.steps` it is the step's
    /// (`AgentAnswerTarget.settleID`), so every new step settles again; without, the question's id.
    static func answerGuardID(_ policy: AgentAnswerPolicy) -> String? {
        guard policy.canAnswer else { return nil }
        return policy.answerTarget?.settleID
    }

    static func answerGuardID(question: String) -> String { "answer:" + question }

    private func addAnswerView(_ policy: AgentAnswerPolicy, cardKey: String, entry: AgentEntry, into bodyStack: NSStackView) {
        guard let app else { return }
        let key = PaneKey(machine: entry.machine, pane: entry.pane)
        let settled = Self.answerGuardID(policy).map { guards[cardKey]?.canDecide(requestID: $0) ?? false } ?? false
        let answerView = answerViews[cardKey] ?? AgentAnswerView()
        answerViews[cardKey] = answerView
        answerView.translatesAutoresizingMaskIntoConstraints = false
        answerView.configure(policy: policy, enabled: settled, sending: app.agentAnswers.isSending(for: key),
                             failure: app.agentAnswers.failure(for: key), style: .card, agentName: entry.info.shortKindName)
        answerView.onAnswer = { [weak self] target, answer in
            _ = self?.performQuestionAnswer(cardKey: cardKey, entry: entry, target: target, answer)
        }
        answerView.onOpenPane = { [weak self] in
            self?.app?.openAgent(machine: entry.machine, pane: entry.pane)
            self?.app?.menuBarController?.closePopover()
        }
        // The Write-in field answers to the popover, as its other fields do: Return submits through
        // `fieldSubmitHandlers`, Esc gives the keyboard back, and a reload waits while it is typed in.
        // Return sends as Send does (`sendWriteIn`: cleaned, within the limit, through `onAnswer`).
        if let field = answerView.writeInField {
            field.delegate = self
            fieldSubmitHandlers[ObjectIdentifier(field)] = { [weak answerView] in
                _ = answerView?.sendWriteIn()
            }
        }
        bodyStack.addArrangedSubview(answerView)
        answerView.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
    }

    /// Sends one answer for the card's picker question (`AppDelegate.answerQuestion`), once the card's
    /// 0.5 s settle has passed for `target` (the question, or its step) and no answer for that Pane is on
    /// its way. Returns whether one is on its way now: the app's tracker still refuses a question (or
    /// step) already answered or refused. The only second send is the app's one retry after `busy`.
    @discardableResult
    func performQuestionAnswer(cardKey: String, entry: AgentEntry, target: AgentAnswerTarget, _ answer: AgentAnswer,
                               now: Date = Date()) -> Bool {
        guard let app else { return false }
        guard guards[cardKey]?.canDecide(requestID: target.settleID, at: now) == true else { return false }
        let key = PaneKey(machine: entry.machine, pane: entry.pane)
        guard !app.agentAnswers.isSending(for: key) else { return false }
        if case .text = answer {
            // The draft has gone: let a reload that waited on the typing through.
            view.window?.makeFirstResponder(nil)
        }
        app.answerQuestion(machine: entry.machine, pane: entry.pane, target: target, answer)
        // On its way now, unless the app refused it (answered or refused before, or a daemon without it).
        let sent = app.agentAnswers.isSending(for: key)
        if pendingReload {
            pendingReload = false
            reload(force: true)
        }
        return sent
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
    /// Optional structured-answer callback override (tests inspect `answers` without a live backend).
    var onAnswer: ((MachineKey, PaneID, String, [String: String]) -> Void)?

    private func buildStructuredQuestionCard(cardKey: String, entry: AgentEntry, request req: PermissionRequest,
                                             canAct: Bool, into bodyStack: NSStackView) {
        var draft = questionDrafts[cardKey] ?? QuestionDraft(requestID: req.id)
        if draft.requestID != req.id { draft = QuestionDraft(requestID: req.id) }
        if draft.step >= req.questions.count { draft.step = 0 }
        questionDrafts[cardKey] = draft

        let total = req.questions.count
        let q = req.questions[draft.step]
        let isMultiQuestion = total > 1
        let isLastQuestion = draft.step == total - 1

        let headerPrefix = q.header.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : DiffText.display($0) }
        let stepPrefix = isMultiQuestion ? "[\(draft.step + 1) of \(total)] " : ""
        let qTitle = stepPrefix + (headerPrefix.map { "\($0): " } ?? "") + DiffText.display(q.question)

        let questionLabel = NSTextField(wrappingLabelWithString: qTitle)
        questionLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        questionLabel.textColor = .labelColor
        questionLabel.isSelectable = true
        bodyStack.addArrangedSubview(questionLabel)

        let selectedMulti = draft.multi[q.question] ?? []
        let singleSelected = draft.answers[q.question]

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
                btn.font = .systemFont(ofSize: 11.5, weight: .medium)
                btn.state = selectedMulti.contains(option.label) ? .on : .off
                btn.isEnabled = canAct
                btn.onClick { [weak self] in
                    guard let self else { return }
                    var d = self.questionDrafts[cardKey] ?? QuestionDraft(requestID: req.id)
                    var set = d.multi[q.question] ?? []
                    if set.contains(option.label) { set.remove(option.label) } else { set.insert(option.label) }
                    d.multi[q.question] = set
                    let ordered = q.options.map(\.label).filter { set.contains($0) }
                    if ordered.isEmpty { d.answers.removeValue(forKey: q.question) }
                    else { d.answers[q.question] = ordered.joined(separator: ", ") }
                    self.questionDrafts[cardKey] = d
                    self.reload(force: true)
                }
            } else {
                btn = NSButton(title: safeLabel, target: nil, action: nil)
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                btn.isEnabled = canAct
                if singleSelected == option.label { btn.bezelColor = .controlAccentColor }
                btn.onClick { [weak self] in
                    guard let self else { return }
                    var d = self.questionDrafts[cardKey] ?? QuestionDraft(requestID: req.id)
                    d.answers[q.question] = option.label
                    if total == 1 {
                        self.questionDrafts[cardKey] = d
                        _ = self.performAnswer(cardKey: cardKey, entry: entry, request: req, answers: d.answers)
                    } else if d.step + 1 < total {
                        d.step += 1
                        self.questionDrafts[cardKey] = d
                        self.reload(force: true)
                    } else {
                        self.questionDrafts[cardKey] = d
                        let allAnswered = req.questions.allSatisfy { !(d.answers[$0.question] ?? "").isEmpty }
                        if allAnswered {
                            _ = self.performAnswer(cardKey: cardKey, entry: entry, request: req, answers: d.answers)
                        } else {
                            self.reload(force: true)
                        }
                    }
                }
            }
            optStack.addArrangedSubview(btn)
            if let desc = option.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                let descLabel = NSTextField(wrappingLabelWithString: DiffText.display(desc))
                descLabel.font = .systemFont(ofSize: 10.5)
                descLabel.textColor = .secondaryLabelColor
                optStack.addArrangedSubview(descLabel)
            }
            bodyStack.addArrangedSubview(optStack)
        }

        // Inline "Other…" free-text input
        let otherField = NSTextField(string: "")
        otherField.placeholderString = "Other…"
        otherField.controlSize = .small
        otherField.font = .systemFont(ofSize: 11)
        otherField.delegate = self

        let submitOther: () -> Void = { [weak self, weak otherField] in
            guard let self, let field = otherField else { return }
            let custom = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !custom.isEmpty else { return }
            var d = self.questionDrafts[cardKey] ?? QuestionDraft(requestID: req.id)
            if q.multiSelect, let prev = d.answers[q.question], !prev.isEmpty {
                d.answers[q.question] = "\(prev), \(custom)"
            } else {
                d.answers[q.question] = custom
            }
            field.stringValue = ""
            self.view.window?.makeFirstResponder(nil)
            if d.step + 1 < total {
                d.step += 1
                self.questionDrafts[cardKey] = d
                self.reload(force: true)
            } else {
                self.questionDrafts[cardKey] = d
                _ = self.performAnswer(cardKey: cardKey, entry: entry, request: req, answers: d.answers)
            }
        }
        fieldSubmitHandlers[ObjectIdentifier(otherField)] = submitOther

        let otherBtn = NSButton(title: (isMultiQuestion && !isLastQuestion) ? "Next" : "Send", target: nil, action: nil)
        otherBtn.bezelStyle = .rounded
        otherBtn.controlSize = .small
        otherBtn.isEnabled = canAct
        otherBtn.onClick { submitOther() }

        let otherRow = NSStackView(views: [otherField, otherBtn])
        otherRow.orientation = .horizontal
        otherRow.spacing = 6
        bodyStack.addArrangedSubview(otherRow)
        otherRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        // Multi-question navigation & multi-select Submit row
        if isMultiQuestion || q.multiSelect {
            let navRow = NSStackView()
            navRow.orientation = .horizontal
            navRow.spacing = 6
            if isMultiQuestion {
                let backBtn = NSButton(title: "Back", target: nil, action: nil)
                backBtn.bezelStyle = .rounded
                backBtn.controlSize = .small
                backBtn.isEnabled = draft.step > 0
                backBtn.onClick { [weak self] in
                    guard let self else { return }
                    var d = self.questionDrafts[cardKey] ?? QuestionDraft(requestID: req.id)
                    d.step = max(0, d.step - 1)
                    self.questionDrafts[cardKey] = d
                    self.reload(force: true)
                }
                navRow.addArrangedSubview(backBtn)

                if !isLastQuestion {
                    let nextBtn = NSButton(title: "Next", target: nil, action: nil)
                    nextBtn.bezelStyle = .rounded
                    nextBtn.controlSize = .small
                    nextBtn.onClick { [weak self] in
                        guard let self else { return }
                        var d = self.questionDrafts[cardKey] ?? QuestionDraft(requestID: req.id)
                        d.step = min(total - 1, d.step + 1)
                        self.questionDrafts[cardKey] = d
                        self.reload(force: true)
                    }
                    navRow.addArrangedSubview(nextBtn)
                }
            }
            let submitBtn = NSButton(title: "Submit", target: nil, action: nil)
            submitBtn.bezelStyle = .rounded
            submitBtn.controlSize = .small
            submitBtn.bezelColor = .controlAccentColor
            submitBtn.isEnabled = canAct && !draft.answers.isEmpty
            submitBtn.onClick { [weak self] in
                guard let self else { return }
                let d = self.questionDrafts[cardKey] ?? QuestionDraft(requestID: req.id)
                _ = self.performAnswer(cardKey: cardKey, entry: entry, request: req, answers: d.answers)
            }
            navRow.addArrangedSubview(submitBtn)
            bodyStack.addArrangedSubview(navRow)
        }
    }

    @discardableResult
    func performAnswer(cardKey: String, entry: AgentEntry, request: PermissionRequest,
                       answers: [String: String], now: Date = Date()) -> Bool {
        let nonEmpty = answers.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        var guardState = guards[cardKey] ?? DecisionGuard()
        guard guardState.beginDecision(requestID: request.id, decision: .allow, now: now) else { return false }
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
        if let onAnswer {
            onAnswer(entry.machine, entry.pane, requestID, nonEmpty)
        } else {
            app?.decide(machine: entry.machine, pane: entry.pane, request: requestID, .allow, answers: nonEmpty)
        }
        reload(force: true)
        return true
    }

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
