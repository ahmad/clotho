import AppKit
import ClothoKit

// A changed file's full diff, side by side, in the centre of the window: the old file on the left, the
// new one on the right, with line numbers. It opens from the Changes list (Return or a double-click).
//
// It is a view of this window shown over the pane area, not a Tab: opening it creates no shell and
// nothing on the daemon, the panes under it keep their layout and size, and every Tab shortcut still
// means the Tabs. "‹ <the Tab's name>" at its leading edge, Esc and ⌘W go back to the panes. It leaves
// by itself when the focus moves to another Tab, pane or machine.
//
// In a wide centre it lists the changed files at its side (the same list as the inspector's, sharing
// its selection); in a narrow one the inspector's list drives it, and ↑ and ↓ step through the files.

final class ChangesDiffView: NSView, NSSearchFieldDelegate {
    let model: ChangesModel
    let backButton = NSButton()
    let letter = NSTextField(labelWithString: "")
    let path = NSTextField(labelWithString: "")
    let counts = NSTextField(labelWithString: "")
    let findButton = NSButton()
    let openButton = NSButton()
    let copyButton = NSButton()
    let list = ChangesListView()
    let leftTitle = NSTextField(labelWithString: "")
    let rightTitle = NSTextField(labelWithString: "")
    let diffArea = DiffAreaView(mode: .sideBySide)
    /// Inline find-in-diff bar (toggled via `⌘F` or `/`).
    let findBar = NSView()
    let findField = NSSearchField()
    let findCountLabel = NSTextField(labelWithString: "")
    private var diffTop: NSLayoutConstraint!
    private var findBarHeight: NSLayoutConstraint!
    private let listDivider = NSBox()
    private var diffLeading: NSLayoutConstraint!
    private var compactButtons: Bool?
    /// Chord state for `]c` (next hunk) and `[c` (previous hunk).
    private var pendingChord: (char: Character, time: Date)?
    /// Back, Esc or ⌘W.
    var onClose: (() -> Void)?
    /// Open in Editor: the file's machine and full path.
    var onOpenInEditor: ((MachineKey, String) -> Void)?
    /// Inline Diff-to-Agent comment: `(path, startLine, endLine, anchorView)`.
    var onCommentToAgent: ((String, Int?, Int?, NSView) -> Void)?
    /// Whether Open in Editor shows this file in Finder instead: its default app would run it (OpenSafety.swift).
    var revealsInsteadOfOpening: ((MachineKey, String) -> Bool)?
    /// The last answer, for the file it was about: the same path on another machine is another file.
    private var revealChecked: (machine: MachineKey, path: String, reveals: Bool)?
    static let openTip = "Open the file in its default app"
    static let revealTip = "Show the file in Finder. Opening it would run it."
    /// What the pasteboard gets (tests replace it).
    var copy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static var headerHeight: CGFloat { s(36) }
    static var titlesHeight: CGFloat { s(24) }
    static var listWidth: CGFloat { s(250) }
    /// Narrower than this, the view's own file list is left out.
    static var listMinWidth: CGFloat { s(700) }
    /// Narrower than this, Open in Editor and Copy Path are icons.
    static var wordsMinWidth: CGFloat { s(620) }

