import AppKit
import ClothoKit

// Contextual Turn Review Drawer (`⇧⌘B` or "Review…" on any Activity Turn Card):
// Displays the agent's latest (or selected) turn in full — prompt, elapsed duration, diff delta badge,
// grouped tool pills, sanitized `SafeMarkdown` reply (selectable, with clickable http/https-only links),
// Copy Summary, clickable changed files (jumping straight to `ChangesDiffView`), and an inline
// follow-up prompt bar sending directly to the pane via `pane.keys`.

@MainActor
final class TurnReviewDrawerView: NSView, NSTextFieldDelegate {
    let headerTitle = NSTextField(labelWithString: "Turn Review")
    let metaLabel = NSTextField(labelWithString: "")
    let promptLabel = NSTextField(wrappingLabelWithString: "")
    let pillsStack = NSStackView()
    let replyScroll = NSScrollView()
    let replyTextView = NSTextView()
    let filesHeading = NSTextField(labelWithString: "CHANGED FILES")
    let filesStack = NSStackView()
    let followUpField = NSTextField()
    private(set) var copySummaryButton: NSButton!
    private(set) var currentCard: BriefingTurnCard?

    var onClose: (() -> Void)?
    var onCopySummary: ((String) -> Void)?
    var onOpenChangedFile: ((String) -> Void)?
    var onSendFollowUp: ((String) -> Void)?

