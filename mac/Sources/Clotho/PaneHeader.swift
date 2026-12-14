import AppKit
import ClothoKit

// Every pane has a thin header across its top: on the left what runs in it (an agent's chip, "Claude ·
// Needs you", with how long it has waited or worked; else the program's name), on the right the pane's
// folder. The header's height is the same for every pane, so nothing about an agent's state ever resizes a
// shell. The pane's × sits at its trailing end on hover (PaneClose.swift), in room the folder never takes.

/// What a pane's header, outline and ask bar show, from the model on every sync.
struct PaneChrome: Equatable {
    /// The pane's agent, when its machine's agents are watched.
    var agent: AgentInfo?
    /// The pane's spawn command.
    var command: [String]?
    var cwd: String?
    /// The machine's home folder, when it said.
    var home: String?
    /// Whether the machine's daemon answers permission requests (`agent.decide`).
    var canDecide = false
    /// How far the pane's program says it is (clothod 0.1.33's `pane.progress`), when the machine's daemon
    /// has the feature: a bar along the header's bottom edge, with or without an agent.
    var progress: PaneProgress?
    /// The pane's git info (folded into `PaneHeader` to reclaim the 20pt bottom `GitStrip` height).
    var git: PaneGit? = nil
    /// How the question the agent's picker shows may be answered (an Antigravity that asks with
    /// `ask_question`; `agent.answer`, clothod 0.1.40, a step at a time with `agent.answer.steps`,
    /// 0.1.41), from the app's `AgentAnswerCenter`: nil for any other agent. With whether an answer is on
    /// its way and how the last one was refused.
    var answerPolicy: AgentAnswerPolicy? = nil
    var answerSending = false
    var answerFailure: AgentAnswerFailure? = nil

    /// The picker question the answer bar shows (AskBar.swift): once the agent waits on it and still has
    /// the user's attention, and never beside a permission request. Before Antigravity's `blocked` (it
    /// still runs, with `questions`) there is no bar.
    var answer: AgentAnswerPolicy? {
        guard let agent, agent.state == .waiting, agent.needsAttention, asks.isEmpty else { return nil }
        return answerPolicy
    }

    /// The program's name for a pane with no agent: the spawn command's, so a shell running vim still
    /// reads "zsh". A login shell's leading "-" is dropped.
    var program: String {
        guard let first = command?.first else { return "shell" }
        let name = (first as NSString).lastPathComponent
        let plain = name.hasPrefix("-") ? String(name.dropFirst()) : name
        return plain.isEmpty ? "shell" : plain
    }

    /// The folder as shown: inside the machine's home it starts at "~".
    var folder: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        guard let home, home.count > 1, cwd == home || cwd.hasPrefix(home + "/") else { return cwd }
        return "~" + cwd.dropFirst(home.count)
    }

    /// "Claude · Needs you": the agent's short name and its mark, or its state when it has no mark
    /// ("Claude · Idle", "Claude · Done"). An agent the daemon reports idle reads Idle too
    /// ("Antigravity · Idle"), whatever state it carries.
    var chipTitle: String? {
        agent.map { "\($0.shortKindName) · \($0.mark?.label ?? $0.shownState.label)" }
    }

    /// "waiting 2 min" or "6 min", for an agent that needs the user or works.
    func elapsed(now: Date) -> String {
        guard let agent, let mark = agent.mark else { return "" }
        return mark.elapsedText(since: agent.since, now: now)
    }

    /// "Claude: Needs you, waiting 2 minutes", for VoiceOver.
    func spokenAgent(now: Date) -> String? {
        guard let agent else { return nil }
        var text = "\(agent.shortKindName): \(agent.mark?.label ?? agent.shownState.label)"
        if let mark = agent.mark, mark == .needsYou || mark == .working, let since = agent.since {
            let time = Self.spoken(seconds: max(0, Int(now.timeIntervalSince1970 - since)))
            text += mark == .needsYou ? ", waiting \(time)" : ", \(time)"
        }
        if agent.isMuted { text += ", muted" }
        return text
    }

    /// "less than a minute", "1 minute", "2 hours", "3 days".
    static func spoken(seconds: Int) -> String {
        func count(_ value: Int, _ unit: String) -> String { "\(value) \(unit)\(value == 1 ? "" : "s")" }
        switch seconds {
        case ..<60: return "less than a minute"
        case ..<3600: return count(seconds / 60, "minute")
        case ..<86400: return count(seconds / 3600, "hour")
        default: return count(seconds / 86400, "day")
        }
    }

    /// The permission requests the ask bar can answer, oldest first.
    var asks: [PermissionRequest] {
        canDecide ? agent?.pendingRequests ?? [] : []
    }
}