    init(model: ChangesModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityLabel("Diff")
        setAccessibilityIdentifier("ChangesDiff")

        backButton.bezelStyle = .inline
        backButton.isBordered = false
        backButton.font = .systemFont(ofSize: s(12), weight: .medium)
        backButton.contentTintColor = Theme.accent
        backButton.lineBreakMode = .byTruncatingTail
        backButton.target = self
        backButton.action = #selector(close)
        backButton.toolTip = "Back to the Tab (esc)"
        backButton.setAccessibilityLabel("Back to the Tab")
        backButton.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        backButton.title = "‹ Back"
        backButton.widthAnchor.constraint(lessThanOrEqualToConstant: s(180)).isActive = true

        letter.font = .monospacedSystemFont(ofSize: s(12), weight: .medium)
        path.font = .monospacedSystemFont(ofSize: s(12), weight: .regular)
        path.textColor = Theme.foreground
        path.lineBreakMode = .byTruncatingMiddle
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        counts.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Quiet text buttons in the accent, as the strip's pull request is: a bezel greys out whenever the
        // window isn't key, and reads as off.
        for (button, action) in [(findButton, #selector(toggleFindBar)), (openButton, #selector(openInEditor)), (copyButton, #selector(copyPath))] {
            button.bezelStyle = .inline
            button.isBordered = false
            button.contentTintColor = Theme.accent
            button.target = self
            button.action = action
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        findButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Find in Diff")?
            .withSymbolConfiguration(.init(pointSize: s(11), weight: .medium))
        findButton.imagePosition = .imageOnly
        findButton.toolTip = "Find in Diff (⌘F or /)"
        findButton.setAccessibilityLabel("Find in Diff")
        openButton.toolTip = Self.openTip
        openButton.setAccessibilityLabel("Open in Editor")
        copyButton.toolTip = "Copy the file's full path"
        copyButton.setAccessibilityLabel("Copy Path")

        let header = NSStackView(views: [backButton, Self.rule(vertical: true), letter, path, counts, NSView(), findButton, openButton, copyButton])
        header.orientation = .horizontal
        header.spacing = s(8)
        header.edgeInsets = NSEdgeInsets(top: 0, left: s(10), bottom: 0, right: s(10))
        header.setHuggingPriority(.defaultLow, for: .horizontal)
        let headerRule = Self.rule(vertical: false)

        list.onSelect = { [weak self] file, group in
            // The list here never empties the selection: the view is of one file, and its row stays marked.
            guard let file else {
                self?.update()
                return
            }
            self?.model.select(file, group: group)
        }
        list.onOpen = { [weak self] file, group in self?.model.select(file, group: group) }
        list.onLeave = { [weak self] in self?.onClose?() }
        listDivider.boxType = .custom
        listDivider.borderWidth = 0
        listDivider.fillColor = Theme.divider

        for label in [leftTitle, rightTitle] {
            label.font = .systemFont(ofSize: s(11))
            label.textColor = Theme.dimText
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let titlesRule = Self.rule(vertical: false)

        // Inline Find-in-Diff bar (hidden until ⌘F or /).
        findBar.isHidden = true
        findBar.wantsLayer = true
        findBar.clipsToBounds = true
        findField.placeholderString = "Find in diff… (]c / [c for hunks)"
        findField.font = .systemFont(ofSize: s(11.5))
        findField.controlSize = .small
        findField.delegate = self
        findField.sendsSearchStringImmediately = true
        findField.sendsWholeSearchString = false
        findCountLabel.font = .monospacedDigitSystemFont(ofSize: s(10.5), weight: .regular)
        findCountLabel.textColor = Theme.dimText
        findCountLabel.setContentHuggingPriority(.required, for: .horizontal)
        let prevBtn = QuietButton(symbol: "chevron.up", label: "Previous match", pointSize: s(10)) { [weak self] in self?.stepDiffFind(by: -1) }
        let nextBtn = QuietButton(symbol: "chevron.down", label: "Next match", pointSize: s(10)) { [weak self] in self?.stepDiffFind(by: 1) }
        let closeFindBtn = QuietButton(symbol: "xmark", label: "Close find", pointSize: s(10)) { [weak self] in self?.hideFindBar() }
        let findStack = NSStackView(views: [findField, findCountLabel, prevBtn, nextBtn, closeFindBtn])
        findStack.orientation = .horizontal
        findStack.spacing = s(6)
        findStack.edgeInsets = NSEdgeInsets(top: s(3), left: s(10), bottom: s(3), right: s(10))
        findStack.translatesAutoresizingMaskIntoConstraints = false
        findBar.addSubview(findStack)
        NSLayoutConstraint.activate([
            findStack.centerYAnchor.constraint(equalTo: findBar.centerYAnchor),
            findStack.leadingAnchor.constraint(equalTo: findBar.leadingAnchor),
            findStack.trailingAnchor.constraint(equalTo: findBar.trailingAnchor),
            prevBtn.widthAnchor.constraint(equalToConstant: s(20)),
            nextBtn.widthAnchor.constraint(equalToConstant: s(20)),
            closeFindBtn.widthAnchor.constraint(equalToConstant: s(20)),
        ])

        diffArea.table.onCommentHunk = { [weak self] startLine, endLine, anchor in
            guard let self, let filePath = model.selectedFile?.path else { return }
            onCommentToAgent?(filePath, startLine, endLine, anchor)
        }

        for view in [header, headerRule, list, listDivider, leftTitle, rightTitle, titlesRule, findBar, diffArea] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        diffLeading = diffArea.leadingAnchor.constraint(equalTo: leadingAnchor)
        findBarHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        diffTop = diffArea.topAnchor.constraint(equalTo: findBar.bottomAnchor)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            headerRule.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            list.topAnchor.constraint(equalTo: headerRule.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: leadingAnchor),
            list.widthAnchor.constraint(equalToConstant: Self.listWidth),
            list.bottomAnchor.constraint(equalTo: bottomAnchor),
            listDivider.topAnchor.constraint(equalTo: list.topAnchor),
            listDivider.bottomAnchor.constraint(equalTo: bottomAnchor),
            listDivider.trailingAnchor.constraint(equalTo: diffArea.leadingAnchor),
            listDivider.widthAnchor.constraint(equalToConstant: 1),
            diffLeading,
            diffArea.trailingAnchor.constraint(equalTo: trailingAnchor),
            diffArea.bottomAnchor.constraint(equalTo: bottomAnchor),
            findBar.topAnchor.constraint(equalTo: headerRule.bottomAnchor, constant: Self.titlesHeight),
            findBar.leadingAnchor.constraint(equalTo: diffArea.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            findBarHeight,
            diffTop,
            titlesRule.bottomAnchor.constraint(equalTo: findBar.topAnchor),
            titlesRule.leadingAnchor.constraint(equalTo: diffArea.leadingAnchor),
            titlesRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            leftTitle.leadingAnchor.constraint(equalTo: diffArea.leadingAnchor, constant: s(10)),
            leftTitle.centerYAnchor.constraint(equalTo: headerRule.bottomAnchor, constant: Self.titlesHeight / 2),
            leftTitle.trailingAnchor.constraint(lessThanOrEqualTo: diffArea.centerXAnchor, constant: -s(8)),
            rightTitle.leadingAnchor.constraint(equalTo: diffArea.centerXAnchor, constant: s(10)),
            rightTitle.centerYAnchor.constraint(equalTo: leftTitle.centerYAnchor),
            rightTitle.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -s(10)),
        ])
        model.observe { [weak self] in self?.update() }
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func rule(vertical: Bool) -> NSBox {
        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = Theme.divider
        rule.translatesAutoresizingMaskIntoConstraints = false
        if vertical {
            rule.widthAnchor.constraint(equalToConstant: 1).isActive = true
            rule.heightAnchor.constraint(equalToConstant: s(16)).isActive = true
        } else {
            rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
        return rule
    }

    private func applyColors() {
        withAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            findBar.layer?.backgroundColor = Theme.sidebar.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// The Tab to go back to, by name.
    var tabTitle = "" {
        didSet {
            backButton.title = "‹ \(tabTitle.isEmpty ? "Back" : tabTitle)"
        }
    }

    /// What each side is: the base (or HEAD) on the left, the work tree (or the branch) on the right.
    static func titles(group: GitChangeGroup, changes: GitChanges?) -> (old: String, new: String) {
        switch group {
        case .uncommitted: return ("HEAD", "working tree")
        case .branch:
            let base = changes?.branchChanges.map { DiffText.display($0.base) } ?? "base"
            return (base, changes?.branch.map { DiffText.display($0) } ?? "HEAD")
        }
    }

    func update() {
        guard !isHidden else { return }
        var listed: GitChanges?
        if case let .loaded(changes) = model.list { listed = changes }
        list.show(listed, selection: model.selection)
        if let file = model.selectedFile, let selection = model.selection {
            letter.stringValue = file.status.letter
            letter.textColor = ChangedFileCell.letterColor(file.status)
            letter.setAccessibilityLabel(file.status.word)
            path.stringValue = DiffText.display(file.path)
            path.toolTip = ChangedFileCell.tooltip(file)
            counts.attributedStringValue = ChangedFileCell.counts(file) ?? NSAttributedString()
            let titles = Self.titles(group: selection.group, changes: listed)
            leftTitle.stringValue = titles.old
            rightTitle.stringValue = titles.new
        }
        let canOpen = fullPath != nil && model.selectedFile?.status != .deleted
        openButton.isEnabled = canOpen
        var reveals = false
        if canOpen, let fullPath, let machine = model.target?.machine {
            if revealChecked?.machine != machine || revealChecked?.path != fullPath {
                revealChecked = (machine, fullPath, revealsInsteadOfOpening?(machine, fullPath) ?? false)
            }
            reveals = revealChecked?.reveals ?? false
        }
        openButton.toolTip = reveals ? Self.revealTip : Self.openTip
        openButton.setAccessibilityHelp(openButton.toolTip)
        copyButton.isEnabled = fullPath != nil
        // The file left the list (committed, reverted): say so where its diff was.
        diffArea.show(model.selection == nil ? .failed("This file has no changes any more.") : model.diff)
    }

    /// The selected file's full path on its machine, when Clotho has its exact name.
    var fullPath: String? {
        guard let file = model.selectedFile, case let .loaded(changes) = model.list else { return nil }
        return ChangesModel.absolutePath(root: changes.root, file: file)
    }

    override func layout() {
        let showsList = bounds.width >= Self.listMinWidth
        if list.isHidden == showsList {
            list.isHidden = !showsList
            listDivider.isHidden = !showsList
            diffLeading.constant = showsList ? Self.listWidth + 1 : 0
        }
        let compact = bounds.width < Self.wordsMinWidth
        if compact != compactButtons {
            compactButtons = compact
            for (button, title, symbol) in [(openButton, "Open in Editor", "square.and.pencil"), (copyButton, "Copy Path", "doc.on.doc")] {
                if compact {
                    button.title = ""
                    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                        .withSymbolConfiguration(.init(pointSize: s(11), weight: .medium))
                    button.imagePosition = .imageOnly
                } else {
                    button.image = nil
                    button.imagePosition = .noImage
                    button.attributedTitle = NSAttributedString(string: title, attributes: [
                        .font: NSFont.systemFont(ofSize: s(11.5), weight: .medium), .foregroundColor: Theme.accent,
                    ])
                }
            }
        }
        super.layout()
    }

    // MARK: Keys, Hunk Navigation (`]c` / `[c`) & Find in Diff (`⌘F`)

    override var acceptsFirstResponder: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHidden, hasKeyboard else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if mods == .command, key == "f" {
            showFindBar()
            return true
        }
        if !findBar.isHidden, key == "g" {
            if mods == .command {
                stepDiffFind(by: 1)
                return true
            }
            if mods == [.command, .shift] {
                stepDiffFind(by: -1)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.isDisjoint(with: [.command, .control, .option]),
           let chars = event.characters, chars.count == 1, let ch = chars.first {
            // Chord `]c` (next hunk) and `[c` (previous hunk).
            if ch == "]" || ch == "[" {
                pendingChord = (ch, Date())
                return
            }
            if ch == "c", let chord = pendingChord, Date().timeIntervalSince(chord.time) < 0.8 {
                pendingChord = nil
                if chord.char == "]" {
                    diffArea.table.jumpToNextHunk()
                } else {
                    diffArea.table.jumpToPreviousHunk()
                }
                return
            }
            pendingChord = nil
            if ch == "/" {
                showFindBar()
                return
            }
        } else {
            pendingChord = nil
        }

        switch event.keyCode {
        case 53:
            if !findBar.isHidden { hideFindBar() } else { onClose?() }
        case 125: model.step(by: 1)
        case 126: model.step(by: -1)
        default: super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if !findBar.isHidden { hideFindBar() } else { onClose?() }
    }

    @objc func toggleFindBar() {
        if findBar.isHidden { showFindBar() } else { hideFindBar() }
    }

    func showFindBar() {
        findBar.isHidden = false
        findBarHeight.constant = s(28)
        updateFindCount()
        window?.makeFirstResponder(findField)
        findField.currentEditor()?.selectAll(nil)
    }

    func hideFindBar() {
        guard !findBar.isHidden else { return }
        findBar.isHidden = true
        findBarHeight.constant = 0
        findField.stringValue = ""
        diffArea.table.setSearchQuery("")
        findCountLabel.stringValue = ""
        window?.makeFirstResponder(self)
    }

    func stepDiffFind(by delta: Int) {
        diffArea.table.stepSearch(by: delta)
        updateFindCount()
    }

    private func updateFindCount() {
        let total = diffArea.table.searchMatchRows.count
        if diffArea.table.searchQuery.isEmpty {
            findCountLabel.stringValue = ""
        } else if total == 0 {
            findCountLabel.stringValue = "0/0"
        } else {
            findCountLabel.stringValue = "\(diffArea.table.currentMatchIndex + 1)/\(total)"
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard obj.object as? NSControl === findField else { return }
        diffArea.table.setSearchQuery(findField.stringValue)
        updateFindCount()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === findField else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let reverse = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            stepDiffFind(by: reverse ? -1 : 1)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            hideFindBar()
            return true
        default:
            return false
        }
    }

    // Clicks stay here, not the panes underneath.
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

    /// Files dragged over the diff stop here too (a view that takes no part in a drag lets it through to
    /// the terminal underneath, which would upload them or type their paths): refused, as NSView does.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerForDraggedTypes([.fileURL])
    }
    override func scrollWheel(with event: NSEvent) {}
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    /// Under the Overview the diff is covered like the rest of the window: out of the accessibility tree.
    var isCoveredForAccessibility = false {
        didSet {
            guard isCoveredForAccessibility != oldValue else { return }
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    override func accessibilityChildren() -> [Any]? {
        isCoveredForAccessibility ? [] : super.accessibilityChildren()
    }

    override func isAccessibilityHidden() -> Bool {
        isCoveredForAccessibility || super.isAccessibilityHidden()
    }

    /// Whether the keyboard is in this view (the view itself, or its list).
    var hasKeyboard: Bool {
        guard !isHidden, let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    @objc private func close() { onClose?() }

    @objc private func openInEditor() {
        guard let fullPath, let machine = model.target?.machine, model.selectedFile?.status != .deleted else { return NSSound.beep() }
        onOpenInEditor?(machine, fullPath)
    }

    @objc private func copyPath() {
        guard let fullPath else { return NSSound.beep() }
        copy(fullPath)
    }
}

// MARK: The centre diff in the window

/// A machine and the focus on it.
struct FocusPlace: Equatable {
    var machine: MachineKey
    var focus: Focus
}

extension AppDelegate {
    var isChangesDiffShown: Bool { changesDiff?.isHidden == false }

    /// Whether something covers the panes: the Overview (all of the window under the title row's window
    /// buttons), the inline file preview, or the centre diff (the pane area).
    var isPaneAreaCovered: Bool { isChangesDiffShown || isFilePreviewShown || isOverviewShown }

    /// Gives the keyboard back to what shows in the pane area: the Overview while it's up, else the
    /// inline file preview or centre diff while up, else the focused pane's terminal.
    func returnKeyboardToPanes() { returnKeyboard(to: activeTerminal) }

    /// The same, for one pane's terminal (its find bar closing).
    func returnKeyboard(to terminal: PaneTerminalView?) {
        _ = window.makeFirstResponder(isOverviewShown ? overview : isFilePreviewShown ? filePreview : isChangesDiffShown ? changesDiff : terminal)
    }

    // The rule for what a cover is over. Two views cover: the centre diff, over the pane area, and the
    // Overview (OverviewView.swift), over everything in the window but the window buttons: the sidebar,
    // the tab bar, the panes, the inspector, and the centre diff when that is up underneath. While a cover
    // shows, nothing acts on what it covers and nothing there takes the keyboard. For the Overview:
    // - A command for a Workspace, a Tab, the sidebar or the inspector closes the Overview first
    //   (`uncoverWindow`); every pane command does too (`uncoverPanes` closes both covers). ⌘W, Close Tab
    //   and Close Workspace close only the Overview. App and window commands leave it up.
    // - The keyboard: whatever a view under the Overview asks for goes to the Overview (`keyboardRedirect`).
    //   The command bar, the shortcuts card and the file browser sit above it and keep the keyboard.
    // - Accessibility: the sidebar, the tab bar, the pane area, the inspector, the centre diff, the empty
    //   state, a notice and the two toggles have no elements while it covers them
    //   (`updateCoveredAccessibility`).
    //
    // The rule for the panes under the centre diff: while it shows, nothing acts on a pane it covers and
    // nothing there takes the keyboard.
    // - A command for a pane (Find, Clear, a split, Maximize, Switch and Resize Pane, the pane's menu)
    //   closes the diff first, then runs in the pane, in view: `focusedPaneForAction`,
    //   `focusedPaneHostForAction`, or `uncoverPanes` where the pane is named.
    // - The keyboard: the window gives the diff whatever a view in the pane area asks for
    //   (`keyboardRedirect`), so no terminal or find field under the diff can have it. The keys that need
    //   a terminal with the keyboard (typing, paste, ⌘↩ and ⌘. for the ask bar) then reach no pane.
    // - The mouse and drops: the diff is over the panes and takes both. A covered terminal reports no
    //   mouse to its program either (`PaneTerminalView.send`): with any-motion reporting on (mode 1003)
    //   SwiftTerm reports the pointer moving over its bounds, whatever is on top.
    // - Accessibility: the pane area has no elements while covered (`isCoveredForAccessibility`).

    /// Closes the Overview, inline file preview, and the centre diff: what follows acts on a pane, which must be the one in view.
    func uncoverPanes() {
        closeOverview()
        closeFilePreview()
        closeChangesDiff()
    }

    /// Closes the Overview only: what follows acts on a Workspace, a Tab, the sidebar or the inspector, or
    /// gives one of them the keyboard, and must do it in view.
    func uncoverWindow() { closeOverview() }

    /// What is covered leaves the accessibility tree, and comes back uncovered. Both covers set it here.
    func updateCoveredAccessibility() {
        splitView.isCoveredForAccessibility = isPaneAreaCovered
        viewCanvas?.isCoveredForAccessibility = isPaneAreaCovered
        let underOverview = isOverviewShown
        sidebar.isCoveredForAccessibility = underOverview
        tabBar.isCoveredForAccessibility = underOverview
        viewWindowBar?.isCoveredForAccessibility = underOverview
        fileSidebar?.isCoveredForAccessibility = underOverview
        changesDiff?.isCoveredForAccessibility = underOverview
        filePreview?.isCoveredForAccessibility = underOverview
        emptyState?.isCoveredForAccessibility = underOverview
        noticeBar?.isCoveredForAccessibility = underOverview
        sidebarToggle?.isCoveredForAccessibility = underOverview
        fileSidebarToggle?.isCoveredForAccessibility = underOverview
    }

    /// The focused pane, for a command that acts on it: in view first.
    func focusedPaneForAction() -> PaneID? {
        uncoverPanes()
        return focusedPaneID
    }

    func focusedPaneHostForAction() -> PaneHostView? {
        uncoverPanes()
        return focusedPaneHost
    }

    /// Who takes the keyboard in place of `responder`: the Overview, for anything it covers; else the
    /// centre diff, for anything in the pane area while the diff covers it.
    func keyboardRedirect(for responder: NSResponder) -> NSResponder? {
        guard let view = responder as? NSView else { return nil }
        if isOverviewShown {
            // By name: the command bar, the shortcuts card and the file browser are above the Overview
            // and keep the keyboard.
            let covered: [NSView?] = [sidebar, tabBar, splitView, viewWindowBar, viewCanvas, fileSidebar, emptyState, changesDiff, filePreview, noticeBar, sidebarToggle, fileSidebarToggle]
            return covered.contains { $0.map { view === $0 || view.isDescendant(of: $0) } ?? false } ? overview : nil
        }
        let inPaneArea = view.isDescendant(of: splitView) || (viewCanvas.map { view.isDescendant(of: $0) } ?? false)
        if isFilePreviewShown, inPaneArea { return filePreview }
        guard isChangesDiffShown, inPaneArea else { return nil }
        return changesDiff
    }

    /// Whether the keyboard is in the inspector's Changes or Activity list. (In Files it never held the
    /// keyboard against the terminal, and still doesn't.)
    var inspectorHoldsKeyboard: Bool {
        guard let fileSidebar, isFileSidebarShown, fileSidebar.shown != .files else { return false }
        return fileSidebar.hasKeyboard
    }

    /// Once per sync: whether the inspector's list keeps the keyboard against the focused pane's terminal.
    /// It does while the focus is where it was when the list took the keyboard. A new Tab, another Tab,
    /// pane, workspace or machine gives the keyboard to the terminal there, as from any other place.
    func inspectorKeepsKeyboard() -> Bool {
        let now = FocusPlace(machine: focusedMachine, focus: store.state.focus)
        defer { lastSyncedFocus = now }
        guard inspectorHoldsKeyboard else {
            inspectorHold = nil
            return false
        }
        // The list took the keyboard since the last sync (a click on a row tells nobody): the focus then
        // was what that sync saw.
        if inspectorHold == nil { inspectorHold = lastSyncedFocus ?? now }
        guard inspectorHold == now else {
            // The focus moved: the terminal there takes the keyboard. Taken again later, the list holds
            // it from where the focus is then.
            inspectorHold = nil
            return false
        }
        return true
    }

    /// Builds the centre diff, hidden, over the pane area. The caller pins it to the pane area's edges.
    func makeChangesDiff() -> ChangesDiffView {
        let diff = ChangesDiffView(model: changesModel)
        diff.isHidden = true
        diff.translatesAutoresizingMaskIntoConstraints = false
        diff.onClose = { [weak self] in self?.closeChangesDiff() }
        diff.onOpenInEditor = { [weak self] key, path in
            guard let self, let machine = connections[key]?.machine else { return NSSound.beep() }
            // This Mac: the file itself, in its default app. Another machine: a copy whose saves go back,
            // as a double-click in Files does. Never run: a file its default app would run (a .command, an
            // app, an executable with no editor) is shown in Finder instead.
            openFile(Location(machine: machine, path: path), size: nil, revealIfItRuns: true)
        }
        diff.revealsInsteadOfOpening = { [weak self] key, path in self?.openInEditorReveals(machine: key, path: path) ?? false }
        diff.onCommentToAgent = { [weak self] path, startLine, endLine, anchor in
            self?.showDiffCommentPopover(path: path, startLine: startLine, endLine: endLine, relativeTo: anchor)
        }
        wireChangesListMenu(diff.list)
        container.addSubview(diff)
        changesDiff = diff
        window.keyboardRedirect = { [weak self] in self?.keyboardRedirect(for: $0) }
        return diff
    }

    /// Whether Open in Editor would show this file in Finder. On this Mac the file itself is asked (its
    /// name, its exec bit, its default app); on another machine only the name is known until its copy is
    /// here, and the copy is asked again before it opens.
    func openInEditorReveals(machine key: MachineKey, path: String) -> Bool {
        guard let machine = connections[key]?.machine else { return false }
        if machine.isLocal { return OpenSafety.runsWhenOpened(URL(fileURLWithPath: path)) }
        return OpenSafety.runsWhenOpened(name: path, isExecutable: false, defaultApp: nil)
    }

    /// Shows the selected file's side-by-side diff over the panes. Nothing is created on the daemon:
    /// no Tab, no pane, no shell.
    func openChangesDiff() {
        guard changesModel.selection != nil, let diff = changesDiff else { return NSSound.beep() }
        changesDiffOpened = (focusedMachine, store.state.focus, changesModel.target?.pane)
        diff.tabTitle = store.focusedTab.map { store.displayTitle(of: $0) } ?? ""
        diff.isHidden = false
        // The panes under it leave the accessibility tree too: VoiceOver must not reach a covered pane's
        // ask bar (Allow, Deny) or its close button.
        updateCoveredAccessibility()
        inspectorVisibilityChanged()
        diff.update()
        window.makeFirstResponder(diff)
        log("changes: full diff of \(changesModel.selection?.path ?? "?")")
    }

    /// Back to the panes (Back, Esc, ⌘W, or the focus moved).
    func closeChangesDiff() {
        guard isChangesDiffShown else { return }
        let hadKeyboard = changesDiff.hasKeyboard
        changesDiff.isHidden = true
        updateCoveredAccessibility()
        changesDiffOpened = nil
        inspectorVisibilityChanged()
        if hadKeyboard { window.makeFirstResponder(activeTerminal) }
    }

    /// Every sync: the diff belongs to where the focus was. Another Tab, pane or machine, or a list that
    /// moved to another pane (the one it was on is gone), closes it.
    func closeChangesDiffIfMoved() {
        guard isChangesDiffShown, let opened = changesDiffOpened else { return }
        if opened.machine != focusedMachine || opened.focus != store.state.focus || opened.target != changesModel.target?.pane {
            closeChangesDiff()
        }
    }

    // MARK: Diff-to-Agent Comment Popover & File List Context Menu

    func wireChangesListMenu(_ list: ChangesListView) {
        list.onOpenInEditor = { [weak self] file, _ in
            guard let self, let machineKey = changesModel.target?.machine,
                  let machine = connections[machineKey]?.machine,
                  case let .loaded(changes) = changesModel.list,
                  let full = ChangesModel.absolutePath(root: changes.root, file: file) else { return NSSound.beep() }
            openFile(Location(machine: machine, path: full), size: nil, revealIfItRuns: true)
        }
        list.onRevealFile = { [weak self] file, _ in
            guard let self, let machineKey = changesModel.target?.machine,
                  let machine = connections[machineKey]?.machine,
                  case let .loaded(changes) = changesModel.list,
                  let full = ChangesModel.absolutePath(root: changes.root, file: file) else { return NSSound.beep() }
            if machine.isLocal {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: full)])
            } else if let copy = remoteEditsStore?.edit(machine: machineKey, path: full)?.localURL {
                NSWorkspace.shared.activateFileViewerSelecting([copy])
            } else {
                openFile(Location(machine: machine, path: full), size: nil, revealIfItRuns: true)
            }
        }
        list.onCopyPath = { [weak self] file, _ in
            guard let self, case let .loaded(changes) = changesModel.list,
                  let full = ChangesModel.absolutePath(root: changes.root, file: file) else { return NSSound.beep() }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(full, forType: .string)
        }
        list.onCommentFile = { [weak self] file, _, anchor in
            self?.showDiffCommentPopover(path: file.path, startLine: nil, endLine: nil, relativeTo: anchor)
        }
    }

    /// Shows an inline non-modal popover to compose a Diff-to-Agent review comment formatted as
    /// `@path:L42-L50: <note>` and sends it straight to the focused pane's agent via `pane.keys`.
    func showDiffCommentPopover(path: String, startLine: Int?, endLine: Int?, relativeTo anchor: NSView) {
        guard anchor.window != nil else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        let controller = DiffCommentPopoverController(path: path, startLine: startLine, endLine: endLine) { [weak self, weak popover] formatted in
            popover?.performClose(nil)
            self?.sendDiffComment(formatted)
        }
        popover.contentViewController = controller
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        controller.focusInput()
    }

    /// Sends a formatted Diff-to-Agent comment (`@path:L10-L20: <note>`) to the Changes target pane.
    func sendDiffComment(_ formatted: String) {
        let trimmed = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let machine = changesModel.target?.machine ?? focusedMachine
        guard let pane = changesModel.target?.pane ?? focusedPaneID else { return NSSound.beep() }
        if connections[machine]?.store.hello?.features.contains(.paneKeys) == true {
            reply(machine: machine, pane: pane, text: trimmed, keys: ["enter"])
        } else if let backend = connections[machine]?.store.backend {
            backend.sendInput(pane, Data((trimmed + "\r").utf8))
        }
    }
}

/// Non-modal inline popover content for composing a Diff-to-Agent review comment.
@MainActor
final class DiffCommentPopoverController: NSViewController, NSTextFieldDelegate {
    let path: String
    let startLine: Int?
    let endLine: Int?
    let onSubmit: (String) -> Void
    let referenceLabel = NSTextField(labelWithString: "")
    let inputField = NSTextField()

    init(path: String, startLine: Int?, endLine: Int?, onSubmit: @escaping (String) -> Void) {
        self.path = path
        self.startLine = startLine
        self.endLine = endLine
        self.onSubmit = onSubmit
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: s(340), height: s(96)))
        let ref = DiffCommentFormatter.format(path: path, startLine: startLine, endLine: endLine, note: "")
        referenceLabel.stringValue = ref
        referenceLabel.font = .monospacedSystemFont(ofSize: s(11), weight: .medium)
        referenceLabel.textColor = Theme.accent
        referenceLabel.lineBreakMode = .byTruncatingMiddle

        inputField.placeholderString = "Write review comment for agent…"
        inputField.font = .systemFont(ofSize: s(12))
        inputField.delegate = self

        let sendBtn = ClosureButton(title: "Send to Agent") { [weak self] in self?.submit() }
        sendBtn.bezelStyle = .rounded
        sendBtn.controlSize = .small
        sendBtn.keyEquivalent = "\r"

        let row = NSStackView(views: [NSView(), sendBtn])
        row.orientation = .horizontal

        let stack = NSStackView(views: [referenceLabel, inputField, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = s(8)
        stack.edgeInsets = NSEdgeInsets(top: s(10), left: s(12), bottom: s(10), right: s(12))
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            inputField.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -s(24)),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -s(24)),
        ])
        view = root
    }

    func focusInput() {
        view.window?.makeFirstResponder(inputField)
    }

    func submit() {
        let formatted = DiffCommentFormatter.format(path: path, startLine: startLine, endLine: endLine, note: inputField.stringValue)
        onSubmit(formatted)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            submit()
            return true
        }
        return false
    }
}