    static var drawerWidth: CGFloat { s(440) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityIdentifier("TurnReviewDrawer")
        setAccessibilityLabel("Turn Review Drawer")

        headerTitle.font = .systemFont(ofSize: s(14), weight: .semibold)
        headerTitle.textColor = Theme.foreground

        metaLabel.font = .monospacedDigitSystemFont(ofSize: s(11), weight: .regular)
        metaLabel.textColor = Theme.dimText
        metaLabel.lineBreakMode = .byTruncatingTail

        copySummaryButton = ClosureButton(title: "Copy Summary") { [weak self] in
            guard let self, let turn = currentCard?.turn else { return }
            onCopySummary?(AgentBriefingStore.copyableSummary(for: turn))
        }
        copySummaryButton.bezelStyle = .inline
        copySummaryButton.isBordered = false
        copySummaryButton.attributedTitle = NSAttributedString(string: "Copy Summary", attributes: [
            .font: NSFont.systemFont(ofSize: s(11), weight: .medium),
            .foregroundColor: Theme.accent,
        ])

        let closeBtn = QuietButton(symbol: "xmark", label: "Close Turn Review", pointSize: s(11)) { [weak self] in
            self?.onClose?()
        }
        closeBtn.toolTip = "Close Turn Review (Esc or ⇧⌘B)"

        let headerRow = NSStackView(views: [headerTitle, NSView(), copySummaryButton, closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = s(8)

        promptLabel.font = .systemFont(ofSize: s(12), weight: .medium)
        promptLabel.textColor = Theme.foreground
        promptLabel.isSelectable = true
        promptLabel.allowsEditingTextAttributes = false
        promptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pillsStack.orientation = .horizontal
        pillsStack.spacing = s(6)

        replyTextView.isEditable = false
        replyTextView.isSelectable = true
        replyTextView.drawsBackground = false
        replyTextView.textContainerInset = NSSize(width: s(2), height: s(4))
        replyTextView.isVerticallyResizable = true
        replyTextView.isHorizontallyResizable = false
        replyTextView.autoresizingMask = [.width]
        replyTextView.textContainer?.widthTracksTextView = true
        replyScroll.documentView = replyTextView
        replyScroll.hasVerticalScroller = true
        replyScroll.drawsBackground = false
        replyScroll.borderType = .noBorder

        filesHeading.font = .systemFont(ofSize: s(10), weight: .semibold)
        filesHeading.textColor = Theme.dimText
        filesStack.orientation = .vertical
        filesStack.alignment = .leading
        filesStack.spacing = s(3)

        followUpField.placeholderString = "Send follow-up prompt to agent… (↩)"
        followUpField.font = .systemFont(ofSize: s(12))
        followUpField.delegate = self

        let sendBtn = ClosureButton(title: "Send") { [weak self] in self?.submitFollowUp() }
        sendBtn.bezelStyle = .rounded
        sendBtn.controlSize = .small

        let followRow = NSStackView(views: [followUpField, sendBtn])
        followRow.orientation = .horizontal
        followRow.spacing = s(6)

        let leftRule = NSBox()
        leftRule.boxType = .custom
        leftRule.borderWidth = 0
        leftRule.fillColor = Theme.divider
        leftRule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leftRule)

        let body = NSStackView(views: [headerRow, metaLabel, promptLabel, pillsStack, replyScroll, filesHeading, filesStack, followRow])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = s(8)
        body.edgeInsets = NSEdgeInsets(top: s(12), left: s(14), bottom: s(12), right: s(14))
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)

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
            promptLabel.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            replyScroll.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            replyScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: s(120)),
            filesStack.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            followRow.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -s(28)),
            closeBtn.widthAnchor.constraint(equalToConstant: s(20)),
            closeBtn.heightAnchor.constraint(equalToConstant: s(20)),
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyColors() {
        withAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.25
            layer?.shadowRadius = 14
            layer?.shadowOffset = CGSize(width: -2, height: 0)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        if let card = currentCard {
            replyTextView.textStorage?.setAttributedString(Self.attributedReply(from: card.replyBlocks))
        }
    }

    /// Populates the drawer with a `BriefingTurnCard`, agent title, and optional fallback changed file paths.
    func show(card: BriefingTurnCard?, agentTitle: String, changedPaths: [String]) {
        currentCard = card
        headerTitle.stringValue = agentTitle.isEmpty ? "Turn Review" : "\(agentTitle) · Turn Review"
        copySummaryButton.isEnabled = card != nil

        for view in pillsStack.arrangedSubviews {
            pillsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for view in filesStack.arrangedSubviews {
            filesStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if let card {
            let stateText = AgentInfo.State(rawValue: card.turn.state)?.label ?? card.turn.state.capitalized
            var meta: [String] = [card.isActive ? "In progress" : stateText]
            if let dur = card.durationText { meta.append(dur) }
            if let badge = card.diffBadge { meta.append(badge) }
            metaLabel.stringValue = meta.joined(separator: " · ")

            if let prompt = card.promptText, !prompt.isEmpty {
                promptLabel.stringValue = prompt
                promptLabel.isHidden = false
            } else {
                promptLabel.stringValue = ""
                promptLabel.isHidden = true
            }

            pillsStack.isHidden = card.toolPills.isEmpty
            for pill in card.toolPills.prefix(6) {
                let chip = NSTextField(labelWithString: " \(pill.label) ")
                chip.font = .monospacedSystemFont(ofSize: s(10), weight: .medium)
                chip.textColor = pill.failures > 0 ? Theme.danger : Theme.secondaryText
                chip.wantsLayer = true
                chip.layer?.cornerRadius = s(4)
                chip.layer?.backgroundColor = (pill.failures > 0 ? Theme.danger.withAlphaComponent(0.14) : Theme.pill).cgColor
                pillsStack.addArrangedSubview(chip)
            }

            if card.replyBlocks.isEmpty {
                replyTextView.textStorage?.setAttributedString(NSAttributedString(string: "No summary recorded for this turn.", attributes: [
                    .font: NSFont.systemFont(ofSize: s(12)),
                    .foregroundColor: Theme.dimText,
                ]))
            } else {
                replyTextView.textStorage?.setAttributedString(Self.attributedReply(from: card.replyBlocks))
            }
        } else {
            metaLabel.stringValue = "No structured turns recorded yet"
            promptLabel.stringValue = ""
            promptLabel.isHidden = true
            pillsStack.isHidden = true
            replyTextView.textStorage?.setAttributedString(NSAttributedString(string: "Run an agent turn on a clothod 0.1.35+ machine to inspect full turn cards, tool pills, and diffs here.", attributes: [
                .font: NSFont.systemFont(ofSize: s(12)),
                .foregroundColor: Theme.dimText,
            ]))
        }

        let paths = (card?.turn.diffDelta?.paths.isEmpty == false ? card!.turn.diffDelta!.paths : changedPaths)
        filesHeading.isHidden = paths.isEmpty
        filesStack.isHidden = paths.isEmpty
        for rawPath in paths.prefix(8) {
            let safePath = DiffText.display(rawPath)
            let button = ClosureButton(title: safePath) { [weak self] in
                self?.onOpenChangedFile?(rawPath)
            }
            button.bezelStyle = .inline
            button.isBordered = false
            button.attributedTitle = NSAttributedString(string: safePath, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: s(11), weight: .regular),
                .foregroundColor: Theme.accent,
            ])
            button.toolTip = "Open diff for \(safePath)"
            filesStack.addArrangedSubview(button)
        }
    }

    /// Renders `SafeMarkdown.Block` arrays into a native selectable `NSAttributedString` (http/https links only).
    static func attributedReply(from blocks: [SafeMarkdown.Block]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let baseFont = NSFont.systemFont(ofSize: s(12))
        let boldFont = NSFont.systemFont(ofSize: s(12), weight: .semibold)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let codeFont = NSFont.monospacedSystemFont(ofSize: s(11), weight: .regular)

        func appendInlines(_ inlines: [SafeMarkdown.Inline], font: NSFont = baseFont, color: NSColor = Theme.foreground) {
            for inline in inlines {
                switch inline {
                case let .text(text):
                    out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
                case let .bold(text):
                    out.append(NSAttributedString(string: text, attributes: [.font: boldFont, .foregroundColor: color]))
                case let .italic(text):
                    out.append(NSAttributedString(string: text, attributes: [.font: italicFont, .foregroundColor: color]))
                case let .code(text):
                    out.append(NSAttributedString(string: text, attributes: [
                        .font: codeFont,
                        .foregroundColor: Theme.foreground,
                        .backgroundColor: Theme.pill,
                    ]))
                case let .link(label, url):
                    var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: url != nil ? Theme.accent : color]
                    if let url { attrs[.link] = url }
                    out.append(NSAttributedString(string: label, attributes: attrs))
                }
            }
        }

        for (index, block) in blocks.enumerated() {
            if index > 0 { out.append(NSAttributedString(string: "\n\n", attributes: [.font: baseFont])) }
            switch block {
            case let .heading(level, inlines):
                let size = level <= 1 ? s(14) : level == 2 ? s(13) : s(12.5)
                appendInlines(inlines, font: .systemFont(ofSize: size, weight: .semibold), color: Theme.foreground)
            case let .paragraph(inlines):
                appendInlines(inlines)
            case let .quote(inlines):
                out.append(NSAttributedString(string: "▎ ", attributes: [.font: baseFont, .foregroundColor: Theme.dimText]))
                appendInlines(inlines, color: Theme.secondaryText)
            case let .codeBlock(_, code):
                out.append(NSAttributedString(string: code, attributes: [
                    .font: codeFont,
                    .foregroundColor: Theme.foreground,
                    .backgroundColor: Theme.pill.withAlphaComponent(0.65),
                ]))
            case let .bulletList(items):
                for (i, item) in items.enumerated() {
                    if i > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont])) }
                    out.append(NSAttributedString(string: "• ", attributes: [.font: baseFont, .foregroundColor: Theme.dimText]))
                    appendInlines(item)
                }
            case let .orderedList(items):
                for (i, item) in items.enumerated() {
                    if i > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont])) }
                    out.append(NSAttributedString(string: "\(item.number). ", attributes: [.font: baseFont, .foregroundColor: Theme.dimText]))
                    appendInlines(item.inlines)
                }
            }
        }
        return out
    }

    func focusFollowUp() {
        window?.makeFirstResponder(followUpField)
    }

    private func submitFollowUp() {
        let text = followUpField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        followUpField.stringValue = ""
        onSendFollowUp?(text)
    }

    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { onClose?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onClose?() } else { super.keyDown(with: event) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            submitFollowUp()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onClose?()
            return true
        }
        return false
    }
}