/// The agent's chip: its name and state on the mark's tint (a plain dim chip when it has no mark, a
/// crossed bell when muted). A click or a right-click opens the agent's menu.
final class PaneHeaderChip: NSButton {
    static var height: CGFloat { s(18) }

    /// The agent's menu (Resolve, Mute or Unmute, History…, the permission and reply items).
    var onMenu: (() -> NSMenu?)?
    private(set) var mark: AgentMark?
    private(set) var isMuted = false
    private(set) var text = ""
    /// The kind's SF Symbol (one of ClothoKit's `AgentKind` literals), leading the name.
    private(set) var symbol = AgentKind.genericSymbol
    /// Without the kind's symbol: the header sets it in a pane too narrow for the symbol and the whole
    /// title, so the title is never the one cut. (A muted agent's crossed bell stays.)
    var isCompact = false {
        didSet { if isCompact != oldValue { apply() } }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        isBordered = false
        setButtonType(.momentaryChange)
        imagePosition = .imageLeading
        imageHugsTitle = true
        refusesFirstResponder = true
        target = self
        action = #selector(openMenu)
        apply()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(text: String, mark: AgentMark?, muted: Bool, symbol: String = AgentKind.genericSymbol) {
        guard text != self.text || mark != self.mark || muted != isMuted || symbol != self.symbol else { return }
        (self.text, self.mark, isMuted, self.symbol) = (text, mark, muted, symbol)
        apply()
    }

    /// The chip's background: the mark's tint, or the plain pill.
    var fill: NSColor { mark?.tint ?? Theme.pill }
    private var textColor: NSColor { mark == nil ? Theme.secondaryText : Theme.foreground }
    private var titleFont: NSFont { .systemFont(ofSize: s(11), weight: .medium) }

    /// Fonts and sizes again, after a zoom or a change.
    func apply() {
        attributedTitle = NSAttributedString(string: text, attributes: [.font: titleFont, .foregroundColor: textColor])
        // The crossed bell for a muted agent, else the kind's symbol. Decorative: the name is in the title.
        let glyph = (isMuted ? NSImage(systemSymbolName: "bell.slash", accessibilityDescription: "Muted")
            : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: AgentKind.genericSymbol, accessibilityDescription: nil))?
            .withSymbolConfiguration(.init(pointSize: s(9), weight: .medium))
        fullWidth = Self.width(title: attributedTitle, image: glyph)
        image = isMuted || !isCompact ? glyph : nil
        contentTintColor = textColor
        layer?.cornerRadius = s(5)
        layer?.cornerCurve = .continuous
        applyFill()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private func applyFill() {
        withAppearance { layer?.backgroundColor = fill.cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFill()
    }

    /// The title, the symbol before it, and side padding.
    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width(title: attributedTitle, image: image), height: Self.height)
    }

    /// The chip's width with its symbol, compact or not: what the header asks before it decides.
    private(set) var fullWidth: CGFloat = 0

    private static func width(title: NSAttributedString, image: NSImage?) -> CGFloat {
        var width = title.size().width.rounded(.up) + s(14)
        if let image { width += image.size.width.rounded(.up) + s(5) }
        return width
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with event: NSEvent) { openMenu() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    @objc private func openMenu() {
        guard let menu = onMenu?() else { return }
        // Under the chip (a button is flipped).
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + s(4)), in: self)
    }
}

