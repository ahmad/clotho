import AppKit
import ClothoKit

// The inspector's Activity view: structured Turn Cards (`agent.turns`, clothod 0.1.35) showing each turn's
// prompt, elapsed duration, diff delta badge, grouped tool pills, sanitized summary, Copy Summary, and
// Open Turn Review Drawer; falling back cleanly to `agent.history` rows on older daemons or before the
// first structured turn lands.

@MainActor
final class ActivityView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    weak var app: AppDelegate?
    let table = NSTableView()
    let scroll = NSScrollView()
    let message = ChangesMessageView()
    private var historyStore = AgentHistoryStore()
    private(set) var briefingStore = AgentBriefingStore()
    var entries: [AgentHistoryEntry] { historyStore.entries.reversed() }
    var turnCards: [BriefingTurnCard] { briefingStore.cards(newestFirst: true, plainTextOnly: target?.isOscSourced == true) }
    /// True when structured `agent.turns` cards are active (preferred over raw history entries).
    var showsTurnCards: Bool { !turnCards.isEmpty }
    /// The pane shown, and whether it has an agent / supports turns.
    private(set) var target: (key: PaneKey, hasAgent: Bool, canList: Bool, canTurns: Bool, isOscSourced: Bool)?
    private var loading = false
    private var again = false
    private var epoch = 0
    /// Only fetches while it shows.
    var isVisible = false {
        didSet { if isVisible, !oldValue { refresh() } }
    }
    /// Copy callback (overridden in tests).
    var copyText: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static let noAgentWords = "No agent in this pane"
    static let noHistoryWords = "No history yet"

    init(app: AppDelegate?) {
        self.app = app
        super.init(frame: .zero)
        setAccessibilityLabel("Activity")
        let column = NSTableColumn(identifier: .init("entry"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Agent activity")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        for view in [scroll, message] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
        show()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The focused pane now (every sync; cheap when nothing moved).
    func follow(machine: MachineKey, pane: PaneID?, hasAgent: Bool, canList: Bool, canTurns: Bool = false, isOscSourced: Bool = false) {
        let new = pane.map { (key: PaneKey(machine: machine, pane: $0), hasAgent: hasAgent, canList: canList, canTurns: canTurns, isOscSourced: isOscSourced) }
        let moved = new?.key != target?.key
        let changed = moved || new?.hasAgent != target?.hasAgent || new?.canList != target?.canList || new?.canTurns != target?.canTurns || new?.isOscSourced != target?.isOscSourced
        target = new
        guard changed else { return }
        if moved {
            epoch += 1
            historyStore.clear()
            briefingStore.clear()
        }
        show()
        refresh()
    }

    /// The pane's agent did something: the list is read again.
    func agentChanged(machine: MachineKey, pane: PaneID) {
        guard target?.key == PaneKey(machine: machine, pane: pane) else { return }
        refresh()
    }

    /// Applies a live lightweight `agent.turn` event immediately (and fetches full reply when needed).
    func applyLiveTurn(_ turn: AgentTurn, machine: MachineKey, pane: PaneID) {
        guard target?.key == PaneKey(machine: machine, pane: pane) else { return }
        briefingStore.apply(liveTurn: turn, pane: pane)
        show()
        if isVisible, turn.needsFullReplyFetch {
            refresh()
        }
    }

    func refresh() {
        guard isVisible, let target, target.canList, target.hasAgent || !entries.isEmpty || !turnCards.isEmpty,
              let store = app?.connections[target.key.machine]?.store else { return }
        let backend = store.backend
        guard !loading else { return again = true }
        loading = true
        let asked = epoch
        let wantsTurns = target.canTurns
        let wantsHistory = store.features.contains(.agentHistory)
        Task { @MainActor [weak self] in
            var turnsResult: Result<AgentTurnsResult, Error>?
            if wantsTurns {
                do { turnsResult = .success(try await backend.agentTurns(target.key.pane, limit: 30, sinceTurn: nil)) }
                catch { turnsResult = .failure(error) }
            }
            var historyResult: Result<AgentHistory, Error>?
            if wantsHistory {
                do { historyResult = .success(try await backend.agentHistory(target.key.pane, limit: nil, since: nil)) }
                catch { historyResult = .failure(error) }
            }
            guard let self else { return }
            loading = false
            if asked == epoch {
                var loadFailure: String?
                if case let .success(turns) = turnsResult {
                    briefingStore.merge(turns)
                } else if case let .failure(error) = turnsResult {
                    loadFailure = "Couldn't load turns: \(PlainText.oneLine((error as? BackendError)?.message ?? error.localizedDescription))"
                }
                if case let .success(history) = historyResult {
                    historyStore.replace(with: history)
                    loadFailure = nil
                } else if case let .failure(error) = historyResult, !showsTurnCards {
                    loadFailure = "Couldn't load the activity: \(PlainText.oneLine((error as? BackendError)?.message ?? error.localizedDescription))"
                }
                failure = (showsTurnCards || !entries.isEmpty) ? nil : loadFailure
                show()
            }
            if again || asked != epoch {
                again = false
                refresh()
            }
        }
    }

    private var failure: String?

    /// The words in place of the list. Nil: there are turn cards or history entries.
    var words: String? {
        guard let target else { return "No pane is focused." }
        if !target.canList { return "Activity needs a newer clothod on this machine." }
        if showsTurnCards || !entries.isEmpty { return nil }
        if let failure { return failure }
        return target.hasAgent ? Self.noHistoryWords : Self.noAgentWords
    }

    private func show() {
        if let words {
            scroll.isHidden = true
            message.show(words, busy: false)
        } else {
            message.isHidden = true
            scroll.isHidden = false
        }
        table.reloadData()
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        showsTurnCards ? turnCards.count : entries.count
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if showsTurnCards {
            let cards = turnCards
            guard cards.indices.contains(row) else { return nil }
            let card = cards[row]
            return Self.turnCardCell(
                for: card,
                onCopySummary: { [weak self] in
                    self?.copyText(AgentBriefingStore.copyableSummary(for: card.turn))
                },
                onOpenDrawer: { [weak self] in
                    self?.app?.openTurnReviewDrawer(turn: card.turn)
                }
            )
        }
        guard entries.indices.contains(row) else { return nil }
        return Self.cell(for: entries[row])
    }

    /// Renders a structured `BriefingTurnCard` for the Activity inspector: prompt, status/duration/diff badge,
    /// grouped tool pills, sanitized selectable summary, and Copy Summary + Review… actions.
    static func turnCardCell(
        for card: BriefingTurnCard,
        onCopySummary: (() -> Void)? = nil,
        onOpenDrawer: (() -> Void)? = nil
    ) -> NSView {
        let container = NSView()
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = s(8)
        box.layer?.cornerCurve = .continuous
        box.layer?.backgroundColor = Theme.raised.withAlphaComponent(0.65).cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = Theme.divider.cgColor
        box.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(box)

        // Header line: state dot/label + duration + diff badge.
        let parsedState = AgentInfo.State(rawValue: card.turn.state)
        let stateColor = parsedState?.color ?? Theme.dimText
        let stateLabel = NSTextField(labelWithString: card.isActive ? "In progress" : (parsedState?.label ?? card.turn.state.capitalized))
        stateLabel.font = .systemFont(ofSize: s(10.5), weight: .semibold)
        stateLabel.textColor = stateColor

        var metaParts: [String] = []
        if let dur = card.durationText { metaParts.append(dur) }
        if let badge = card.diffBadge { metaParts.append(badge) }
        let metaLabel = NSTextField(labelWithString: metaParts.joined(separator: " · "))
        metaLabel.font = .monospacedDigitSystemFont(ofSize: s(10), weight: .regular)
        metaLabel.textColor = Theme.dimText
        metaLabel.lineBreakMode = .byTruncatingTail

        let headerRow = NSStackView(views: [stateLabel, NSView(), metaLabel])
        headerRow.orientation = .horizontal
        headerRow.spacing = s(6)

        var rows: [NSView] = [headerRow]

        if let prompt = card.promptText {
            let promptField = NSTextField(wrappingLabelWithString: prompt)
            promptField.font = .systemFont(ofSize: s(11.5), weight: .medium)
            promptField.textColor = Theme.foreground
            promptField.isSelectable = true
            promptField.allowsEditingTextAttributes = false
            promptField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rows.append(promptField)
        }

        if !card.toolPills.isEmpty {
            let pillStack = NSStackView()
            pillStack.orientation = .horizontal
            pillStack.spacing = s(4)
            for pill in card.toolPills.prefix(4) {
                let chip = NSTextField(labelWithString: " \(pill.label) ")
                chip.font = .monospacedSystemFont(ofSize: s(9.5), weight: .medium)
                chip.textColor = pill.failures > 0 ? Theme.danger : Theme.secondaryText
                chip.wantsLayer = true
                chip.layer?.cornerRadius = s(4)
                chip.layer?.backgroundColor = (pill.failures > 0 ? Theme.danger.withAlphaComponent(0.14) : Theme.pill).cgColor
                pillStack.addArrangedSubview(chip)
            }
            if card.toolPills.count > 4 {
                let more = NSTextField(labelWithString: "+\(card.toolPills.count - 4)")
                more.font = .systemFont(ofSize: s(9.5))
                more.textColor = Theme.dimText
                pillStack.addArrangedSubview(more)
            }
            rows.append(pillStack)
        }

        let bodyText = card.summaryText ?? SafeMarkdown.plainText(of: card.replyBlocks)
        if !bodyText.isEmpty {
            let body = NSTextField(wrappingLabelWithString: bodyText)
            body.font = .systemFont(ofSize: s(11))
            body.textColor = Theme.secondaryText
            body.isSelectable = true
            body.allowsEditingTextAttributes = false
            body.maximumNumberOfLines = 5
            body.lineBreakMode = .byTruncatingTail
            body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rows.append(body)
        }

        // Action row: Copy Summary + Review…
        var buttons: [NSView] = []
        if let onCopySummary {
            let copyBtn = ClosureButton(title: "Copy Summary", action: onCopySummary)
            copyBtn.bezelStyle = .inline
            copyBtn.isBordered = false
            copyBtn.attributedTitle = NSAttributedString(string: "Copy Summary", attributes: [
                .font: NSFont.systemFont(ofSize: s(10.5), weight: .medium),
                .foregroundColor: Theme.accent,
            ])
            buttons.append(copyBtn)
        }
        if let onOpenDrawer {
            let reviewBtn = ClosureButton(title: "Review…", action: onOpenDrawer)
            reviewBtn.bezelStyle = .inline
            reviewBtn.isBordered = false
            reviewBtn.attributedTitle = NSAttributedString(string: "Review…", attributes: [
                .font: NSFont.systemFont(ofSize: s(10.5), weight: .medium),
                .foregroundColor: Theme.accent,
            ])
            buttons.append(reviewBtn)
        }
        if !buttons.isEmpty {
            let actionRow = NSStackView(views: buttons + [NSView()])
            actionRow.orientation = .horizontal
            actionRow.spacing = s(10)
            rows.append(actionRow)
        }

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = s(4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: container.topAnchor, constant: s(4)),
            box.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -s(4)),
            box.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: s(8)),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -s(8)),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: s(7)),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -s(7)),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: s(8)),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -s(8)),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        container.setAccessibilityElement(true)
        container.setAccessibilityRole(.group)
        let spoken = [card.promptText, card.durationText, card.diffBadge, card.summaryText]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        container.setAccessibilityLabel(spoken.isEmpty ? "Agent turn" : spoken)
        return container
    }

    /// One history entry (fallback when `agent.turns` is absent): symbol, what happened, time, detail.
    static func cell(for entry: AgentHistoryEntry) -> NSView {
        let described = AgentHistoryWindowController.describe(entry)
        let icon = NSImageView(image: NSImage(systemSymbolName: described.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: s(10), weight: .medium)) ?? NSImage())
        icon.contentTintColor = described.color
        let what = NSTextField(labelWithString: described.what)
        what.font = .systemFont(ofSize: s(11.5), weight: .medium)
        what.textColor = Theme.foreground
        what.lineBreakMode = .byTruncatingTail
        what.toolTip = described.what
        what.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let time = NSTextField(labelWithString: AgentHistoryWindowController.time(entry.date))
        time.font = .monospacedDigitSystemFont(ofSize: s(10.5), weight: .regular)
        time.textColor = Theme.dimText
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        let detail = NSTextField(wrappingLabelWithString: described.detail)
        detail.font = .systemFont(ofSize: s(11))
        detail.textColor = Theme.secondaryText
        detail.isSelectable = true
        detail.allowsEditingTextAttributes = false
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.isHidden = described.detail.isEmpty
        let cell = NSView()
        for view in [icon, what, time, detail] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: s(10)),
            icon.widthAnchor.constraint(equalToConstant: s(14)),
            icon.centerYAnchor.constraint(equalTo: what.centerYAnchor),
            what.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: s(6)),
            what.topAnchor.constraint(equalTo: cell.topAnchor, constant: s(6)),
            time.leadingAnchor.constraint(greaterThanOrEqualTo: what.trailingAnchor, constant: s(6)),
            time.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -s(10)),
            time.firstBaselineAnchor.constraint(equalTo: what.firstBaselineAnchor),
            detail.leadingAnchor.constraint(equalTo: what.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -s(10)),
        ])
        if described.detail.isEmpty {
            cell.bottomAnchor.constraint(equalTo: what.bottomAnchor, constant: s(6)).isActive = true
        } else {
            NSLayoutConstraint.activate([
                detail.topAnchor.constraint(equalTo: what.bottomAnchor, constant: s(2)),
                cell.bottomAnchor.constraint(equalTo: detail.bottomAnchor, constant: s(6)),
            ])
        }
        cell.setAccessibilityElement(true)
        cell.setAccessibilityRole(.staticText)
        cell.setAccessibilityLabel([described.what, AgentHistoryWindowController.time(entry.date), described.detail]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        return cell
    }
}