extension AppDelegate {
    var isTurnReviewDrawerShown: Bool { turnReviewDrawer != nil && turnReviewDrawer?.isHidden == false }

    /// Live `agent.turn` event from a daemon (clothod 0.1.35): updates Activity Turn Cards and the Turn Review Drawer.
    func agentTurnArrived(machine: MachineKey, pane: PaneID, turn: AgentTurn) {
        fileSidebar?.activityView.applyLiveTurn(turn, machine: machine, pane: pane)
        if isTurnReviewDrawerShown, machine == focusedMachine, pane == focusedPaneID {
            refreshTurnReviewDrawerIfShown()
        }
    }

    /// `⇧⌘B`: Toggles the contextual Turn Review Drawer for the focused pane's latest turn.
    @objc func toggleTurnReviewDrawer(_ sender: Any?) {
        uncoverWindow()
        if isTurnReviewDrawerShown {
            closeTurnReviewDrawer()
        } else {
            openTurnReviewDrawer(turn: nil)
        }
    }

    /// Opens the Turn Review Drawer showing `turn` (or fetching the latest turn of the focused pane).
    func openTurnReviewDrawer(turn: AgentTurn?) {
        uncoverWindow()
        let drawer: TurnReviewDrawerView
        if let existing = turnReviewDrawer {
            drawer = existing
        } else {
            drawer = TurnReviewDrawerView()
            drawer.translatesAutoresizingMaskIntoConstraints = false
            drawer.onClose = { [weak self] in self?.closeTurnReviewDrawer() }
            drawer.onCopySummary = { text in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            drawer.onOpenChangedFile = { [weak self] rawPath in
                self?.openChangedFileFromTurnReview(rawPath)
            }
            drawer.onSendFollowUp = { [weak self] text in
                guard let self, let pane = focusedPaneID else { return }
                reply(machine: focusedMachine, pane: pane, text: text, keys: ["enter"])
                closeTurnReviewDrawer()
            }
            container.addSubview(drawer)
            NSLayoutConstraint.activate([
                drawer.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
                drawer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                drawer.trailingAnchor.constraint(equalTo: splitView.trailingAnchor),
                drawer.widthAnchor.constraint(equalToConstant: TurnReviewDrawerView.drawerWidth),
            ])
            turnReviewDrawer = drawer
        }
        drawer.isHidden = false
        let pane = store.focusedPane
        let paneKey = pane.map { PaneKey(machine: focusedMachine, pane: $0.id) }
        let agentName = pane?.agent?.kindName ?? ""
        let osc = pane?.agent?.isOscSourced == true
        let changedPaths = currentChangedFilePaths()
        let initialCard: BriefingTurnCard?
        if let turn {
            initialCard = BriefingTurnCard(turn: turn, plainTextOnly: osc)
            turnReviewState = paneKey.map { ($0, turn.turnId, initialCard) }
        } else if let paneKey,
                  let latest = fileSidebar?.activityView.briefingStore.latestTurn,
                  fileSidebar?.activityView.target?.key == paneKey {
            initialCard = BriefingTurnCard(turn: latest, plainTextOnly: osc)
            turnReviewState = (paneKey, nil, initialCard)
        } else {
            initialCard = nil
            turnReviewState = paneKey.map { ($0, nil, nil) }
        }
        drawer.show(card: initialCard, agentTitle: agentName, changedPaths: changedPaths)
        // Fetch full turns (including `full_reply`) in the background when supported.
        if let paneKey, store.features.contains(.agentTurns) {
            let requestedPinnedID = turn?.turnId
            let backend = store.backend
            Task { @MainActor [weak self] in
                guard let result = try? await backend.agentTurns(paneKey.pane, limit: 10, sinceTurn: nil),
                      let self, isTurnReviewDrawerShown,
                      turnReviewState?.paneKey == paneKey,
                      turnReviewState?.pinnedTurnID == requestedPinnedID else { return }
                let chosen = requestedPinnedID.flatMap { pid in result.turns.first { $0.turnId == pid } }
                    ?? (requestedPinnedID == nil ? (result.active ?? result.turns.last) : nil)
                let resolvedCard = chosen.map {
                    BriefingTurnCard(turn: $0, isActive: result.active?.turnId == $0.turnId, plainTextOnly: osc)
                } ?? turnReviewState?.card
                turnReviewState?.card = resolvedCard
                turnReviewDrawer?.show(card: resolvedCard, agentTitle: agentName, changedPaths: currentChangedFilePaths())
            }
        }
        window.makeFirstResponder(drawer)
    }

    func closeTurnReviewDrawer() {
        turnReviewState = nil
        guard let drawer = turnReviewDrawer, !drawer.isHidden else { return }
        drawer.isHidden = true
        returnKeyboardToPanes()
    }

    func refreshTurnReviewDrawerIfShown() {
        guard isTurnReviewDrawerShown else { return }
        let pane = store.focusedPane
        let currentKey = pane.map { PaneKey(machine: focusedMachine, pane: $0.id) }
        if currentKey != turnReviewState?.paneKey {
            openTurnReviewDrawer(turn: nil)
            return
        }
        let agentName = pane?.agent?.kindName ?? ""
        let osc = pane?.agent?.isOscSourced == true
        // Update from the Activity briefing store only when it matches the current pane, never
        // wiping an already-fetched turn to nil (e.g. when the right inspector is closed) and
        // never overwriting a pinned historical turn with a different turn.
        if let currentKey,
           fileSidebar?.activityView.target?.key == currentKey,
           let briefing = fileSidebar?.activityView.briefingStore {
            let cards = briefing.cards(plainTextOnly: osc)
            let existingCard = turnReviewState?.card
            if let pinnedID = turnReviewState?.pinnedTurnID {
                if let matching = cards.first(where: { $0.turn.turnId == pinnedID }) {
                    turnReviewState?.card = Self.mergedTurnCard(existing: existingCard, incoming: matching, plainTextOnly: osc)
                }
            } else if let latestTurn = briefing.latestTurn {
                let candidate = cards.first(where: { $0.turn.turnId == latestTurn.turnId })
                    ?? BriefingTurnCard(turn: latestTurn, isActive: briefing.activeTurn?.turnId == latestTurn.turnId, plainTextOnly: osc)
                turnReviewState?.card = Self.mergedTurnCard(existing: existingCard, incoming: candidate, plainTextOnly: osc)
            }
        }
        turnReviewDrawer?.show(
            card: turnReviewState?.card,
            agentTitle: agentName,
            changedPaths: currentChangedFilePaths()
        )
    }

    /// Merges an incoming live/summary turn card with an existing fetched card so a lightweight
    /// summary never strips an already-loaded `fullReply` or `tools` list for the same turn.
    private static func mergedTurnCard(existing: BriefingTurnCard?, incoming: BriefingTurnCard, plainTextOnly: Bool) -> BriefingTurnCard {
        guard let existing, existing.turn.turnId == incoming.turn.turnId else { return incoming }
        var turn = incoming.turn
        if (turn.fullReply == nil || turn.fullReply?.isEmpty == true), let existingFull = existing.turn.fullReply {
            turn.fullReply = existingFull
        }
        if turn.tools.isEmpty && !existing.turn.tools.isEmpty {
            turn.tools = existing.turn.tools
        }
        if turn.prompt == nil { turn.prompt = existing.turn.prompt }
        return BriefingTurnCard(turn: turn, isActive: incoming.isActive, plainTextOnly: plainTextOnly)
    }

    private func currentChangedFilePaths() -> [String] {
        guard case let .loaded(changes) = changesModel.list else { return [] }
        let uncommitted = changes.uncommitted.files.map(\.path)
        let branch = changes.branchChanges?.files.map(\.path) ?? []
        var seen = Set<String>()
        return (uncommitted + branch).filter { seen.insert($0).inserted }
    }

    private func openChangedFileFromTurnReview(_ rawPath: String) {
        closeTurnReviewDrawer()
        guard case let .loaded(changes) = changesModel.list else {
            showInspector(.changes, takeKeyboard: true)
            return
        }
        if let file = changes.uncommitted.files.first(where: { $0.path == rawPath }) {
            changesModel.select(file, group: .uncommitted)
            openChangesDiff()
            return
        }
        if let file = changes.branchChanges?.files.first(where: { $0.path == rawPath }) {
            changesModel.select(file, group: .branch)
            openChangesDiff()
            return
        }
        showInspector(.changes, takeKeyboard: true)
    }
}