extension NSTextField {
    /// The room a label's text needs on one line, from its cell. A label placed by frame is sized from
    /// this: its `intrinsicContentSize` comes out a few points short of what the cell then wants, and the
    /// text truncates with room to spare.
    var textSize: NSSize {
        guard let cell else { return intrinsicContentSize }
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 10_000))
        return NSSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }
}

final class PaneHeader: NSView {
    static var height: CGFloat { s(24) }

    let chip = PaneHeaderChip()
    /// The program's name, for a pane with no agent.
    let program = NSTextField(labelWithString: "")
    let elapsed = NSTextField(labelWithString: "")
    /// Compact clickable git pill (`branch · +128 −32`): clicking opens the Changes inspector.
    let gitPill = NSButton()
    /// Compact clickable GitHub PR badge (`#42`): opens only verified `https://github.com/...` URLs.
    let prButton = NSButton()
    /// Subtle clickable Mouse / Select Mode toggle pill shown when the terminal app enables mouse reporting.
    let mouseModePill = NSButton()
    private(set) var isAppMouseModeActive = false
    private(set) var isSelectModeOverride = false
    /// Toggles temporary Select Mode (bypassing terminal app mouse reporting for drag selection).
    var onToggleSelectMode: (() -> Void)?
    let folder = NSTextField(labelWithString: "")
    /// Opens the inspector on Changes when `gitPill` or hover Changes button is clicked.
    var onShowChanges: (() -> Void)?
    /// Quick split action from header hover controls.
    var onSplitRight: (() -> Void)?
    /// Quick maximize/restore toggle from header hover controls.
    var onToggleMaximize: (() -> Void)?
    /// Quick Resolve action when the pane's agent needs attention / is done.
    var onResolve: (() -> Void)?
    /// Opens the PR URL in the browser (tests override this).
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private(set) var prURL: URL?
    /// Subtle hover-only quick action buttons (`Changes`, `Split`, `Maximize`, `Resolve`).
    /// Frame-positioned plain `NSView` (matching all other `PaneHeader` subviews; zero AutoLayout conflicts at width 0).
    let hoverActions = NSView()
    private let hoverChangesBtn = NSButton()
    private let hoverSplitBtn = NSButton()
    private let hoverMaxBtn = NSButton()
    private let hoverResolveBtn = NSButton()
    private var headerTracking: NSTrackingArea?
    private(set) var isHeaderHovered = false
    /// Room kept free at the trailing end for the pane's ×, hovered or not, so nothing moves on hover.
    var trailingReserve: CGFloat = 0 {
        didSet { if trailingReserve != oldValue { needsLayout = true } }
    }
    /// The clock, which tests set.
    var now: () -> Date = { Date() }
    private(set) var chrome = PaneChrome()
    private let bottomLine = CALayer()
    /// The pane's progress, over the bottom line: the header's height never changes for it.
    let progressBar = ProgressBarView()
    private var gitFullTitle: NSAttributedString?
    private var gitShortTitle: NSAttributedString?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        program.lineBreakMode = .byTruncatingTail
        elapsed.lineBreakMode = .byClipping
        // The folder's end is what tells two panes apart.
        folder.lineBreakMode = .byTruncatingHead
        // Its time is in the chip's description.
        elapsed.setAccessibilityElement(false)

        gitPill.isBordered = false
        gitPill.bezelStyle = .inline
        gitPill.imagePosition = .imageLeading
        gitPill.imageHugsTitle = true
        gitPill.refusesFirstResponder = true
        gitPill.target = self
        gitPill.action = #selector(gitPillClicked)
        gitPill.isHidden = true
        gitPill.setAccessibilityRole(.button)

        prButton.isBordered = false
        prButton.bezelStyle = .inline
        prButton.refusesFirstResponder = true
        prButton.target = self
        prButton.action = #selector(prButtonClicked)
        prButton.isHidden = true
        prButton.setAccessibilityRole(.button)

        mouseModePill.isBordered = false
        mouseModePill.wantsLayer = true
        mouseModePill.layer?.cornerRadius = s(4)
        mouseModePill.layer?.cornerCurve = .continuous
        mouseModePill.refusesFirstResponder = true
        mouseModePill.target = self
        mouseModePill.action = #selector(mouseModePillClicked)
        mouseModePill.isHidden = true
        mouseModePill.setAccessibilityRole(.button)

        hoverActions.alphaValue = 0
        hoverActions.isHidden = true
        hoverActions.wantsLayer = true
        hoverActions.layer?.cornerRadius = 4

        let configureHoverBtn = { (btn: NSButton, symbol: String, tip: String, action: Selector) in
            btn.isBordered = false
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: s(10), weight: .medium))
            btn.contentTintColor = Theme.secondaryText
            btn.toolTip = tip
            btn.refusesFirstResponder = true
            btn.target = self
            btn.action = action
            btn.setAccessibilityLabel(tip)
        }
        configureHoverBtn(hoverChangesBtn, "doc.text.magnifyingglass", "Show Changes", #selector(gitPillClicked))
        configureHoverBtn(hoverSplitBtn, "rectangle.split.2x1", "Split Right", #selector(hoverSplitClicked))
        configureHoverBtn(hoverMaxBtn, "arrow.up.left.and.arrow.down.right", "Maximize Pane", #selector(hoverMaxClicked))
        configureHoverBtn(hoverResolveBtn, "checkmark.circle", "Resolve Agent", #selector(hoverResolveClicked))
        for btn in [hoverResolveBtn, hoverChangesBtn, hoverSplitBtn, hoverMaxBtn] {
            hoverActions.addSubview(btn)
        }

        for view in [chip, program, elapsed, mouseModePill, gitPill, prButton, folder, hoverActions, progressBar] as [NSView] { addSubview(view) }
        applyScale()
        show(chrome)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func gitPillClicked() { onShowChanges?() }
    @objc private func hoverSplitClicked() { onSplitRight?() }
    @objc private func hoverMaxClicked() { onToggleMaximize?() }
    @objc private func hoverResolveClicked() { onResolve?() }
    @objc private func mouseModePillClicked() { onToggleSelectMode?() }

    /// Updates the Mouse / Select Mode indicator pill (hidden when the terminal app doesn't capture mouse).
    func updateMouseMode(active: Bool, selectMode: Bool) {
        guard active != isAppMouseModeActive || selectMode != isSelectModeOverride || mouseModePill.isHidden == active else { return }
        isAppMouseModeActive = active
        isSelectModeOverride = selectMode
        applyMouseModePill()
        needsLayout = true
    }

    private func applyMouseModePill() {
        mouseModePill.isHidden = !isAppMouseModeActive
        guard isAppMouseModeActive else { return }
        let title = isSelectModeOverride ? "Select Mode" : "Mouse"
        let fg: NSColor = isSelectModeOverride ? Theme.foreground : Theme.secondaryText
        mouseModePill.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: s(10), weight: .medium), .foregroundColor: fg]
        )
        mouseModePill.toolTip = isSelectModeOverride
            ? "Select Mode active — click to restore Mouse Mode (or ⌥-drag anytime)"
            : "App captures mouse — click for Select Mode or ⌥-drag to select text"
        mouseModePill.setAccessibilityLabel(isSelectModeOverride ? "Select Mode active. Click to restore Mouse Mode" : "Mouse Mode active. Click for Select Mode")
        withAppearance {
            mouseModePill.layer?.backgroundColor = (isSelectModeOverride
                ? Theme.accent.withAlphaComponent(0.28)
                : Theme.pill).cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let headerTracking { removeTrackingArea(headerTracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        headerTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        setHeaderHover(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHeaderHover(false)
    }

    func setHeaderHover(_ hovered: Bool) {
        guard isHeaderHovered != hovered else { return }
        isHeaderHovered = hovered
        let hasAny = onShowChanges != nil || onSplitRight != nil || onToggleMaximize != nil || onResolve != nil
        hoverChangesBtn.isHidden = chrome.git == nil || onShowChanges == nil
        hoverSplitBtn.isHidden = onSplitRight == nil
        hoverMaxBtn.isHidden = onToggleMaximize == nil
        hoverResolveBtn.isHidden = !(chrome.agent?.needsAttention == true && onResolve != nil)
        hoverActions.isHidden = !(hovered && hasAny)
        hoverActions.alphaValue = hovered && hasAny ? 1 : 0
        withAppearance { hoverActions.layer?.backgroundColor = Theme.sidebar.withAlphaComponent(0.92).cgColor }
        needsLayout = true
    }

    @objc private func prButtonClicked() {
        guard let prURL else { return }
        openURL(prURL)
    }

    /// Fonts at the current zoom.
    func applyScale() {
        program.font = .systemFont(ofSize: s(11), weight: .medium)
        program.textColor = Theme.secondaryText
        elapsed.font = .monospacedDigitSystemFont(ofSize: s(11), weight: .regular)
        elapsed.textColor = Theme.dimText
        folder.font = .systemFont(ofSize: s(11))
        folder.textColor = Theme.dimText
        gitPill.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: s(9), weight: .medium))
        gitPill.contentTintColor = Theme.faintText
        chip.apply()
        updateGitControls()
        applyMouseModePill()
        needsLayout = true
    }

    func show(_ chrome: PaneChrome) {
        self.chrome = chrome
        if let agent = chrome.agent {
            chip.show(text: chrome.chipTitle ?? "", mark: agent.mark, muted: agent.isMuted, symbol: agent.kindSymbolName)
        }
        progressBar.progress = chrome.progress
        chip.isHidden = chrome.agent == nil
        program.isHidden = chrome.agent != nil
        program.stringValue = chrome.program
        program.setAccessibilityLabel("Program \(chrome.program)")
        folder.stringValue = chrome.folder ?? ""
        folder.toolTip = chrome.cwd
        folder.setAccessibilityLabel(chrome.folder.map { "Folder \($0)" })
        updateGitControls()
        refreshElapsed()
        needsLayout = true
    }

    /// Rebuilds the inline `gitPill` (`branch · +128 −32`) and `prButton` (`#42`) from `chrome.git`.
    private func updateGitControls() {
        guard let git = chrome.git else {
            gitFullTitle = nil
            gitShortTitle = nil
            gitPill.isHidden = true
            prButton.isHidden = true
            prURL = nil
            return
        }
        let branchFont = NSFont.systemFont(ofSize: s(11), weight: .regular)
        let deltaFont = NSFont.monospacedDigitSystemFont(ofSize: s(10.5), weight: .regular)
        let short = NSAttributedString(string: git.place, attributes: [.font: branchFont, .foregroundColor: Theme.secondaryText])
        let full = NSMutableAttributedString(attributedString: short)
        if let total = git.changes?.total, total.files > 0 {
            if let added = total.added, let removed = total.removed {
                full.append(NSAttributedString(string: " · ", attributes: [.font: deltaFont, .foregroundColor: Theme.faintText]))
                full.append(NSAttributedString(string: "+\(added)", attributes: [.font: deltaFont, .foregroundColor: Theme.success]))
                full.append(NSAttributedString(string: " \u{2212}\(removed)", attributes: [.font: deltaFont, .foregroundColor: Theme.danger]))
            } else {
                full.append(NSAttributedString(string: " · \(total.files)f", attributes: [.font: deltaFont, .foregroundColor: Theme.secondaryText]))
            }
        }
        gitShortTitle = short
        gitFullTitle = full
        gitPill.attributedTitle = full
        let spokenChanges = ChangeCountText.spoken(git.changes)
        let tip = [git.summary, spokenChanges.map { "\($0). Show changes" } ?? "Show changes"]
            .filter { !$0.isEmpty }.joined(separator: " — ")
        gitPill.toolTip = tip
        gitPill.setAccessibilityLabel("Branch \(git.place)" + (spokenChanges.map { ", \($0)" } ?? "") + ". Show changes")

        if let pr = git.pr {
            let (word, color) = GitStrip.describe(pr.state)
            let prTitle = NSMutableAttributedString(string: "#\(pr.number)", attributes: [
                .font: NSFont.systemFont(ofSize: s(11), weight: .medium), .foregroundColor: Theme.accent,
            ])
            if !word.isEmpty {
                prTitle.append(NSAttributedString(string: " \(word)", attributes: [
                    .font: NSFont.systemFont(ofSize: s(10.5)), .foregroundColor: color,
                ]))
            }
            prButton.attributedTitle = prTitle
            prButton.toolTip = [pr.title, pr.url].compactMap { $0 }.joined(separator: "\n")
            prButton.setAccessibilityLabel("Pull request #\(pr.number)" + (word.isEmpty ? "" : ", \(word)"))
            // Only GitHub pull request pages open (same security invariant as GitStrip).
            prURL = pr.url.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" && $0.host == "github.com" ? $0 : nil }
            prButton.isEnabled = prURL != nil
        } else {
            prURL = nil
            prButton.isHidden = true
        }
    }

    /// The time moved on (the app's 30 s clock, and every sync).
    func refreshElapsed() {
        let now = now()
        let text = chrome.elapsed(now: now)
        if elapsed.stringValue != text {
            elapsed.stringValue = text
            needsLayout = true
        }
        let spoken = chrome.spokenAgent(now: now)
        chip.setAccessibilityLabel(spoken)
        chip.toolTip = spoken
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        // Only the bottom edge: a 1 pt line drawn by a sublayer.
        bottomLine.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        withAppearance {
            layer?.backgroundColor = Theme.sidebar.cgColor
            bottomLine.backgroundColor = Theme.divider.cgColor
            if isAppMouseModeActive {
                mouseModePill.layer?.backgroundColor = (isSelectModeOverride
                    ? Theme.accent.withAlphaComponent(0.28)
                    : Theme.pill).cgColor
            }
        }
        if bottomLine.superlayer == nil { layer?.addSublayer(bottomLine) }
    }

    /// By hand: the chip (or the program) keeps its whole width; in a narrow pane the time goes first,
    /// then the folder. The folder ends before the ×'s room.
    override func layout() {
        super.layout()
        needsDisplay = true
        let gap = s(8)
        let limit = bounds.width - trailingReserve
        func place(_ view: NSView, x: CGFloat, width: CGFloat, height: CGFloat) {
            let frame = NSRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
            if view.frame != frame { view.frame = frame }
        }
        let barFrame = NSRect(x: 0, y: bounds.height - ProgressBarView.height, width: bounds.width, height: ProgressBarView.height)
        if progressBar.frame != barFrame { progressBar.frame = barFrame }
        var x = s(8)
        let lead: NSView = chrome.agent == nil ? program : chip
        if chrome.agent != nil {
            // The symbol shows where the chip fits with it; a narrower pane keeps the whole title instead.
            let compact = chip.fullWidth > limit - x
            if chip.isCompact != compact { chip.isCompact = compact }
        }
        let leadSize = chrome.agent == nil ? program.textSize : chip.intrinsicContentSize
        let leadWidth = min(leadSize.width.rounded(.up), max(0, limit - x))
        place(lead, x: x, width: leadWidth, height: leadSize.height)
        x += leadWidth

        // Optional Mouse / Select Mode indicator pill right after the lead chip/program.
        if isAppMouseModeActive {
            let pillW = mouseModePill.attributedTitle.size().width.rounded(.up) + s(12)
            let pillH = s(16)
            if limit - x >= gap + pillW {
                mouseModePill.isHidden = false
                place(mouseModePill, x: x + gap, width: pillW, height: pillH)
                x += gap + pillW
            } else {
                mouseModePill.isHidden = true
            }
        } else {
            mouseModePill.isHidden = true
        }

        let elapsedSize = elapsed.textSize
        let folderSize = folder.textSize
        let elapsedWidth = elapsed.stringValue.isEmpty ? 0 : elapsedSize.width.rounded(.up)
        let folderWidth = folder.stringValue.isEmpty ? 0 : folderSize.width.rounded(.up)
        let folderLeast = min(folderWidth, s(56))

        if chrome.git == nil {
            gitPill.isHidden = true
            prButton.isHidden = true
            let showsElapsed = elapsedWidth > 0 && limit - x >= gap + elapsedWidth + (folderWidth > 0 ? gap + folderLeast : 0)
            elapsed.isHidden = !showsElapsed
            if showsElapsed {
                place(elapsed, x: x + gap, width: elapsedWidth, height: elapsedSize.height)
                x += gap + elapsedWidth
            }
            let room = limit - x - gap
            let showsFolder = folderWidth > 0 && room >= folderLeast
            folder.isHidden = !showsFolder
            if showsFolder {
                let width = min(folderWidth, room)
                place(folder, x: limit - width, width: width, height: folderSize.height)
            }
            positionHoverActions(limit: limit)
            return
        }

        // With git info folded into the header: keep `lead` full-width, show `gitPill` (+ `prButton`
        // when present), then `folder` and `elapsed` in whatever space remains.
        var right = limit
        let pillHeight = s(18)

        // Measure git pill full & branch-only widths.
        func pillWidth(for title: NSAttributedString?) -> CGFloat {
            guard let title else { return 0 }
            let iconW = gitPill.image?.size.width.rounded(.up) ?? 0
            return title.size().width.rounded(.up) + (iconW > 0 ? iconW + s(4) : 0) + s(4)
        }
        let fullGitW = pillWidth(for: gitFullTitle)
        let shortGitW = pillWidth(for: gitShortTitle)
        let prSize = chrome.git?.pr != nil ? prButton.fittingSize : .zero
        let prW = chrome.git?.pr != nil ? prSize.width.rounded(.up) : 0

        // Reserve room for git pill (prefer full with +N −M, fall back to branch-only).
        var chosenGitTitle: NSAttributedString?
        var chosenGitW: CGFloat = 0
        if fullGitW > 0 && limit - x >= gap + fullGitW {
            chosenGitTitle = gitFullTitle
            chosenGitW = fullGitW
        } else if shortGitW > 0 && limit - x >= gap + shortGitW {
            chosenGitTitle = gitShortTitle
            chosenGitW = shortGitW
        }

        let showsPR = prW > 0 && chosenGitW > 0 && limit - x >= gap + chosenGitW + gap + prW
        let gitBlockW = chosenGitW + (showsPR ? gap + prW : 0)

        // Place elapsed on the left if it fits alongside the git block.
        let showsElapsed = elapsedWidth > 0 && limit - x >= gap + elapsedWidth + (gitBlockW > 0 ? gap + gitBlockW : 0)
        elapsed.isHidden = !showsElapsed
        if showsElapsed {
            place(elapsed, x: x + gap, width: elapsedWidth, height: elapsedSize.height)
            x += gap + elapsedWidth
        }

        // Place folder at the trailing edge if there's room past the git block.
        let folderRoom = right - x - (gitBlockW > 0 ? gap + gitBlockW : 0) - gap
        let showsFolder = folderWidth > 0 && folderRoom >= folderLeast
        folder.isHidden = !showsFolder
        if showsFolder {
            let width = min(folderWidth, folderRoom)
            right -= width
            place(folder, x: right, width: width, height: folderSize.height)
            right -= gap
        }

        prButton.isHidden = !showsPR
        if showsPR {
            right -= prW
            place(prButton, x: right, width: prW, height: pillHeight)
            right -= gap
        }

        gitPill.isHidden = chosenGitW == 0
        if let title = chosenGitTitle, chosenGitW > 0 {
            if gitPill.attributedTitle != title { gitPill.attributedTitle = title }
            right -= chosenGitW
            place(gitPill, x: right, width: chosenGitW, height: pillHeight)
        }
        positionHoverActions(limit: limit)
    }

    private func positionHoverActions(limit: CGFloat) {
        guard !hoverActions.isHidden else { return }
        let visible = [hoverResolveBtn, hoverChangesBtn, hoverSplitBtn, hoverMaxBtn].filter { !$0.isHidden }
        guard !visible.isEmpty else {
            hoverActions.isHidden = true
            return
        }
        let btnSize = s(18)
        let gap: CGFloat = 2
        let pad: CGFloat = 3
        let w = pad * 2 + CGFloat(visible.count) * btnSize + CGFloat(max(0, visible.count - 1)) * gap
        let h = min(bounds.height - 2, max(s(18), btnSize))
        let frame = NSRect(x: max(s(8), limit - w), y: ((bounds.height - h) / 2).rounded(), width: w, height: h)
        if hoverActions.frame != frame { hoverActions.frame = frame }
        var x = pad
        let y = ((h - btnSize) / 2).rounded()
        for btn in visible {
            let bf = NSRect(x: x, y: y, width: btnSize, height: btnSize)
            if btn.frame != bf { btn.frame = bf }
            x += btnSize + gap
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
        if !gitPill.isHidden { addCursorRect(gitPill.frame, cursor: .pointingHand) }
        if !prButton.isHidden, prURL != nil { addCursorRect(prButton.frame, cursor: .pointingHand) }
        if !mouseModePill.isHidden { addCursorRect(mouseModePill.frame, cursor: .pointingHand) }
    }
}

extension PaneHostView {
    /// Where the things that float over the terminal's top go (the restored note, the find bar): just
    /// under the header.
    static var belowHeader: CGFloat { PaneHeader.height + padding + 2 }

    /// The header, the outline and the ask bar follow `chrome`.
    func updateChrome() {
        let wasDone = previousAgentMark == .done
        let newMark = chrome.agent?.mark
        previousAgentMark = newMark
        header.show(chrome)
        updateAskBar()
        updateAnswerBar()
        if newMark == .done, !wasDone, chrome.agent?.needsAttention == true {
            triggerReviewPulse()
        }
        updateOutline()
        needsLayout = true
    }

    /// The header's time, from the app's 30 s clock.
    func refreshElapsed() { header.refreshElapsed() }

    /// Whether the semantic border shows: `action` (amber), `error` (red), or active `review` green pulse.
    var showsNeedsYouOutline: Bool { chrome.agent?.mark == .needsYou || chrome.agent?.mark == .error }

    func triggerReviewPulse() {
        reviewPulseActive = true
        updateOutline()
        reviewPulseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.reviewPulseActive = false
                self?.updateOutline()
            }
        }
        reviewPulseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    /// Semantic pane outline: `outline` is strictly amber (`needsYou`) or red (`error`);
    /// a brief 1.2s green `donePulseLayer` fires on completion without hijacking `outline`.
    func updateOutline() {
        let ring = isFocusedPane && showsFocusRing
        let frame = ring ? bounds.insetBy(dx: 1, dy: 1) : bounds
        let radius: CGFloat = ring ? 3 : 4
        let borderColor: NSColor?
        if chrome.agent?.mark == .error {
            borderColor = Theme.danger
        } else if chrome.agent?.mark == .needsYou {
            borderColor = Theme.caution
        } else {
            borderColor = nil
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.isHidden = borderColor == nil
        outline.frame = frame
        outline.cornerRadius = radius
        outline.borderWidth = 1.5
        if let borderColor {
            withAppearance { outline.borderColor = borderColor.cgColor }
        }
        donePulseLayer.isHidden = !(reviewPulseActive && borderColor == nil)
        donePulseLayer.frame = frame
        donePulseLayer.cornerRadius = radius
        donePulseLayer.borderWidth = 1.5
        if !donePulseLayer.isHidden {
            withAppearance { donePulseLayer.borderColor = Theme.success.cgColor }
        }
        CATransaction.commit()
    }
}
