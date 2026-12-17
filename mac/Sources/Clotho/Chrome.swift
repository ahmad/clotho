import AppKit
import ClothoKit
import QuartzCore

// The native chrome around the panes: a sidebar of workspaces and a tab
// bar for the focused workspace. Both redraw from the model on every change.

/// Where the pointer is, for hover. Hover state is always recomputed from this, so it can't go stale.
@MainActor
enum Pointer {
    enum Simulation: Equatable {
        /// The real pointer.
        case off
        /// Tests and the TypeText aids: the pointer is here, in screen coordinates, over our window.
        case at(NSPoint)
        /// Tests: the pointer is outside every window of ours.
        case away
    }
    static var simulation = Simulation.off

    /// Whether the pointer is over `view`'s visible part, in its window, with no other app's window (or
    /// one of ours at the same level) on top.
    static func isOver(_ view: NSView) -> Bool {
        guard let window = view.window, !view.isHiddenOrHasHiddenAncestor else { return false }
        let screen: NSPoint
        switch simulation {
        case .away:
            return false
        case .at(let point):
            screen = point
        case .off:
            guard window.isVisible else { return false }
            screen = NSEvent.mouseLocation
            guard isOnTop(window, at: screen) else { return false }
        }
        return visiblePart(of: view).contains(view.convert(window.convertPoint(fromScreen: screen), from: nil))
    }

    /// The part of `view` that can be seen. Since macOS 14 a view that doesn't clip to its bounds (the
    /// default) reports a visibleRect reaching past them, over everything visible in its scroll view, so it
    /// is cut back to the bounds here. Without that, every row counted as "under the pointer" whenever the
    /// pointer was anywhere over the sidebar, and the rows that never got an enter event never got an exit.
    static func visiblePart(of view: NSView) -> NSRect { view.visibleRect.intersection(view.bounds) }

    /// Our window is the top one at `point`, or only our own tooltips and expansion tips are above it.
    private static func isOnTop(_ window: NSWindow, at point: NSPoint) -> Bool {
        let top = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        if top == window.windowNumber { return true }
        guard let above = NSApp.window(withWindowNumber: top) else { return false }
        return above.level > window.level
    }
}

/// A clickable row or tab: highlights on hover and when selected, with an optional close button.
class ChromeItem: NSView, HoverRefreshing, NSDraggingSource {
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onClose: (() -> Void)?
    var contextMenu: (() -> NSMenu?)?
    var isSelected = false { didSet { updateColors() } }
    /// A highlight colour (a workspace's, WorkspaceHighlight.swift): a faint tint under the row. Selected,
    /// the selection's fill lies over the resting tint, so the row keeps its colour, and shows the selection
    /// by brightness, its bar and its semibold title.
    var highlight: NSColor? {
        didSet { if highlight != oldValue { updateColors() } }
    }
    /// A keyboard cursor ring (the sidebar has keyboard focus and this is its current row).
    var showsCursor = false {
        didSet {
            layer?.borderWidth = showsCursor ? s(1.5) : 0
            layer?.borderColor = Theme.accent.withAlphaComponent(0.8).cgColor
        }
    }

    /// The title's color when not selected (nil: dim, as before), and when selected.
    var restingTextColor: NSColor?
    private(set) var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            updateColors()
            onHoverChanged?(hovering)
        }
    }
    /// The pointer came over the item, or left it.
    var onHoverChanged: ((Bool) -> Void)?
    /// Rows with an attributed title keep its colors on hover and selection.
    var colorsOwnTitle = false
    var selectedColor = Theme.background
    var hoverColor = Theme.hover
    /// Whether the close button also shows on the selected item (tabs), or only under the pointer
    /// (workspace rows).
    var closeShowsWhenSelected = true { didSet { updateColors() } }
    /// Whether the trailing button (close, or a workspace row's +) has something to do.
    var hasTrailingAction: Bool { onClose != nil }
    /// Called whenever the close button is shown or hidden.
    func closeVisibilityChanged() {}

    /// How selection shows. `.row` (workspaces): the selection fill, a bar on the leading edge and a semibold
    /// title. `.tab`: the selection fill, an underline and a semibold title. Both turn grey while the window
    /// isn't key, as macOS does (`look`). `.plain` keeps the old look (selectedColor), and only hovers.
    enum SelectionStyle { case plain, row, tab }
    var selectionStyle = SelectionStyle.plain {
        didSet { installMarker(); updateColors() }
    }
    /// The selection bar (rows) or underline (tabs).
    private let marker = NSView()
    private var keyObservers: [NSObjectProtocol] = []

    let label = NSTextField(labelWithString: "")
    let closeButton = NSButton()

    init(closable: Bool) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = s(6)
        label.font = NSFont.systemFont(ofSize: s(12))
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)

        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?
            .withSymbolConfiguration(.init(pointSize: s(9), weight: .semibold))
        closeButton.isBordered = false
        closeButton.contentTintColor = Theme.dimText
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isHidden = true
        if closable { addSubview(closeButton) }

        var constraints = [
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(10)),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if closable {
            constraints += [
                closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-6)),
                closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
                closeButton.widthAnchor.constraint(equalToConstant: s(16)),
                closeButton.heightAnchor.constraint(equalToConstant: s(16)),
                label.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: s(-4)),
            ]
        } else {
            constraints.append(label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: s(-10)))
        }
        NSLayoutConstraint.activate(constraints)
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        // An item that appears or scrolls under a pointer that isn't moving gets no mouseEntered (or
        // mouseExited), so where the pointer is now decides. AppKit calls this when the view enters a
        // window and when its visible rect changes.
        refreshHover()
    }

    /// Whether the pointer is over the visible part of this item, in its window, with no other window on top.
    func pointerIsOver() -> Bool { Pointer.isOver(self) }

    /// Hover follows where the pointer is now, never the event history: a mouseEntered that arrives late
    /// (the row moved, the pointer left) is checked against the pointer, and the sidebar calls this on
    /// every row whenever rows move, scroll, or the window or app loses focus.
    func refreshHover() { hovering = pointerIsOver() }

    override func mouseEntered(with event: NSEvent) { refreshHover() }
    override func mouseExited(with event: NSEvent) { hovering = false }

    /// For tests: hover as if the pointer came over the item or left it.
    func setHovering(_ on: Bool) { hovering = on }
    var isHovering: Bool { hovering }

    /// A click on a row or tab acts even when the window is in the background, the way Finder's
    /// sidebar does, instead of only bringing the window forward (which felt like a missed click).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        mouseDownAt = event.locationInWindow
        if event.clickCount == 2 { onDoubleClick?() } else { onClick?() }
    }

    // MARK: Dragging (Drag.swift has the drop side)

    /// What dragging this item carries (a tab or a workspace); nil: it doesn't drag.
    var dragPayload: (() -> ChromeDrag.Payload?)?
    private var mouseDownAt: NSPoint?

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownAt, !ChromeDrag.isActive, !isEditing, let payload = dragPayload?() else { return }
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) > 4 else { return }
        mouseDownAt = nil
        let item = NSPasteboardItem()
        item.setString(payload.encoded, forType: ChromeDrag.type)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(bounds, contents: snapshot())
        ChromeDrag.begin(payload)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) { mouseDownAt = nil }

    /// The item as it looks now, for the drag image.
    private func snapshot() -> NSImage {
        let image = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            image.addRepresentation(rep)
        }
        return image
    }

    @objc private func closeTapped() { onClose?() }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        session.animatesToStartingPositionsOnCancelOrFail = true
        alphaValue = 0.35
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        alphaValue = 1
        ChromeDrag.end()
    }

    // MARK: Inline rename

    private(set) var editor: NSTextField?
    private var commitEdit: ((String) -> Void)?
    private var clickMonitor: Any?
    /// Called once an edit ends, committed or not.
    var onEditingEnded: (() -> Void)?
    var isEditing: Bool { editor != nil }

    /// Swaps the title for a field with `text` selected, as Finder does. Return or clicking anywhere
    /// else commits; Esc cancels.
    func beginEditing(_ text: String, commit: @escaping (String) -> Void) {
        guard editor == nil, let window else { return }
        let field = NSTextField(string: text)
        field.font = label.font
        field.alignment = label.alignment
        field.textColor = Theme.foreground
        field.backgroundColor = Theme.background
        field.drawsBackground = true
        field.isBordered = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.wantsLayer = true
        field.layer?.cornerRadius = s(3)
        field.layer?.borderWidth = 1
        field.layer?.borderColor = Theme.accent.cgColor
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: label.leadingAnchor, constant: s(-3)),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-6)),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        label.isHidden = true
        closeButton.isHidden = true
        editor = field
        closeVisibilityChanged()
        commitEdit = commit
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        // A click outside the field commits, even on views that don't take focus (other rows, the bar).
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, let field = editor, event.window === field.window,
               !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) {
                endEditing(commit: true)
            }
            return event
        }
    }

    func endEditing(commit: Bool) {
        guard let field = editor else { return }
        if UserDefaults.standard.bool(forKey: "TraceFocus") { log("focus: inline edit of \(label.stringValue) ends, commit \(commit)") }
        editor = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        let done = commitEdit
        commitEdit = nil
        field.delegate = nil
        // The commit runs first, so the label comes back already showing the new title.
        if commit { done?(text) }
        field.removeFromSuperview()
        label.isHidden = false
        updateColors()
        onEditingEnded?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withAppearance { updateColors() }
    }

    /// Tests only, like `Pointer.simulation`: whether items draw as in the key window (nil: ask the window).
    static var keyWindowOverride: Bool?

    /// Dynamic colours (the theme's, the system's) resolve for this view's appearance, also when `isSelected`
    /// or `highlight` changes outside drawing.
    func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance { applyColors() }
    }

    func applyColors() {
        closeButton.isHidden = !(hovering || (isSelected && closeShowsWhenSelected)) || !hasTrailingAction || editor != nil
        closeVisibilityChanged()
        let active = Self.keyWindowOverride ?? window?.isKeyWindow ?? true
        let look = Self.look(style: selectionStyle, selected: isSelected, hovering: hovering, active: active,
                             highlight: highlight, dark: effectiveAppearance.isDark, restingText: restingTextColor,
                             plain: (selectedColor, hoverColor))
        layer?.backgroundColor = look.fill.cgColor
        guard selectionStyle != .plain else {
            if !colorsOwnTitle { label.textColor = look.text }
            return
        }
        marker.isHidden = look.marker == nil
        if let color = look.marker { marker.layer?.backgroundColor = color.cgColor }
        if !colorsOwnTitle { label.textColor = look.text }
        // Only the weight changes: Tab widths are constraints and row names truncate, so nothing moves.
        if let size = label.font?.pointSize {
            let font = NSFont.systemFont(ofSize: size, weight: look.weight)
            if label.font != font { label.font = font }
        }
        if showsCursor { layer?.borderColor = Theme.accent.withAlphaComponent(0.8).cgColor }
    }

    /// How an item looks in one state.
    struct ChromeLook: Equatable {
        /// The layer's fill. A selected fill is already composited into one sRGB colour for the current
        /// appearance; the rest are the tokens themselves (clear at rest).
        var fill: NSColor
        /// The selection bar or underline; nil hides it.
        var marker: NSColor?
        var text: NSColor
        /// The title's weight (`.row` and `.tab`; `.plain` items keep their font).
        var weight: NSFont.Weight
    }

    /// The look of an item. Call it with the item's appearance current: a selected fill is resolved here.
    /// - `.plain` (agent rows, disclosure rows, New Workspace): its own `plain` colours, as before; hover only
    ///   in practice.
    /// - Resting: clear, the resting text (dim by default), regular.
    /// - Hovered: the faint neutral `Theme.hover`; the text stays.
    /// - Selected, hovered or not: the accent at `Theme.selectionAlpha` (dimText at
    ///   `inactiveSelectionAlpha` while the window isn't key) over the highlight's resting tint, or over
    ///   nothing; the foreground text, semibold on rows and Tabs, and the marker in the accent (dimText
    ///   inactive). The fill differs from hover by brightness, never by hue alone.
    /// - A highlight, not selected: the highlight at its resting or hover opacity, key window or not.
    static func look(style: SelectionStyle, selected: Bool, hovering: Bool, active: Bool, highlight: NSColor?,
                     dark: Bool, restingText: NSColor? = nil,
                     plain: (selected: NSColor, hover: NSColor) = (Theme.background, Theme.hover)) -> ChromeLook {
        guard style != .plain else {
            return ChromeLook(fill: selected ? plain.selected : hovering ? plain.hover : .clear, marker: nil,
                              text: selected ? Theme.foreground : Theme.dimText, weight: .regular)
        }
        if selected {
            let tint = active ? Theme.accent : Theme.dimText
            let base = highlight?.withAlphaComponent(WorkspaceHighlights.alpha(dark: dark, hovering: false)) ?? .clear
            let fill = composite(tint, alpha: active ? Theme.selectionAlpha : Theme.inactiveSelectionAlpha, over: base)
            return ChromeLook(fill: fill, marker: tint, text: Theme.foreground, weight: .semibold)
        }
        let fill = highlight.map { $0.withAlphaComponent(WorkspaceHighlights.alpha(dark: dark, hovering: hovering)) }
            ?? (hovering ? Theme.hover : .clear)
        return ChromeLook(fill: fill, marker: nil, text: restingText ?? Theme.dimText, weight: .regular)
    }

    /// `top` at `alpha` laid over `base` (which carries its own alpha), as one sRGB colour: the "over"
    /// operator, alpha a2 + a1(1 − a2).
    static func composite(_ top: NSColor, alpha: CGFloat, over base: NSColor) -> NSColor {
        let t = top.usingColorSpace(.sRGB) ?? top, b = base.usingColorSpace(.sRGB) ?? base
        let a2 = alpha * t.alphaComponent, a1 = b.alphaComponent
        let a = a2 + a1 * (1 - a2)
        guard a > 0 else { return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0) }
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { (x * a2 + y * a1 * (1 - a2)) / a }
        return NSColor(srgbRed: mix(t.redComponent, b.redComponent), green: mix(t.greenComponent, b.greenComponent),
                       blue: mix(t.blueComponent, b.blueComponent), alpha: a)
    }

    /// VoiceOver says "selected" on the selected Tab and Workspace row, as on the Overview's cards.
    override func isAccessibilitySelected() -> Bool { selectionStyle != .plain && isSelected }

    private func installMarker() {
        guard selectionStyle != .plain, marker.superview == nil else { return }
        marker.wantsLayer = true
        marker.translatesAutoresizingMaskIntoConstraints = false
        addSubview(marker, positioned: .below, relativeTo: nil)
        switch selectionStyle {
        case .row:
            // A 3 pt bar on the leading edge, inside the rounded highlight.
            marker.layer?.cornerRadius = s(1.5)
            NSLayoutConstraint.activate([
                marker.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(2.5)),
                marker.widthAnchor.constraint(equalToConstant: s(3)),
                marker.topAnchor.constraint(equalTo: topAnchor, constant: s(4)),
                marker.bottomAnchor.constraint(equalTo: bottomAnchor, constant: s(-4)),
            ])
        case .tab:
            // A 3 pt underline along the bottom edge.
            marker.layer?.cornerRadius = s(1)
            NSLayoutConstraint.activate([
                marker.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(8)),
                marker.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-8)),
                marker.heightAnchor.constraint(equalToConstant: s(3)),
                marker.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        case .plain:
            break
        }
    }

    // Selection turns grey while the window isn't key, and back to the accent when it is.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        guard let window, selectionStyle != .plain else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateColors() }
            })
        }
        updateColors()
    }
}

extension ChromeItem: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            endEditing(commit: true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            endEditing(commit: false)
            return true
        default:
            return false
        }
    }

    // Focus moving elsewhere (another window, the terminal) commits too.
    func controlTextDidEndEditing(_ obj: Notification) { endEditing(commit: true) }
}

/// Titles the user just committed in place. The rename takes a round trip to the daemon, and the
/// views redraw from the model meanwhile, so each shows its held title until the model has the new
/// one. A rename that never arrives (it failed) lets go after a few seconds.
struct HeldTitles<Key: Hashable> {
    static var lifetime: TimeInterval { 3 }
    private var held: [Key: (from: String?, to: String, until: Date)] = [:]

    /// `from` is the title the model has. Renaming again before it caught up keeps the first one.
    mutating func hold(_ key: Key, from: String?, to: String) {
        var from = from
        if let earlier = held[key], Date() < earlier.until { from = earlier.from }
        held[key] = (from, to, Date().addingTimeInterval(Self.lifetime))
    }

    /// The title to show instead of the model's, while the model still has the old one.
    mutating func title(for key: Key, model: String?) -> String? {
        guard let entry = held[key] else { return nil }
        if model == entry.from, Date() < entry.until { return entry.to }
        held[key] = nil
        return nil
    }
}

final class TabBarView: NSView {
    static var height: CGFloat { s(40) }

    /// While the Overview covers the window: nothing here is in the accessibility tree, as nothing here
    /// takes a click or the keyboard (the rule is in ChangesDiffView.swift). Not `isHidden`: that is the
    /// view's own shown or hidden state.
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

    var onSelect: ((TabID) -> Void)?
    var onClose: ((TabID) -> Void)?
    /// A tab's title was edited in place (an empty title goes back to the pane's).
    var onRename: ((TabID, String) -> Void)?
    var onNewTab: (() -> Void)?
    /// After an inline edit ends, so the terminal can take focus back.
    var onEditingEnded: (() -> Void)?
    /// Rich right-click context menu for each tab (`Rename`, `New Worktree Tab`, `Duplicate`,
    /// `Open Beside`, `Move to Workspace`, `Close Others`, `Close`).
    var tabContextMenu: ((TabID) -> NSMenu)?

    // Dragging tabs (Drag.swift): to reorder in the bar, or onto a workspace in the sidebar.
    /// The machine and workspace the bar shows, which a dragged tab carries.
    var machine: MachineKey = AppDelegate.localKey
    var workspace: WorkspaceID?
    /// Whether tabs can be dragged now (the machine's daemon has `move`).
    var canDrag: () -> Bool = { false }
    /// A tab dropped at `index` among the others.
    var onMoveTab: ((TabID, Int) -> Void)?
    /// The tabs in order, for drop positions.
    private(set) var order: [TabID] = []
    let dropLine = DropIndicator()

    private let tabsScroll = NSScrollView()
    private let stack = NSStackView()
    private var tabsScrollWidth: NSLayoutConstraint!
    private let leadingFade = CAGradientLayer()
    private let trailingFade = CAGradientLayer()
    private var items: [TabID: (item: ChromeItem, title: String, custom: String?)] = [:]
    /// The latest update, held back while a title is being edited so the field isn't rebuilt away.
    private var pending: (() -> Void)?
    /// The latest update, to redraw once a held title lets go.
    private var latest: (() -> Void)?
    private var heldTitles = HeldTitles<TabID>()
    private let addButton = NSButton()
    /// A small spinner after the +, while something that ends in a new Tab is under way (a worktree being
    /// made). Its words are the tooltip and what VoiceOver says. Nil: no spinner, and no room taken; while it
    /// shows, the tabs share the bar less its room (`tabWidth`).
    var busyText: String? {
        didSet {
            guard busyText != oldValue else { return }
            busySpinner.toolTip = busyText
            busySpinner.setAccessibilityLabel(busyText)
            busySpinner.isHidden = busyText == nil
            if busyText == nil { busySpinner.stopAnimation(nil) } else { busySpinner.startAnimation(nil) }
            // Now, not in the next layout pass: the spinner is never drawn over the bar's edge.
            fitTabWidths()
            needsLayout = true
        }
    }
    let busySpinner = NSProgressIndicator()
    /// The bar's own constraints, with their sizes at 100%.
    private var scaled: [(NSLayoutConstraint, CGFloat)] = []

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withAppearance {
            layer?.backgroundColor = Theme.sidebar.cgColor
            updateOverflowFades()
        }
    }

    /// Re-applies the app zoom to what's built once, and builds the tabs again: their fonts, insets and
    /// agent marks are made at the zoom of the moment, and `update` leaves tabs that didn't change alone.
    func applyScale() {
        for (constraint, points) in scaled { constraint.constant = s(points) }
        stack.spacing = s(4)
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")?
            .withSymbolConfiguration(.init(pointSize: s(12), weight: .medium))
        applyBreadcrumb()
        lastShape = nil
        latest?()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Theme.sidebar.cgColor
        stack.orientation = .horizontal
        stack.spacing = s(4)
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false

        tabsScroll.documentView = stack
        tabsScroll.drawsBackground = false
        tabsScroll.hasHorizontalScroller = false
        tabsScroll.hasVerticalScroller = false
        tabsScroll.borderType = .noBorder
        tabsScroll.contentView.postsBoundsChangedNotifications = true
        tabsScroll.translatesAutoresizingMaskIntoConstraints = false
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: tabsScroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateOverflowFades() }
        }

        addSubview(breadcrumbLabel)
        addSubview(tabsScroll)

        for fade in [leadingFade, trailingFade] {
            fade.startPoint = CGPoint(x: 0, y: 0.5)
            fade.endPoint = CGPoint(x: 1, y: 0.5)
            fade.isHidden = true
            layer?.addSublayer(fade)
        }

        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")?
            .withSymbolConfiguration(.init(pointSize: s(11), weight: .medium))
        addButton.isBordered = false
        addButton.contentTintColor = Theme.dimText
        addButton.target = self
        addButton.action = #selector(addTapped)
        addButton.toolTip = "New Tab (⌘T)"
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(addButton)
        busySpinner.style = .spinning
        busySpinner.controlSize = .small
        busySpinner.isDisplayedWhenStopped = false
        busySpinner.isHidden = true
        busySpinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(busySpinner)
        NSLayoutConstraint.activate([
            busySpinner.leadingAnchor.constraint(equalTo: addButton.trailingAnchor, constant: 2),
            busySpinner.centerYAnchor.constraint(equalTo: addButton.centerYAnchor),
        ])

        tabsScrollWidth = tabsScroll.widthAnchor.constraint(equalToConstant: 0)
        tabsScrollWidth.priority = NSLayoutConstraint.Priority(495)

        // Built once, so kept with their sizes at 100% for applyScale. Tabs are 32 pt in the 40 pt bar.
        scaled = [
            (tabsScroll.leadingAnchor.constraint(equalTo: leadingAnchor), 6),
            (tabsScroll.topAnchor.constraint(equalTo: topAnchor), 4),
            (tabsScroll.bottomAnchor.constraint(equalTo: bottomAnchor), -4),
            (addButton.leadingAnchor.constraint(equalTo: tabsScroll.trailingAnchor), 6),
            (addButton.widthAnchor.constraint(equalToConstant: 0), 24),
            (addButton.heightAnchor.constraint(equalToConstant: 0), 24),
            (addButton.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor), -8),
        ]
        applyScale()
        NSLayoutConstraint.activate(scaled.map(\.0) + [
            tabsScrollWidth,
            stack.topAnchor.constraint(equalTo: tabsScroll.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: tabsScroll.contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: tabsScroll.contentView.leadingAnchor),
            addButton.centerYAnchor.constraint(equalTo: tabsScroll.centerYAnchor),
        ])
        addSubview(dropLine)
        registerForDraggedTypes([ChromeDrag.type])
        NotificationCenter.default.addObserver(forName: ChromeDrag.ended, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dropLine.hide()
                self?.runPending()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `agent`: the full name of the kind of the Tab's most urgent agent ("Gemini CLI"), for the tooltip and
    /// VoiceOver.
    func update(tabs: [(id: TabID, title: String, custom: String?, maximized: Bool, mark: AgentMark?, agent: String?)], selected: TabID?) {
        latest = { [weak self] in self?.update(tabs: tabs, selected: selected) }
        // Held while a title is edited, or a drag is in flight (rebuilding would remove what's dragged).
        if items.values.contains(where: { $0.item.isEditing }) || ChromeDrag.isActive {
            pending = latest
            return
        }
        // Only the selection changed (a click): the tabs stay, so one being pressed can still be dragged.
        let shape = tabs.map { TabShape(id: $0.id, title: $0.title, custom: $0.custom, maximized: $0.maximized, mark: $0.mark, agent: $0.agent) }
        if shape == lastShape, !items.isEmpty {
            for (id, entry) in items { entry.item.isSelected = id == selected }
            return
        }
        lastShape = shape
        order = tabs.map(\.id)
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        items = [:]
        progressBars = [:]
        widths = []
        let width = Self.tabWidth(count: tabs.count, barWidth: bounds.width, busy: busyText != nil)
        for (index, var tab) in tabs.enumerated() {
            if let held = heldTitles.title(for: tab.id, model: tab.custom) { (tab.title, tab.custom) = (held, held) }
            let item = ChromeItem(closable: true)
            item.selectionStyle = .tab
            items[tab.id] = (item, tab.title, tab.custom)
            item.label.stringValue = (tab.maximized ? "⤢ " : "") + tab.title
            item.label.alignment = .center
            item.label.font = NSFont.systemFont(ofSize: s(13))
            // The title fills the space between the mark's slot and the ×'s, both always kept, and truncates
            // there: nothing in a tab moves when a mark or the × comes and goes.
            item.constraints.filter { $0.firstItem === item.label && $0.firstAttribute == .leading }.forEach { $0.constant = Self.dotSlot }
            item.constraints.filter { $0.firstItem === item.label && $0.firstAttribute == .trailing }.forEach { $0.isActive = false }
            item.label.trailingAnchor.constraint(equalTo: item.closeButton.leadingAnchor, constant: s(-4)).isActive = true
            let named = Self.spokenName(title: tab.title, mark: tab.mark, agent: tab.agent)
            item.toolTip = index < 9 ? "\(named) (⌘\(index + 1))" : named
            item.setAccessibilityElement(true)
            item.setAccessibilityRole(.button)
            item.setAccessibilityLabel(named)
            item.onClick = { [weak self] in self?.onSelect?(tab.id) }
            item.dragPayload = { [weak self] in
                guard let self, canDrag(), let workspace else { return nil }
                return ChromeDrag.Payload(kind: .tab, machine: machine, id: tab.id, workspace: workspace)
            }
            item.onDoubleClick = { [weak self] in self?.beginRename(tab.id) }
            item.onClose = { [weak self] in self?.onClose?(tab.id) }
            item.contextMenu = { [weak self] in self?.tabContextMenu?(tab.id) }
            item.isSelected = tab.id == selected
            if let mark = tab.mark {
                // An agent in this tab: its mark, centred in the slot at the tab's leading edge (a ring that
                // turns while it works, a dot otherwise).
                let view = AgentMarkView(mark)
                item.addSubview(view)
                NSLayoutConstraint.activate([
                    view.centerXAnchor.constraint(equalTo: item.leadingAnchor, constant: s(12)),
                    view.centerYAnchor.constraint(equalTo: item.centerYAnchor),
                ])
            }
            // The Tab's progress, along its bottom between the mark's slot and the ×'s room: in place whether
            // or not there is any, so nothing moves when it comes and goes.
            let bar = ProgressBarView(progress[tab.id])
            bar.translatesAutoresizingMaskIntoConstraints = false
            item.addSubview(bar)
            // Below required: a tab squeezed to less than its slots (a bar with no width yet) gives the
            // bar up, and breaks nothing.
            let trailing = bar.trailingAnchor.constraint(equalTo: item.closeButton.leadingAnchor, constant: s(-4))
            trailing.priority = NSLayoutConstraint.Priority(999)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: item.leadingAnchor, constant: Self.dotSlot),
                trailing,
                bar.bottomAnchor.constraint(equalTo: item.bottomAnchor, constant: s(-5)),
                bar.heightAnchor.constraint(equalToConstant: ProgressBarView.height),
            ])
            progressBars[tab.id] = bar
            item.setAccessibilityValue(progress[tab.id]?.spokenText)
            stack.addArrangedSubview(item)
            let constraint = item.widthAnchor.constraint(equalToConstant: width)
            // Below the window's own resize priorities, so tabs never hold the window wide; layout() sets
            // the new width as soon as the bar's changes.
            constraint.priority = NSLayoutConstraint.Priority(490)
            constraint.isActive = true
            widths.append(constraint)
        }
        fitTabWidths()
        if let selected, let entry = items[selected] {
            entry.item.scrollToVisible(entry.item.bounds)
        }
        updateOverflowFades()
        if UserDefaults.standard.bool(forKey: "LogSidebar") {
            log("tabs: " + stack.arrangedSubviews.compactMap { ($0 as? ChromeItem)?.label.stringValue }.joined(separator: ", ")
                + " at \(Int(Self.tabWidth(count: tabs.count, barWidth: bounds.width, busy: busyText != nil))) pt each")
        }
    }

    func runPending() {
        let update = pending
        pending = nil
        update?()
    }

    /// The last tabs built, to tell a selection-only update apart.
    private var lastShape: [TabShape]?
    private struct TabShape: Equatable {
        var id: TabID, title: String, custom: String?, maximized: Bool, mark: AgentMark?, agent: String?
    }

    /// "alerts, Needs you (Gemini CLI)": the tab's name, and its most urgent agent's state and kind when it
    /// has one.
    static func spokenName(title: String, mark: AgentMark?, agent: String?) -> String {
        guard let mark else { return title }
        return "\(title), \(mark.label)" + (agent.map { " (\($0))" } ?? "")
    }

    /// Each Tab's progress (`PaneProgress.forTab` over its panes). Applied to the tabs there are, never by
    /// building them again: progress moves up to once a second. A rebuild picks it up from here.
    private(set) var progress: [TabID: PaneProgress] = [:]
    private(set) var progressBars: [TabID: ProgressBarView] = [:]

    func setProgress(_ progress: [TabID: PaneProgress]) {
        guard progress != self.progress else { return }
        self.progress = progress
        for (id, bar) in progressBars {
            bar.progress = progress[id]
            // The spoken text is the tab's value, not part of its label, which would change every second.
            items[id]?.item.setAccessibilityValue(progress[id]?.spokenText)
        }
    }

    /// Where the focused tab is ("devbox › clotho › alerts"): its machine, workspace and own title, drawn dim
    /// (the workspace in the foreground colour) in the middle of the bar's free space after the +. It shows
    /// only when it fits there with `breadcrumbMargin` clear on both sides, and clicks go through it, so
    /// the space still drags the window.
    var breadcrumb: (machine: String, workspace: String, tab: String)? {
        didSet {
            if let breadcrumb, let oldValue, breadcrumb == oldValue { return }
            if breadcrumb == nil, oldValue == nil { return }
            applyBreadcrumb()
        }
    }
    let breadcrumbLabel = PassthroughLabel(labelWithString: "")
    static var breadcrumbMargin: CGFloat { s(16) }

    private func applyBreadcrumb() {
        if let breadcrumb {
            let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: s(12)), .foregroundColor: Theme.dimText]
            let text = NSMutableAttributedString(string: breadcrumb.machine + " › ", attributes: dim)
            text.append(NSAttributedString(string: breadcrumb.workspace, attributes: [
                .font: NSFont.systemFont(ofSize: s(12), weight: .semibold), .foregroundColor: Theme.foreground,
            ]))
            text.append(NSAttributedString(string: " › " + breadcrumb.tab, attributes: dim))
            breadcrumbLabel.attributedStringValue = text
        } else {
            breadcrumbLabel.stringValue = ""
        }
        needsLayout = true
    }

    /// Centres the breadcrumb between the + and the bar's trailing edge, or hides it when it doesn't fit.
    private func layoutBreadcrumb() {
        // Measured from the cell: the label is placed by frame, and its text was just set.
        let big = NSRect(x: 0, y: 0, width: 10_000, height: 10_000)
        let size = breadcrumbLabel.stringValue.isEmpty ? NSSize.zero : (breadcrumbLabel.cell?.cellSize(forBounds: big) ?? .zero)
        // The spinner, while it shows, sits where the breadcrumb's leading margin was.
        let lead = busyText == nil ? addButton.frame.maxX : addButton.frame.maxX + Self.busyRoom
        let free = bounds.maxX - lead
        let fits = size.width > 0 && free >= size.width + Self.breadcrumbMargin * 2
        if breadcrumbLabel.isHidden == fits { breadcrumbLabel.isHidden = !fits }
        guard fits else { return }
        let frame = NSRect(x: (lead + (free - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                           width: size.width.rounded(.up), height: size.height)
        if breadcrumbLabel.frame != frame { breadcrumbLabel.frame = frame }
    }

    /// Every tab's width: the bar shared equally, between a minimum and a maximum. It depends only on
    /// the number of tabs and the bar's width, never on titles, marks, hover or selection, so tabs don't
    /// jump when an agent retitles its pane or a tab is selected.
    /// While the spinner shows (`busy`), its room after the + is kept too, so a full bar doesn't cut it off.
    static func tabWidth(count: Int, barWidth: CGFloat, busy: Bool = false) -> CGFloat {
        guard count > 0 else { return maxTabWidth }
        // The stack's leading inset, then the + button with its spacing and the trailing margin.
        let available = barWidth - s(6) - s(6) - s(24) - s(8) - s(4) * CGFloat(count - 1) - (busy ? busyRoom : 0)
        return min(maxTabWidth, max(minTabWidth, (available / CGFloat(count)).rounded(.down)))
    }
    /// The spinner after the +: its gap, its 16 pt, and a little clear of the bar's edge.
    static var busyRoom: CGFloat { s(20) }
    static var maxTabWidth: CGFloat { s(240) }
    static var minTabWidth: CGFloat { s(72) }
    /// Room at a tab's leading edge for its agent mark, kept whether or not there is one.
    static var dotSlot: CGFloat { s(22) }
    private var widths: [NSLayoutConstraint] = []

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { needsLayout = true }
    }

    /// Tabs keep their width until the bar's width changes (the window or sidebar resizing).
    override func layout() {
        super.layout()
        fitTabWidths()
        layoutBreadcrumb()
        updateOverflowFades()
    }

    private func fitTabWidths() {
        let count = widths.count
        let width = Self.tabWidth(count: count, barWidth: bounds.width, busy: busyText != nil)
        if widths.first?.constant != width {
            widths.forEach { $0.constant = width }
        }
        let contentW = count > 0 ? CGFloat(count) * width + s(4) * CGFloat(max(0, count - 1)) : 0
        let maxScrollW = max(0, bounds.width - s(6) - s(6) - s(24) - s(8) - (busyText != nil ? Self.busyRoom : 0))
        let desired = bounds.width > 0 ? min(contentW, maxScrollW) : contentW
        if tabsScrollWidth.constant != desired { tabsScrollWidth.constant = desired }
    }

    private func updateOverflowFades() {
        let contentW = stack.bounds.width
        let visible = tabsScroll.contentView.bounds
        let overflows = contentW > visible.width + 1
        let fadeW = s(18)
        let bg = Theme.sidebar
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leadingFade.isHidden = !(overflows && visible.minX > 1)
        trailingFade.isHidden = !(overflows && visible.maxX < contentW - 1)
        leadingFade.colors = [bg.cgColor, bg.withAlphaComponent(0).cgColor]
        trailingFade.colors = [bg.withAlphaComponent(0).cgColor, bg.cgColor]
        leadingFade.frame = CGRect(x: tabsScroll.frame.minX, y: tabsScroll.frame.minY, width: fadeW, height: tabsScroll.frame.height)
        trailingFade.frame = CGRect(x: tabsScroll.frame.maxX - fadeW, y: tabsScroll.frame.minY, width: fadeW, height: tabsScroll.frame.height)
        CATransaction.commit()
    }

    /// A tab's frame in the bar's coordinates (drops).
    func frameOfTab(_ id: TabID) -> NSRect? {
        items[id].map { convert($0.item.frame, from: $0.item.superview) }
    }

    /// Ordered tab views (tests).
    var tabItems: [ChromeItem] { order.compactMap { items[$0]?.item } }

    /// The tabs' frames in `TabBarView` coordinates (tests and the LogSidebar aid).
    var tabFrames: [NSRect] { stack.arrangedSubviews.map { convert($0.frame, from: stack) } }

    /// Whether a tab's name is being edited (the window leaves the keyboard alone meanwhile).
    var isEditing: Bool { items.values.contains { $0.item.isEditing } }

    /// Edits a tab's title in place, starting from the title it shows.
    func beginRename(_ id: TabID) {
        guard let (item, shown, custom) = items[id] else { return }
        item.onEditingEnded = { [weak self] in
            self?.onEditingEnded?()
            self?.runPending()
        }
        let prefix = item.label.stringValue.hasPrefix("⤢ ") ? "⤢ " : ""
        item.beginEditing(custom ?? shown) { [weak self] text in
            // Committing the pane's own title unchanged leaves the tab following it.
            guard let self, text != (custom ?? shown) else { return }
            // An empty title goes back to the pane's, which only the model knows.
            if !text.isEmpty {
                item.label.stringValue = prefix + text
                heldTitles.hold(id, from: custom, to: text)
                redrawWhenHeldTitlesExpire()
            }
            onRename?(id, text)
        }
    }

    private func redrawWhenHeldTitlesExpire() {
        DispatchQueue.main.asyncAfter(deadline: .now() + HeldTitles<TabID>.lifetime + 0.1) { [weak self] in
            guard let self, !items.values.contains(where: { $0.item.isEditing }) else { return }
            latest?()
        }
    }

    @objc private func addTapped() { onNewTab?() }

    // Clicks on empty tab bar space drag the window; a double-click zooms it.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            NSApp.sendAction(#selector(AppDelegate.zoomWindow(_:)), to: nil, from: self)
        } else {
            window?.performDrag(with: event)
        }
    }
}

/// A label that takes no clicks: they go to what's behind it.
final class PassthroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class SidebarView: NSView {
    static let width: CGFloat = 224

    /// While the Overview covers the window: nothing here is in the accessibility tree, as nothing here
    /// takes a click or the keyboard (the rule is in ChangesDiffView.swift). Not `isHidden`: that is the
    /// view's own shown or hidden state.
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
    /// Room at the top for the window buttons.
    static let topInset: CGFloat = 34

    var onSelect: ((MachineKey, WorkspaceID) -> Void)?

    // Dragging (Drag.swift): workspaces reorder within their machine; a tab from the bar drops on another
    // workspace of its machine.
    /// Whether this machine's workspaces and tabs can be dragged (its daemon has `move`).
    var canDrag: (MachineKey) -> Bool = { _ in false }
    /// A workspace dropped at `index` among its machine's others.
    var onMoveWorkspace: ((MachineKey, WorkspaceID, Int) -> Void)?
    /// A tab dropped on a workspace.
    var onMoveTab: ((MachineKey, TabID, WorkspaceID) -> Void)?
    let dropLine = DropIndicator()
    let dropTarget = DropTargetHighlight()

    /// A workspace's name was edited in place.
    var onRename: ((MachineKey, WorkspaceID, String) -> Void)?
    /// After an inline edit ends, so the terminal can take focus back.
    var onEditingEnded: (() -> Void)?
    /// Rich right-click context menu for each tab (`Rename`, `New Worktree Tab`, `Duplicate`,
    /// `Open Beside`, `Move to Workspace`, `Close Others`, `Close`).
    var tabContextMenu: ((TabID) -> NSMenu)?
    private var rows: [String: (row: WorkspaceRow, name: String)] = [:]
    /// A workspace row's + (a new tab in that workspace).
    var onNewTab: ((MachineKey, WorkspaceID) -> Void)?
    /// Optional Notifications policy submenu for a workspace row (`alerts.v2`).
    var workspaceNotifyMenu: ((MachineKey, WorkspaceID) -> NSMenuItem?)?
    /// Esc in the sidebar: the terminal takes the keyboard back.
    var onFocusTerminal: (() -> Void)?

    /// A row the keyboard can move to.
    enum Item: Hashable {
        /// An agent's row in the inbox.
        case agent(MachineKey, PaneID)
        case workspace(MachineKey, WorkspaceID)
        /// The Agents panel's header: ← collapses the panel, → opens it, Return or Space toggles it.
        case agentsHeader
    }
    /// The rows in order, top to bottom as they show, as the arrow keys walk them: the Workspaces' in the top
    /// part, the Agents panel's header (always there), then the panel's rows (listed while the panel is
    /// collapsed too; the keyboard opens it).
    private(set) var order: [Item] = []
    private var itemRows: [Item: ChromeItem] = [:]
    /// The selected row: the focused workspace's.
    private var selectedItem: Item?
    /// The keyboard's row while the sidebar has keyboard focus.
    private(set) var cursor: Item?
    /// The latest update, to redraw once a held title lets go.
    private var latest: (() -> Void)?
    private var heldNames = HeldTitles<String>()
    /// Machines whose workspaces are hidden, remembered across launches.
    private var collapsed = Set(UserDefaults.standard.stringArray(forKey: "CollapsedMachines") ?? [])

    func toggleCollapsed(_ machine: MachineKey) {
        if collapsed.contains(machine) { collapsed.remove(machine) } else { collapsed.insert(machine) }
        UserDefaults.standard.set(collapsed.sorted(), forKey: "CollapsedMachines")
        latest?()
    }

    func isCollapsed(_ machine: MachineKey) -> Bool { collapsed.contains(machine) }

    /// Opens a machine's group, so a workspace being renamed or just made is visible.
    func expand(_ machine: MachineKey) {
        if collapsed.contains(machine) { toggleCollapsed(machine) }
    }
    /// The latest update, held back while a name is being edited so the field isn't rebuilt away.
    private var pending: (() -> Void)?
    var onClose: ((MachineKey, WorkspaceID) -> Void)?
    /// Opens a workspace in a new secondary Clotho window (injected by AppDelegate).
    var onOpenInNewWindow: ((MachineKey, WorkspaceID) -> Void)?
    var onConnect: ((MachineKey) -> Void)?
    /// A machine's Reconnect, after it stopped retrying on its own.
    var onReconnect: ((MachineKey) -> Void)?
    var onAddMachine: (() -> Void)?
    /// A machine's New Workspace (the header's +, or the row of a machine with none).
    var onCreateWorkspace: ((MachineKey) -> Void)?
    /// The footer's Manage Machines….
    var onManageMachines: (() -> Void)?
    /// The footer, pinned under the list (for tests).
    private(set) var footer: SidebarFooter!
    var machineMenu: ((MachineKey) -> NSMenu)?

    // MARK: Unified Views Mode
    var onSelectRootView: ((RootViewID) -> Void)?
    var onRenameRootView: ((RootViewID, String) -> Void)?
    var onNewViewInRoot: ((RootViewID) -> Void)?
    var onCreateRootView: ((MachineKey?) -> Void)?
    var onRootViewMenu: ((RootViewID) -> NSMenu)?
    var onToggleViewsGrouping: (() -> Void)?
    var onViewDropPromoteOrReorder: ((ViewDragPayload, Int) -> Void)?
    var onViewDropMergeIntoRoot: ((ViewDragPayload, RootViewID) -> Void)?
    private(set) var unifiedViewRows: [(id: RootViewID, row: UnifiedViewSidebarRow)] = []
    private var unifiedViewRowPool: [RootViewID: UnifiedViewSidebarRow] = [:]
    private(set) var unifiedViewsHeader = UnifiedViewsSectionHeader(frame: .zero)
    private var lastUnifiedSignature = ""

    // Two parts, top to bottom: every machine (this Mac, then each saved SSH machine) with its workspaces in
    // `column`, which scrolls on its own; then, under a divider that drags, the Agents panel: its header over
    // `agentsColumn` (the agents that need the user, the finished ones, the working ones), which scrolls on its
    // own too. The footer is pinned under them.
    private let column = NSStackView()
    /// The Agents panel's rows (tests).
    let agentsColumn = NSStackView()
    /// Optional subtle sidebar vibrancy backdrop (disabled by default for solid chrome).
    private let vibrancyView = NSVisualEffectView()
    /// Whether subtle sidebar vibrancy is currently active (tests).
    private(set) var vibrancyEnabled = false
    /// The top part's scrolling list of machines and Workspaces (tests).
    private(set) var workspacesScroll: NSScrollView!
    /// Kept for compatibility with tests/defaults; the segmented filter bar now shows Working agents directly under All or Working.
    static let workingExpandedKey = "InboxWorkingExpanded"

    /// Active filter tab in the Agents panel's segmented bar (`.needsYou` persists across relaunches so the user can park on it).
    enum AgentFilter: String, CaseIterable {
        case all, needsYou, done, working
    }
    static let agentsFilterKey = "AgentsDockFilter"
    private(set) var agentFilter: AgentFilter = {
        guard let raw = UserDefaults.standard.string(forKey: SidebarView.agentsFilterKey),
              let saved = AgentFilter(rawValue: raw) else { return .all }
        return saved
    }()

    func setAgentFilter(_ filter: AgentFilter) {
        guard filter != agentFilter else { return }
        agentFilter = filter
        UserDefaults.standard.set(filter.rawValue, forKey: Self.agentsFilterKey)
        latest?()
    }

    /// Vertical tree guide layers drawn beside each expanded machine's workspaces.
    private var treeGroups: [(first: NSView, last: NSView)] = []
    private var treeGuideLayers: [CALayer] = []
    private weak var workspacesDocument: FlippedView?

    // MARK: The Agents panel

    /// The panel's height as the user dragged it (absent: a third of the sidebar), and whether it is
    /// collapsed to its header. New keys: the old panel's are wiped at every launch (main.swift).
    static let agentsHeightKey = "AgentsDockHeight"
    static let agentsCollapsedKey = "AgentsDockCollapsed"
    /// The Agents panel: its header over `agentsScroll`, or over the empty line (tests).
    private(set) var agentsPanel: AgentsPanelView!
    private(set) var agentsScroll: NSScrollView!
    private(set) var agentsDivider: AgentsDivider!
    private(set) var agentsHeader: AgentsPanelHeader!
    /// Empty state shown inside the fixed-height Agents panel when no rows match the active view.
    private(set) var agentsEmptyState: AgentsEmptyStateView!
    /// "Nothing needs you": the empty state's headline label (kept for tests & accessibility).
    private(set) var agentsEmptyLine: PassthroughLabel!
    /// Collapsed: only the header shows. The rows are still built (the keyboard and the tests use them).
    private(set) var isAgentsCollapsed = UserDefaults.standard.bool(forKey: SidebarView.agentsCollapsedKey)
    /// The height the user chose by dragging the divider; nil: the default third.
    private(set) var chosenAgentsHeight: CGFloat? = {
        let saved = UserDefaults.standard.double(forKey: SidebarView.agentsHeightKey)
        return saved > 0 ? CGFloat(saved) : nil
    }()
    /// Whether the panel has no rows (no agent needs the user, finished or works, or none are watched).
    private(set) var isAgentsEmpty = true
    /// The least the top part keeps while the panel is dragged or the window shrinks: a machine's header and
    /// about three rows.
    static var agentsTopMinimum: CGFloat { s(120) }
    /// The least the open panel takes: its header, the column's top inset and one card whole under it.
    static var agentsPanelMinimum: CGFloat {
        AgentsPanelHeader.height + s(4) + AgentRow.cardHeight + s(6)
    }
    /// The divider's height (its line is 1 pt in the middle; the rest is room to grab it).
    static var agentsDividerHeight: CGFloat { s(9) }
    /// The empty line's room under the header.
    static var agentsEmptyLineHeight: CGFloat { s(24) }
    // The panel's sizes are wishes, below the window's own size priorities (500), like the tab widths: a
    // window too short for them breaks one (and logs nothing) instead of growing, or refusing to shrink.
    /// The open panel's height: the chosen one, or a third (450: it gives way first).
    private var expandedHeight: NSLayoutConstraint!
    /// The open panel's minimum (455: over its height, so a short window's default third still fits a card).
    private var panelMinimum: NSLayoutConstraint!
    /// The top part's minimum (460: it wins over the panel's when the window is short).
    private var topMinimum: NSLayoutConstraint!
    /// A collapsed or empty panel: the header (and the empty line) only (480).
    private var shrunkHeight: NSLayoutConstraint!
    private var dividerHeight: NSLayoutConstraint!
    private var headerHeight: NSLayoutConstraint!
    /// The panel's own constraints that follow the zoom, with their sizes at 100%.
    private var panelScaled: [(NSLayoutConstraint, CGFloat)] = []
    /// The last collapsed and empty state applied, to tell VoiceOver only when it changes.
    private var appliedAgentsState: (collapsed: Bool, empty: Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        vibrancyView.material = .sidebar
        vibrancyView.blendingMode = .behindWindow
        vibrancyView.state = .followsWindowActiveState
        vibrancyView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(vibrancyView)
        NSLayoutConstraint.activate([
            vibrancyView.topAnchor.constraint(equalTo: topAnchor),
            vibrancyView.bottomAnchor.constraint(equalTo: bottomAnchor),
            vibrancyView.leadingAnchor.constraint(equalTo: leadingAnchor),
            vibrancyView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setVibrancy(Theme.sidebarVibrancy)

        var columnScaled: [(NSLayoutConstraint, CGFloat)] = []
        let scroll = Self.scrollingColumn(column, alignment: .trailing, spacing: Self.rowSpacing, scaled: &columnScaled) { [weak self] in
            self?.updateTreeGuides()
        }
        workspacesDocument = scroll.documentView as? FlippedView
        let panelScroll = Self.scrollingColumn(agentsColumn, alignment: .leading, spacing: Self.agentRowSpacing, scaled: &columnScaled)
        let divider = AgentsDivider()
        divider.onDrag = { [weak self] y in self?.setAgentsHeight(pointerY: y) }
        divider.onEnd = { [weak self] in self?.saveAgentsHeight() }
        divider.onStep = { [weak self] delta in
            guard let self else { return }
            setAgentsHeight(agentsPanel.frame.height + delta)
            layoutSubtreeIfNeeded()
            saveAgentsHeight()
        }
        divider.heightValue = { [weak self] in self?.agentsPanel.frame.height ?? 0 }
        let panel = AgentsPanelView()
        let header = AgentsPanelHeader(frame: .zero)
        header.onToggle = { [weak self] in
            guard let self else { return }
            setAgentsCollapsed(!isAgentsCollapsed)
        }
        header.onSelectFilter = { [weak self] filter in
            self?.setAgentFilter(filter)
        }
        header.contextMenu = { [weak self] in self?.agentsMenu?() }
        let emptyState = AgentsEmptyStateView(frame: .zero)
        footer = SidebarFooter(frame: .zero)
        footer.onMachines = { [weak self] in self?.onManageMachines?() }
        // Top to bottom, so VoiceOver reads them in the order they show.
        for view in [scroll, divider, panel, footer!] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [header, emptyState, panelScroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            panel.addSubview(view)
        }
        // Rows that scroll under a still pointer get no enter or exit events.
        for clip in [scroll.contentView, panelScroll.contentView] {
            clip.postsBoundsChangedNotifications = true
            hoverObservers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshHover() }
            })
        }
        workspacesScroll = scroll
        agentsScroll = panelScroll
        agentsDivider = divider
        agentsPanel = panel
        agentsHeader = header
        agentsEmptyState = emptyState
        agentsEmptyLine = emptyState.titleLabel

        // Below required, so a window too short for all of it logs nothing: the header, the divider and the two
        // lists' floors at 999; the panel's sizes below the window's 500 (see `expandedHeight`).
        func priority(_ constraint: NSLayoutConstraint, _ value: Float) -> NSLayoutConstraint {
            constraint.priority = NSLayoutConstraint.Priority(value)
            return constraint
        }
        dividerHeight = priority(divider.heightAnchor.constraint(equalToConstant: Self.agentsDividerHeight), 999)
        headerHeight = priority(header.heightAnchor.constraint(equalToConstant: AgentsPanelHeader.height), 999)
        expandedHeight = priority(panel.heightAnchor.constraint(equalToConstant: chosenAgentsHeight ?? defaultAgentsHeight(for: frame.height)), 450)
        panelMinimum = priority(panel.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.agentsPanelMinimum), 455)
        topMinimum = priority(scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.agentsTopMinimum), 460)
        shrunkHeight = priority(panel.heightAnchor.constraint(equalToConstant: AgentsPanelHeader.height), 480)
        panelScaled = columnScaled
        NSLayoutConstraint.activate(panelScaled.map(\.0) + [
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: Self.topInset),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: panel.topAnchor),
            panel.leadingAnchor.constraint(equalTo: leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: footer.topAnchor),
            header.topAnchor.constraint(equalTo: panel.topAnchor),
            header.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: header.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            panelScroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            panelScroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            panelScroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            panelScroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            // Neither list goes below nothing in a short window.
            priority(panelScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 0), 999),
            priority(scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 0), 999),
            dividerHeight, headerHeight, topMinimum,
            // Always visible, outside the scrolling lists.
            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyPanelScale()
        header.configure(needsYou: 0, done: 0, working: 0, collapsed: isAgentsCollapsed, selectedFilter: agentFilter)
        applyAgentsLayout()

        for overlay in [dropTarget, dropLine] as [NSView] { addSubview(overlay) }
        registerForDraggedTypes([ChromeDrag.type, ViewDrag.type])
        NotificationCenter.default.addObserver(forName: ChromeDrag.ended, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dropLine.hide()
                self?.dropTarget.hide()
                self?.runPending()
            }
        }
        NotificationCenter.default.addObserver(forName: ViewDrag.ended, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dropLine.hide()
                self?.dropTarget.hide()
                self?.runPending()
            }
        }

        let handle = ResizeHandle()
        handle.onDrag = { [weak self] x in self?.onResize?(x) }
        handle.onEnd = { [weak self] in self?.onResizeEnd?() }
        handle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(handle)
        NSLayoutConstraint.activate([
            handle.topAnchor.constraint(equalTo: topAnchor),
            handle.bottomAnchor.constraint(equalTo: bottomAnchor),
            handle.trailingAnchor.constraint(equalTo: trailingAnchor),
            handle.widthAnchor.constraint(equalToConstant: 5),
        ])
    }

    /// Toggles subtle `NSVisualEffectView` sidebar vibrancy (falling back to solid `Theme.sidebar` when off).
    func setVibrancy(_ on: Bool) {
        vibrancyEnabled = on
        vibrancyView.isHidden = !on
        withAppearance {
            layer?.backgroundColor = on ? NSColor.clear.cgColor : Theme.sidebar.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withAppearance {
            layer?.backgroundColor = vibrancyEnabled ? NSColor.clear.cgColor : Theme.sidebar.cgColor
        }
        updateTreeGuides()
    }

    /// Re-applies the app zoom to the columns and the Agents panel, which are built once; the rows are rebuilt
    /// by update.
    func applyScale() {
        footer.applyScale()
        column.spacing = Self.rowSpacing
        column.edgeInsets = NSEdgeInsets(top: s(4), left: 0, bottom: s(8), right: 0)
        agentsColumn.spacing = Self.agentRowSpacing
        agentsColumn.edgeInsets = NSEdgeInsets(top: s(4), left: 0, bottom: s(8), right: 0)
        agentsHeader.applyScale()
        applyPanelScale()
        applyAgentsLayout()
        updateTreeGuides()
    }

    /// The panel's sizes at the zoom of the moment (the user's chosen height is a height, and stays).
    private func applyPanelScale() {
        for (constraint, points) in panelScaled { constraint.constant = s(points) }
        agentsEmptyState.applyScale()
        dividerHeight.constant = Self.agentsDividerHeight
        headerHeight.constant = AgentsPanelHeader.height
        panelMinimum.constant = Self.agentsPanelMinimum
        topMinimum.constant = Self.agentsTopMinimum
        if chosenAgentsHeight == nil { expandedHeight.constant = defaultAgentsHeight(for: bounds.height) }
    }

    /// A third of what the top part and the panel share at this sidebar height, until the user drags.
    private func defaultAgentsHeight(for height: CGFloat) -> CGFloat {
        max(0, ((height - Self.topInset - SidebarFooter.height - Self.agentsDividerHeight) / 3).rounded())
    }

    /// The default third follows the sidebar's height until the user chooses one. Not in `layout()`: that
    /// pass doesn't change constraints. A window resize needs nothing else: the priorities shrink the panel
    /// before the top part, and give back the chosen height when the window grows.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard chosenAgentsHeight == nil, let expandedHeight else { return }
        let height = defaultAgentsHeight(for: newSize.height)
        if expandedHeight.constant != height { expandedHeight.constant = height }
    }

    /// The divider dragged so its middle is at `pointerY` (the sidebar's coordinates; the divider passes the
    /// pointer less where on it the drag began): the panel reaches up to the divider's middle, from the top of
    /// the footer. Kept between the panel's minimum and what leaves the top part its own.
    func setAgentsHeight(pointerY: CGFloat) {
        setAgentsHeight(pointerY - footer.frame.maxY - Self.agentsDividerHeight / 2)
    }

    private func setAgentsHeight(_ proposed: CGFloat) {
        let least = Self.agentsPanelMinimum
        let most = max(least, bounds.height - Self.topInset - Self.agentsTopMinimum - Self.agentsDividerHeight - SidebarFooter.height)
        let height = min(max(proposed, least), most).rounded()
        chosenAgentsHeight = height
        expandedHeight.constant = height
        needsLayout = true
    }

    /// The drag ended: the height is remembered across launches.
    private func saveAgentsHeight() {
        guard let chosenAgentsHeight else { return }
        UserDefaults.standard.set(Double(chosenAgentsHeight), forKey: Self.agentsHeightKey)
    }

    /// Collapses the panel to its header, or opens it again at its height. Nothing is rebuilt: the rows stay,
    /// hidden with their scroll view.
    func setAgentsCollapsed(_ collapsed: Bool, animated: Bool = true) {
        guard collapsed != isAgentsCollapsed else { return }
        isAgentsCollapsed = collapsed
        // The chevron turns as the machine groups' do; the panel changes at once.
        agentsHeader.chevron.setExpanded(!collapsed, animated: animated)
        UserDefaults.standard.set(collapsed, forKey: Self.agentsCollapsedKey)
        let counts = agentsHeader.counts
        agentsHeader.configure(needsYou: counts.needsYou, done: counts.done, working: counts.working,
                               collapsed: collapsed, selectedFilter: agentFilter)
        applyAgentsLayout()
        // The keyboard's cursor never stays on a row that is now hidden: it moves up to the header (however
        // the panel was collapsed: a click, the keyboard or VoiceOver), so Return toggles rather than opening
        // an agent the user can't see.
        if collapsed, case .agent = cursor {
            cursor = .agentsHeader
            updateCursor()
        }
    }

    /// The panel's size and parts for its state: whenever it isn't explicitly collapsed by the user,
    /// it stays fixed at its chosen height (or default third) with a draggable divider even when empty,
    /// so the sidebar never jumps up and down as agents come and go.
    private func applyAgentsLayout() {
        let collapsed = isAgentsCollapsed, empty = isAgentsEmpty
        let expanded = !collapsed
        shrunkHeight.constant = AgentsPanelHeader.height
        if expanded {
            shrunkHeight.isActive = false
            NSLayoutConstraint.activate([expandedHeight, panelMinimum])
        } else {
            NSLayoutConstraint.deactivate([expandedHeight, panelMinimum])
            shrunkHeight.isActive = true
        }
        agentsScroll.isHidden = !expanded || empty
        let showEmpty = expanded && empty
        agentsEmptyState.isHidden = !showEmpty
        agentsEmptyLine.isHidden = !showEmpty
        agentsEmptyState.setActive(showEmpty)
        agentsDivider.isEnabled = expanded
        // One line between the two parts either way: the divider's while it drags, else the header's.
        agentsHeader.showsTopLine = !expanded
        window?.invalidateCursorRects(for: agentsDivider)
        needsLayout = true
        if appliedAgentsState.map({ $0.collapsed != collapsed || $0.empty != empty }) ?? false {
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
        appliedAgentsState = (collapsed, empty)
    }

    /// Horizontal insets of both scrolling stacks (10 pt trailing leaves clean room for the thin overlay scrollbar).
    static var columnLeading: CGFloat { s(8) }
    static var columnTrailing: CGFloat { s(10) }

    /// A vertical stack in a scroll view with a whisper-thin overlay scroller that hides when idle.
    private static func scrollingColumn(_ column: NSStackView, alignment: NSLayoutConstraint.Attribute = .leading,
                                        spacing: CGFloat = rowSpacing,
                                        scaled: inout [(NSLayoutConstraint, CGFloat)],
                                        onLayout: (() -> Void)? = nil) -> NSScrollView {
        column.orientation = .vertical
        column.alignment = alignment
        column.spacing = spacing
        column.edgeInsets = NSEdgeInsets(top: s(4), left: 0, bottom: s(8), right: 0)
        let document = FlippedView()
        document.wantsLayer = true
        document.onLayout = onLayout
        document.addSubview(column)
        column.translatesAutoresizingMaskIntoConstraints = false
        document.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.verticalScroller = SidebarScroller()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let lead = column.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: columnLeading)
        let trail = column.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -columnTrailing)
        scaled.append((lead, 8))
        scaled.append((trail, -10))
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor),
            lead,
            trail,
            column.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        return scroll
    }

    required init?(coder: NSCoder) { fatalError() }

    // Compact vertical rhythm: tight tree rows with vertical guide lines let machines group cleanly
    // without tall dead gaps.
    static var rowHeight: CGFloat { s(23) }
    static var rowSpacing: CGFloat { s(1) }
    static var agentRowSpacing: CGFloat { s(3) }
    static var groupSpacing: CGFloat { s(8) }
    /// Between the Agents panel's sections.
    static var sectionSpacing: CGFloat { s(6) }

    var onOpenAgent: ((MachineKey, PaneID) -> Void)?
    /// Hover Reply/Inspect button on a 2-line Needs You card.
    var onReplyAgent: ((MachineKey, PaneID) -> Void)?
    /// The checkmark on an inbox row.
    var onResolveAgent: ((MachineKey, PaneID) -> Void)?
    /// The bell.slash next to it.
    var onMuteAgent: ((MachineKey, PaneID) -> Void)?
    var agentRowMenu: ((MachineKey, PaneID, Bool) -> NSMenu)?
    var agentsMenu: (() -> NSMenu)?

    /// Keyed row pools for in-place diffing (avoids full-stack teardown on every agent/tab tick).
    private var agentRowPool: [Item: AgentRow] = [:]
    private var workspaceRowPool: [String: WorkspaceRow] = [:]
    private var rowHeightConstraints: [ObjectIdentifier: NSLayoutConstraint] = [:]
    private var lastPoolStyleKey = ""
    /// Total `AgentRow` + `WorkspaceRow` allocations across updates (verified in keyed-diff tests).
    private(set) var rowCreationCount = 0

    func update(agents: [AgentEntry], groups: [SidebarGroup]) {
        latest = { [weak self] in self?.update(agents: agents, groups: groups) }
        // Held while a name is edited, or a drag is in flight (rebuilding would remove what's dragged).
        if isEditing || ChromeDrag.isActive {
            pending = latest
            return
        }
        // Keep the Overview button's live Tier-1 badge always up to date.
        let tier1Count = AlertCoordinator.badgeCount(of: agents.map(\.info))
        footer.setUrgentCount(tier1Count)
        // And the Agents panel's header counts, which show while it is collapsed too.
        let inbox = AgentInbox.sections(agents)
        // Keep `.needsYou` sticky even when empty so the user can park on it and only see items
        // when something needs them. Reset `.done` / `.working` back to `.all` when they empty out.
        if (agentFilter == .done && inbox.done.isEmpty)
            || (agentFilter == .working && inbox.working.isEmpty) {
            agentFilter = .all
            UserDefaults.standard.set(agentFilter.rawValue, forKey: Self.agentsFilterKey)
        }
        agentsHeader.configure(needsYou: inbox.needsYou.count, done: inbox.done.count, working: inbox.working.count,
                               collapsed: isAgentsCollapsed, selectedFilter: agentFilter)

        // A click changes only the selection: move it on the rows there are rather than building them
        // all again (a rebuild costs tens of milliseconds, and it delayed the click's highlight).
        let signature = layoutSignature(agents: agents, groups: groups)
        if signature == lastSignature, column.arrangedSubviews.count > 0 || agentsColumn.arrangedSubviews.count > 0 {
            applySelection(groups)
            return
        }
        lastSignature = signature

        // Reset keyed row pools only when scale, appearance, or color theme changed.
        let styleKey = "\(UIScale.factor)|\(effectiveAppearance.name.rawValue)|\(Theme.activeTheme?.id.rawValue ?? "auto")"
        if styleKey != lastPoolStyleKey {
            lastPoolStyleKey = styleKey
            agentRowPool.removeAll()
            workspaceRowPool.removeAll()
            rowHeightConstraints.removeAll()
        }

        rows = [:]
        order = []
        itemRows = [:]
        selectedItem = nil

        // Two lists, built top to bottom, so `order` is the Workspaces' rows and then the panel's.
        var topEntries: [SidebarEntry] = []
        var panelEntries: [SidebarEntry] = []
        var nextTreeGroups: [(first: NSView, last: NSView)] = []
        var usedAgentItems = Set<Item>()
        var usedWorkspaceKeys = Set<String>()

        /// `spacingBefore` goes between the view and the one before it in the same list (none for the first).
        func appendItem(_ list: inout [SidebarEntry], _ view: NSView, height: CGFloat? = nil, spacingBefore: CGFloat? = nil,
                        spacingAfter: CGFloat? = nil, indented: Bool = false) {
            if let spacingBefore, !list.isEmpty {
                list[list.count - 1].spacingAfter = spacingBefore
            }
            list.append((view, height, spacingAfter, indented))
        }

        // Urgent agent counts per machine for collapsed `MachineHeader` badges.
        var urgentByMachine: [MachineKey: Int] = [:]
        for entry in inbox.needsYou { urgentByMachine[entry.machine, default: 0] += 1 }

        // The top part: every machine with its Workspaces in a compact tree.
        for (index, group) in groups.enumerated() {
            let key = group.key
            let isCollapsed = collapsed.contains(key)
            let urgentFromMarks = group.marks.values
                .filter { $0.mark == .needsYou || $0.mark == .error }
                .reduce(0) { $0 + $1.count }
            let header = MachineHeader(title: group.title, status: group.status,
                                       newWorkspaceTooltip: Self.createWorkspaceTooltip(group),
                                       collapsed: isCollapsed, count: group.isConnected ? group.workspaces.count : 0,
                                       urgentCount: max(urgentByMachine[key] ?? 0, urgentFromMarks),
                                       isLocal: group.isLocal)
            header.onNewWorkspace = { [weak self] in self?.onCreateWorkspace?(key) }
            header.onToggle = { [weak self, weak header] in
                if let chevron = header?.chevron {
                    chevron.setExpanded(isCollapsed, animated: true) { self?.toggleCollapsed(key) }
                } else {
                    self?.toggleCollapsed(key)
                }
            }
            header.contextMenu = { [weak self] in self?.machineMenu?(key) }
            appendItem(&topEntries, header, height: nil, spacingBefore: index > 0 ? Self.groupSpacing : nil, spacingAfter: s(2))
            if isCollapsed {
                if UserDefaults.standard.bool(forKey: "LogSidebar") { log("sidebar: \(group.title) collapsed (\(group.workspaces.count))") }
                continue
            }
            let groupStart = topEntries.count
            guard group.isConnected else {
                appendItem(&topEntries, actionButton("Connect", symbol: "arrow.right", tooltip: "Connect to \(group.title) and show its workspaces",
                                                     inset: SidebarRow.treeLabelInset - 2) { [weak self] in
                    self?.onConnect?(key)
                }, indented: true)
                if let first = topEntries.dropFirst(groupStart).first?.view, let last = topEntries.last?.view {
                    nextTreeGroups.append((first, last))
                }
                continue
            }
            if let reason = group.retryPaused {
                appendItem(&topEntries, actionButton("Reconnect", symbol: "arrow.clockwise", tooltip: "Try \(group.title) again. \(reason)",
                                                     inset: SidebarRow.treeLabelInset - 2) { [weak self] in
                    self?.onReconnect?(key)
                }, indented: true)
            }
            for workspace in group.workspaces {
                let row = reusedWorkspaceRow(workspace, of: group)
                usedWorkspaceKeys.insert(Self.rowKey(key, workspace.id))
                appendItem(&topEntries, row, height: Self.rowHeight, indented: true)
            }
            if group.workspaces.isEmpty, group.retryPaused == nil {
                appendItem(&topEntries, makeCreateWorkspaceRow(for: group), height: Self.quietRowHeight, indented: true)
            }
            if topEntries.count > groupStart {
                nextTreeGroups.append((topEntries[groupStart].view, topEntries[topEntries.count - 1].view))
            }
        }
        treeGroups = nextTreeGroups

        // The Agents panel: segmented filter tabs in the header, then urgency-sorted rows with no
        // nested subheaders. Needs you and Done-with-message render as readable 2-line cards; Working
        // and message-less Done render as compact 1-line rows.
        order.append(.agentsHeader)
        if agentFilter == .all || agentFilter == .needsYou {
            for entry in inbox.needsYou {
                let row = reusedAgentRow(entry, twoLineCard: true, actions: true)
                usedAgentItems.insert(.agent(entry.machine, entry.pane))
                appendItem(&panelEntries, row, height: AgentRow.cardHeight)
            }
        }
        if agentFilter == .all || agentFilter == .done {
            for entry in inbox.done {
                let hasMessage = !(entry.info.inboxText ?? "").isEmpty
                let row = reusedAgentRow(entry, twoLineCard: hasMessage, actions: true)
                usedAgentItems.insert(.agent(entry.machine, entry.pane))
                appendItem(&panelEntries, row, height: hasMessage ? AgentRow.cardHeight : AgentRow.height)
            }
        }
        if agentFilter == .all || agentFilter == .working {
            for entry in inbox.working {
                let row = reusedAgentRow(entry, twoLineCard: false, actions: false)
                usedAgentItems.insert(.agent(entry.machine, entry.pane))
                appendItem(&panelEntries, row, height: AgentRow.height)
            }
        }
        if UserDefaults.standard.bool(forKey: "LogSidebar") {
            let names = { (list: [AgentEntry]) in list.map { "\($0.pane):\($0.info.state.rawValue)" }.joined(separator: " ") }
            log("inbox: needs you [\(names(inbox.needsYou))] done [\(names(inbox.done))] working [\(names(inbox.working))]")
        }

        // Prune departed rows from the keyed pools.
        for key in agentRowPool.keys where !usedAgentItems.contains(key) {
            if let removed = agentRowPool.removeValue(forKey: key) {
                rowHeightConstraints.removeValue(forKey: ObjectIdentifier(removed))
            }
        }
        for key in workspaceRowPool.keys where !usedWorkspaceKeys.contains(key) {
            if let removed = workspaceRowPool.removeValue(forKey: key) {
                rowHeightConstraints.removeValue(forKey: ObjectIdentifier(removed))
            }
        }

        reconcile(column, topEntries)
        reconcile(agentsColumn, panelEntries)
        isAgentsEmpty = panelEntries.isEmpty
        agentsEmptyState.configure(working: inbox.working.count, done: inbox.done.count)
        applyAgentsLayout()
        updateTreeGuides()
        if let cursor, !order.contains(cursor) { self.cursor = selectedItem ?? order.first }
        updateCursor()
        if UserDefaults.standard.bool(forKey: "LogSidebar") {
            log("sidebar: " + rows.values.map(\.name).sorted().joined(separator: ", "))
            log("sidebar rows: " + order.map { item in
                guard let row = itemRows[item] else { return "AGENTS" }
                return row.label.stringValue + (row.isSelected ? "*" : "")
            }.joined(separator: " | "))
        }
        applyProgress()
        refreshHoverSoon()
        startArrivedRename()
    }

    /// Renders the unified Views sidebar above the fixed-height Agents panel, either grouped cleanly by
    /// machine (default, with collapsible machine headers & vertical tree guides) or as a single flat list.
    func updateUnifiedViews(agents: [AgentEntry],
                            items: [UnifiedSidebarViewItem],
                            machineGroups: [UnifiedSidebarMachineGroup] = [],
                            machineChoices: [MachinePickerChoice],
                            grouping: SidebarViewsGrouping = SidebarViewsGrouping.current) {
        latest = { [weak self] in
            self?.updateUnifiedViews(agents: agents, items: items, machineGroups: machineGroups,
                                     machineChoices: machineChoices, grouping: SidebarViewsGrouping.current)
        }
        if isEditing || ChromeDrag.isActive || ViewDrag.isActive {
            pending = latest
            return
        }

        let tier1Count = AlertCoordinator.badgeCount(of: agents.map(\.info))
        footer.setUrgentCount(tier1Count)

        let inbox = AgentInbox.sections(agents)
        if (agentFilter == .done && inbox.done.isEmpty)
            || (agentFilter == .working && inbox.working.isEmpty) {
            agentFilter = .all
            UserDefaults.standard.set(agentFilter.rawValue, forKey: Self.agentsFilterKey)
        }
        agentsHeader.configure(needsYou: inbox.needsYou.count, done: inbox.done.count, working: inbox.working.count,
                               collapsed: isAgentsCollapsed, selectedFilter: agentFilter)

        let styleKey = "\(UIScale.factor)|\(effectiveAppearance.name.rawValue)|\(Theme.activeTheme?.id.rawValue ?? "auto")"
        if styleKey != lastPoolStyleKey {
            lastPoolStyleKey = styleKey
            agentRowPool.removeAll()
            workspaceRowPool.removeAll()
            unifiedViewRowPool.removeAll()
            rowHeightConstraints.removeAll()
        }

        unifiedViewsHeader.onCreateDefault = { [weak self] in self?.onCreateRootView?(nil) }
        unifiedViewsHeader.onCreateOnMachine = { [weak self] key in self?.onCreateRootView?(key) }
        unifiedViewsHeader.onConnectMachine = { [weak self] key in self?.onConnect?(key) }
        unifiedViewsHeader.onToggleGrouping = { [weak self] in self?.onToggleViewsGrouping?() }
        unifiedViewsHeader.configure(choices: machineChoices, grouping: grouping)

        rows = [:]
        order = []
        itemRows = [:]
        selectedItem = nil

        var topEntries: [SidebarEntry] = []
        var panelEntries: [SidebarEntry] = []
        var nextTreeGroups: [(first: NSView, last: NSView)] = []
        var nextUnifiedRows: [(id: RootViewID, row: UnifiedViewSidebarRow)] = []
        var usedRootIDs = Set<RootViewID>()
        var usedAgentItems = Set<Item>()

        func appendTop(_ view: NSView, height: CGFloat? = nil, spacingBefore: CGFloat? = nil,
                       spacingAfter: CGFloat? = nil, indented: Bool = false) {
            if let spacingBefore, !topEntries.isEmpty {
                topEntries[topEntries.count - 1].spacingAfter = spacingBefore
            }
            topEntries.append((view, height, spacingAfter, indented))
        }

        func makeRow(for item: UnifiedSidebarViewItem, showsMachineIcon: Bool) -> UnifiedViewSidebarRow {
            let row: UnifiedViewSidebarRow
            if let cached = unifiedViewRowPool[item.id] {
                row = cached
            } else {
                row = UnifiedViewSidebarRow(rootID: item.id)
                unifiedViewRowPool[item.id] = row
                rowCreationCount += 1
            }
            row.configure(item, showsMachineIcon: showsMachineIcon)
            row.onClick = { [weak self] in self?.onSelectRootView?(item.id) }
            row.onDoubleClick = { [weak self] in self?.beginRenameRootView(item.id) }
            row.onNewViewTab = { [weak self] in self?.onNewViewInRoot?(item.id) }
            row.contextMenu = { [weak self] in self?.onRootViewMenu?(item.id) }
            usedRootIDs.insert(item.id)
            nextUnifiedRows.append((item.id, row))
            return row
        }

        appendTop(unifiedViewsHeader, height: UnifiedViewsSectionHeader.height, spacingAfter: s(2))

        if grouping == .byMachine && !machineGroups.isEmpty {
            var urgentByMachine: [MachineKey: Int] = [:]
            for entry in inbox.needsYou { urgentByMachine[entry.machine, default: 0] += 1 }

            for (index, group) in machineGroups.enumerated() {
                let key = group.key
                let isCollapsed = collapsed.contains(key)
                let urgentFromItems = group.items
                    .compactMap(\.mark)
                    .filter { $0.mark == .needsYou || $0.mark == .error }
                    .reduce(0) { $0 + $1.count }
                let tooltip: String? = group.isMultiMachineSection
                    ? nil
                    : (group.isConnected
                        ? (group.isLocal ? "New View on this Mac (⌘N)" : "New View on \(group.title)")
                        : "Connect to \(group.title) and create a View there")
                let header = MachineHeader(
                    title: group.title,
                    status: group.status,
                    newWorkspaceTooltip: tooltip,
                    collapsed: isCollapsed,
                    count: group.isConnected ? group.items.count : 0,
                    urgentCount: max(group.isMultiMachineSection ? 0 : (urgentByMachine[key] ?? 0), urgentFromItems),
                    isLocal: group.isLocal,
                    customSymbol: group.isMultiMachineSection ? "square.stack.3d.up" : nil
                )
                header.onNewWorkspace = group.isMultiMachineSection ? nil : { [weak self] in
                    if group.isConnected {
                        self?.onCreateRootView?(key)
                    } else {
                        self?.onConnect?(key)
                    }
                }
                header.onToggle = { [weak self, weak header] in
                    if let chevron = header?.chevron {
                        chevron.setExpanded(isCollapsed, animated: true) { self?.toggleCollapsed(key) }
                    } else {
                        self?.toggleCollapsed(key)
                    }
                }
                if !group.isMultiMachineSection {
                    header.contextMenu = { [weak self] in self?.machineMenu?(key) }
                }
                appendTop(header, height: nil, spacingBefore: index > 0 ? Self.groupSpacing : nil, spacingAfter: s(2))
                if isCollapsed { continue }

                let groupStart = topEntries.count
                if !group.isConnected {
                    appendTop(actionButton("Connect", symbol: "arrow.right",
                                           tooltip: "Connect to \(group.title) and show its Views",
                                           inset: SidebarRow.treeLabelInset - 2) { [weak self] in
                        self?.onConnect?(key)
                    }, indented: true)
                    if let first = topEntries.dropFirst(groupStart).first?.view, let last = topEntries.last?.view {
                        nextTreeGroups.append((first, last))
                    }
                    continue
                }
                if let reason = group.retryPaused {
                    appendTop(actionButton("Reconnect", symbol: "arrow.clockwise",
                                           tooltip: "Try \(group.title) again. \(reason)",
                                           inset: SidebarRow.treeLabelInset - 2) { [weak self] in
                        self?.onReconnect?(key)
                    }, indented: true)
                }
                for item in group.items {
                    let row = makeRow(for: item, showsMachineIcon: group.isMultiMachineSection)
                    appendTop(row, height: Self.rowHeight, indented: true)
                }
                if group.items.isEmpty && group.retryPaused == nil && !group.isMultiMachineSection {
                    appendTop(actionButton("New View", symbol: "plus",
                                           tooltip: "New View on \(group.title)",
                                           inset: SidebarRow.treeLabelInset - 2) { [weak self] in
                        self?.onCreateRootView?(key)
                    }, height: Self.quietRowHeight, indented: true)
                }
                if topEntries.count > groupStart {
                    nextTreeGroups.append((topEntries[groupStart].view, topEntries[topEntries.count - 1].view))
                }
            }
        } else {
            for item in items {
                let row = makeRow(for: item, showsMachineIcon: true)
                appendTop(row, height: Self.rowHeight, indented: false)
            }
            if items.isEmpty {
                let emptyRow = actionButton("New View", symbol: "plus", tooltip: "Create your first View (⌘N)", inset: s(8)) { [weak self] in
                    self?.onCreateRootView?(nil)
                }
                appendTop(emptyRow, height: Self.rowHeight)
            }
        }

        treeGroups = nextTreeGroups
        unifiedViewRows = nextUnifiedRows

        order.append(.agentsHeader)
        if agentFilter == .all || agentFilter == .needsYou {
            for entry in inbox.needsYou {
                let row = reusedAgentRow(entry, twoLineCard: true, actions: true)
                usedAgentItems.insert(.agent(entry.machine, entry.pane))
                panelEntries.append((row, AgentRow.cardHeight, nil, false))
            }
        }
        if agentFilter == .all || agentFilter == .done {
            for entry in inbox.done {
                let hasMessage = !(entry.info.inboxText ?? "").isEmpty
                let row = reusedAgentRow(entry, twoLineCard: hasMessage, actions: true)
                usedAgentItems.insert(.agent(entry.machine, entry.pane))
                panelEntries.append((row, hasMessage ? AgentRow.cardHeight : AgentRow.height, nil, false))
            }
        }
        if agentFilter == .all || agentFilter == .working {
            for entry in inbox.working {
                let row = reusedAgentRow(entry, twoLineCard: false, actions: false)
                usedAgentItems.insert(.agent(entry.machine, entry.pane))
                panelEntries.append((row, AgentRow.height, nil, false))
            }
        }

        for key in agentRowPool.keys where !usedAgentItems.contains(key) {
            if let removed = agentRowPool.removeValue(forKey: key) {
                rowHeightConstraints.removeValue(forKey: ObjectIdentifier(removed))
            }
        }
        for key in unifiedViewRowPool.keys where !usedRootIDs.contains(key) {
            if let removed = unifiedViewRowPool.removeValue(forKey: key) {
                rowHeightConstraints.removeValue(forKey: ObjectIdentifier(removed))
            }
        }

        reconcile(column, topEntries)
        reconcile(agentsColumn, panelEntries)
        isAgentsEmpty = panelEntries.isEmpty
        agentsEmptyState.configure(working: inbox.working.count, done: inbox.done.count)
        applyAgentsLayout()
        updateTreeGuides()
        applyProgress()
        refreshHoverSoon()
    }

    /// Starts inline rename for a top-level Unified View row.
    func beginRenameRootView(_ rootID: RootViewID) {
        guard let row = unifiedViewRowPool[rootID] else { return }
        let currentName = row.label.stringValue
        row.scrollToVisible(row.bounds)
        row.onEditingEnded = { [weak self] in
            self?.onEditingEnded?()
            self?.runPending()
        }
        row.beginEditing(currentName) { [weak self] text in
            guard let self, !text.isEmpty, text != currentName else { return }
            row.label.stringValue = text
            self.onRenameRootView?(rootID, text)
        }
    }

    private func reusedAgentRow(_ entry: AgentEntry, twoLineCard: Bool, actions: Bool) -> AgentRow {
        let item = Item.agent(entry.machine, entry.pane)
        let isUrgent = entry.info.mark == .needsYou || entry.info.mark == .error
        let onReply: (() -> Void)? = (isUrgent && twoLineCard && entry.canReply && entry.info.acceptsReplies)
            ? { [weak self] in self?.onReplyAgent?(entry.machine, entry.pane) }
            : ((isUrgent && twoLineCard) ? { [weak self] in self?.onOpenAgent?(entry.machine, entry.pane) } : nil)
        let onResolve: (() -> Void)? = actions ? { [weak self] in self?.onResolveAgent?(entry.machine, entry.pane) } : nil
        let onMute: (() -> Void)? = actions && entry.canMute ? { [weak self] in self?.onMuteAgent?(entry.machine, entry.pane) } : nil

        let row: AgentRow
        if let cached = agentRowPool[item], cached.isTwoLineCard == twoLineCard,
           (cached.resolve != nil) == (onResolve != nil),
           (cached.mute != nil) == (onMute != nil),
           (cached.replyButton != nil) == (onReply != nil) {
            row = cached
            row.configure(entry, onReply: onReply, onResolve: onResolve, onMute: onMute)
        } else {
            row = AgentRow(entry, twoLineCard: twoLineCard, onReply: onReply, onResolve: onResolve, onMute: onMute)
            agentRowPool[item] = row
            rowCreationCount += 1
        }
        row.onClick = { [weak self] in self?.onOpenAgent?(entry.machine, entry.pane) }
        row.contextMenu = { [weak self] in self?.agentRowMenu?(entry.machine, entry.pane, entry.offersReplies) }
        order.append(item)
        itemRows[item] = row
        return row
    }

    private func reusedWorkspaceRow(_ workspace: Workspace, of group: SidebarGroup) -> WorkspaceRow {
        let key = group.key
        let rowKey = Self.rowKey(key, workspace.id)
        let row: WorkspaceRow
        if let cached = workspaceRowPool[rowKey] {
            row = cached
        } else {
            row = WorkspaceRow()
            workspaceRowPool[rowKey] = row
            rowCreationCount += 1
        }
        row.onNewTab = { [weak self] in self?.onNewTab?(key, workspace.id) }
        let name = heldNames.title(for: rowKey, model: workspace.name) ?? workspace.name
        if row.label.stringValue != name { row.label.stringValue = name }
        row.toolTip = SidebarRow.tabsText(workspace.tabs.count)
        row.onClick = { [weak self] in self?.onSelect?(key, workspace.id) }
        row.dragPayload = { [weak self] in
            guard let self, canDrag(key) else { return nil }
            return ChromeDrag.Payload(kind: .workspace, machine: key, id: workspace.id, workspace: workspace.id)
        }
        row.onDoubleClick = { [weak self] in self?.beginRename(key, workspace.id) }
        row.onClose = { [weak self] in self?.onClose?(key, workspace.id) }
        row.contextMenu = { [weak self] in self?.workspaceMenu(key, workspace.id) }
        row.highlight = WorkspaceHighlights.get(key, workspace.id)?.color
        rows[rowKey] = (row, name)
        row.isSelected = workspace.id == group.selected
        row.set(mark: group.marks[workspace.id], tabs: workspace.tabs.count)
        let item = Item.workspace(key, workspace.id)
        order.append(item)
        itemRows[item] = row
        if row.isSelected { selectedItem = item }
        return row
    }

    /// The progress of panes that have an agent row, by pane. Applied to the rows there are, never by
    /// building them again (progress moves up to once a second, and isn't in `layoutSignature`); a rebuild
    /// picks it up from here.
    private(set) var progress: [PaneKey: PaneProgress] = [:]

    func setProgress(_ progress: [PaneKey: PaneProgress]) {
        guard progress != self.progress else { return }
        self.progress = progress
        applyProgress()
    }

    private func applyProgress() {
        for (item, row) in itemRows {
            guard case .agent(let machine, let pane) = item, let row = row as? AgentRow else { continue }
            row.progressBar.progress = progress[PaneKey(machine: machine, pane: pane)]
        }
    }

    /// The inbox's agent rows, top to bottom (tests).
    var agentRows: [AgentRow] { order.compactMap { itemRows[$0] as? AgentRow } }

    /// Everything the rows show, apart from which one is selected.
    private var lastSignature = ""

    /// A section's title: "NEEDS YOU  2", "DONE  1", "WORKSPACES". An inbox section's has the notification
    /// switches on its right-click.
    private func addSectionHeader(_ title: String, count: Int?, inbox: Bool) {
        if let last = column.arrangedSubviews.last { column.setCustomSpacing(Self.sectionSpacing, after: last) }
        let header = SectionHeader(title: title, count: count)
        if inbox { header.contextMenu = { [weak self] in self?.agentsMenu?() } }
        add(header, height: SectionHeader.height)
    }

    /// An agent's row in the inbox. `actions`: Mute and Resolve under the pointer (not for working agents).
    private func addAgent(_ entry: AgentEntry, actions: Bool) {
        let row = AgentRow(entry, onResolve: actions ? { [weak self] in self?.onResolveAgent?(entry.machine, entry.pane) } : nil,
                           onMute: actions && entry.canMute ? { [weak self] in self?.onMuteAgent?(entry.machine, entry.pane) } : nil)
        row.onClick = { [weak self] in self?.onOpenAgent?(entry.machine, entry.pane) }
        row.contextMenu = { [weak self] in self?.agentRowMenu?(entry.machine, entry.pane, entry.offersReplies) }
        add(row, height: AgentRow.height)
        let item = Item.agent(entry.machine, entry.pane)
        order.append(item)
        itemRows[item] = row
    }

    // MARK: Hover

    private var hoverObservers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private var hoverCheck: Timer?

    /// Every hover look in the sidebar (rows, toggles, the headers' +), from where the pointer is now:
    /// only what is under it, and nothing once it has left. Enter and exit events alone can't be trusted:
    /// rows move, scroll and are rebuilt under a pointer that isn't moving, and an exit can go missing.
    func refreshHover() {
        var any = false
        func walk(_ view: NSView) {
            for sub in view.subviews {
                if let item = sub as? HoverRefreshing {
                    item.refreshHover()
                    any = any || item.isHovering
                }
                walk(sub)
            }
        }
        walk(self)
        // While anything shows hover, look again twice a second, so a hover can never outlive the pointer.
        if any, hoverCheck == nil {
            hoverCheck = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshHover() }
            }
        } else if !any {
            hoverCheck?.invalidate()
            hoverCheck = nil
        }
    }

    /// Rows were rebuilt, moved or reselected: once they are laid out, hover follows the pointer.
    private func refreshHoverSoon() {
        DispatchQueue.main.async { [weak self] in self?.refreshHover() }
    }

    override func layout() {
        super.layout()
        updateTreeGuides()
        refreshHover()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { refreshHover() }
    override func mouseMoved(with event: NSEvent) { refreshHover() }
    override func mouseExited(with event: NSEvent) { refreshHover() }

    // The window losing focus, hiding, resizing or changing spaces, or the app going to the background,
    // can each swallow an exit.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else {
            hoverCheck?.invalidate()
            hoverCheck = nil
            return
        }
        let windowNames: [Notification.Name] = [
            NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResizeNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
        ]
        let appNames: [Notification.Name] = [
            NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification, NSApplication.didHideNotification,
        ]
        for (names, object) in [(windowNames, window as AnyObject), (appNames, NSApp as AnyObject)] {
            for name in names {
                windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshHover() }
                })
            }
        }
        refreshHover()
    }

    private func layoutSignature(agents: [AgentEntry], groups: [SidebarGroup]) -> String {
        var parts: [String] = ["\(UIScale.factor) \(effectiveAppearance.name.rawValue)", collapsed.sorted().joined(separator: ","),
                               agentFilter.rawValue]
        for agent in agents {
            parts.append("a \(agent.machine) \(agent.machineName) \(agent.pane) \(agent.paneTitle ?? "") \(agent.tabTitle ?? "") "
                         + "\(agent.workspace?.name ?? "") \(agent.canReply) \(agent.canMute) \(agent.info)")
        }
        for group in groups {
            parts.append("g \(group.key) \(group.title) \(String(describing: group.status.color)) \(group.status.text ?? "") "
                         + "\(group.isConnected) \(group.isLocal) \(group.retryPaused ?? "-")")
            for workspace in group.workspaces {
                let rowKey = Self.rowKey(group.key, workspace.id)
                parts.append("w \(workspace.id) \(heldNames.title(for: rowKey, model: workspace.name) ?? workspace.name) "
                             + "\(String(describing: group.marks[workspace.id])) \(workspace.tabs.count)")
            }
        }
        return parts.joined(separator: "\n")
    }

    /// The selection rules of `addWorkspace`, applied to the rows already there.
    private func applySelection(_ groups: [SidebarGroup]) {
        selectedItem = nil
        for group in groups where !collapsed.contains(group.key) && group.isConnected {
            for workspace in group.workspaces {
                let rowKey = Self.rowKey(group.key, workspace.id)
                guard let row = rows[rowKey]?.row else { continue }
                row.isSelected = workspace.id == group.selected
                row.highlight = WorkspaceHighlights.get(group.key, workspace.id)?.color
                if row.isSelected { selectedItem = .workspace(group.key, workspace.id) }
            }
        }
        if let cursor, !order.contains(cursor) { self.cursor = selectedItem ?? order.first }
        updateCursor()
        if UserDefaults.standard.bool(forKey: "LogSidebar") { log("sidebar: selection moved") }
        refreshHoverSoon()
        startArrivedRename()
    }

    /// A name is being edited in place (the sidebar holds its updates until it ends).
    var isEditing: Bool {
        rows.values.contains { $0.row.isEditing } || unifiedViewRowPool.values.contains { $0.isEditing }
    }

    /// A workspace's row: its name, then its agents chip and its tab count on the trailing edge.
    private func addWorkspace(_ workspace: Workspace, of group: SidebarGroup) {
        let key = group.key
        let rowKey = Self.rowKey(key, workspace.id)
        let row = WorkspaceRow()
        row.onNewTab = { [weak self] in self?.onNewTab?(key, workspace.id) }
        let name = heldNames.title(for: rowKey, model: workspace.name) ?? workspace.name
        row.label.stringValue = name
        row.toolTip = SidebarRow.tabsText(workspace.tabs.count)
        row.onClick = { [weak self] in self?.onSelect?(key, workspace.id) }
        row.dragPayload = { [weak self] in
            guard let self, canDrag(key) else { return nil }
            return ChromeDrag.Payload(kind: .workspace, machine: key, id: workspace.id, workspace: workspace.id)
        }
        row.onDoubleClick = { [weak self] in self?.beginRename(key, workspace.id) }
        row.onClose = { [weak self] in self?.onClose?(key, workspace.id) }
        row.contextMenu = { [weak self] in self?.workspaceMenu(key, workspace.id) }
        row.highlight = WorkspaceHighlights.get(key, workspace.id)?.color
        rows[rowKey] = (row, name)
        row.isSelected = workspace.id == group.selected
        row.set(mark: group.marks[workspace.id], tabs: workspace.tabs.count)
        add(row, height: Self.rowHeight)
        let item = Item.workspace(key, workspace.id)
        order.append(item)
        itemRows[item] = row
        if row.isSelected { selectedItem = item }
    }

    /// The quiet New Workspace row's height.
    static var quietRowHeight: CGFloat { s(24) }

    /// A workspace row's right-click menu. Close lives here (and ⇧⌘W), not on the row.
    func workspaceMenu(_ machine: MachineKey, _ id: WorkspaceID) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "New Tab") { [weak self] in self?.onNewTab?(machine, id) })
        if let onOpenInNewWindow {
            menu.addItem(ClosureMenuItem(title: "Open in New Window") { onOpenInNewWindow(machine, id) })
        }
        menu.addItem(ClosureMenuItem(title: "Rename Workspace") { [weak self] in self?.beginRename(machine, id) })
        menu.addItem(NSMenu.highlightItem(current: WorkspaceHighlights.get(machine, id)) { [weak self] color in
            WorkspaceHighlights.set(color, machine, id)
            self?.rows[Self.rowKey(machine, id)]?.row.highlight = color?.color
        })
        if let notifyItem = workspaceNotifyMenu?(machine, id) {
            menu.addItem(notifyItem)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Close Workspace…") { [weak self] in self?.onClose?(machine, id) })
        return menu
    }

    // MARK: Keyboard

    /// Whether the sidebar has the keyboard (View ▸ Move Focus to Sidebar). Only then does it take first
    /// responder, so a click on its empty space never takes typing away from the terminal.
    private var wantsKeyboard = false
    override var acceptsFirstResponder: Bool { wantsKeyboard }
    var hasKeyboard: Bool { window?.firstResponder === self }

    /// Takes the keyboard, with the cursor on the selected workspace's row (not in the Agents panel below).
    func takeKeyboard() {
        wantsKeyboard = true
        cursor = selectedItem ?? order.first { if case .workspace = $0 { return true } else { return false } } ?? order.first
        if let cursor { reveal(cursor) }
        window?.makeFirstResponder(self)
    }

    /// An agent's row the cursor reaches while the panel is collapsed: the panel opens, so it can be seen.
    private func reveal(_ item: Item) {
        guard case .agent = item, isAgentsCollapsed else { return }
        setAgentsCollapsed(false, animated: false)
        layoutSubtreeIfNeeded()
    }

    override func becomeFirstResponder() -> Bool {
        defer { updateCursor() }
        return true
    }

    override func resignFirstResponder() -> Bool {
        // An inline rename borrows the keyboard and gives it back.
        if !isEditing { wantsKeyboard = false }
        DispatchQueue.main.async { [weak self] in self?.updateCursor() }
        return true
    }

    private func updateCursor() {
        let shown = hasKeyboard ? cursor : nil
        for (item, row) in itemRows { row.showsCursor = item == shown }
        // The header never scrolls: it is outside both lists.
        agentsHeader.showsCursor = shown == .agentsHeader
        if let shown, let row = itemRows[shown] { row.scrollToVisible(row.bounds) }
    }

    /// ↑ ↓ move through the workspace rows, the Agents panel's header and then its rows, in the order they
    /// show. A workspace is selected as the cursor reaches it and Return renames it; an agent's row only takes
    /// the cursor (opening a collapsed panel), and Return opens its pane. On the header, as in an outline,
    /// ← collapses the panel, → opens it (and, open, moves to its first row), and Return or Space toggles it;
    /// ← on an agent's row collapses the panel and leaves the cursor on the header. Esc goes back to the
    /// terminal.
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126: move(by: -1)
        case 125: move(by: 1)
        case 123:  // ←
            switch cursor {
            case .agentsHeader: setAgentsCollapsed(true)
            case .agent:
                setAgentsCollapsed(true)
                go(to: .agentsHeader)
            case .workspace, nil: super.keyDown(with: event)
            }
        case 124:  // →
            guard cursor == .agentsHeader else { return super.keyDown(with: event) }
            if isAgentsCollapsed {
                setAgentsCollapsed(false)
            } else if let first = order.first(where: { if case .agent = $0 { return true } else { return false } }) {
                go(to: first)
            }
        case 49:  // Space
            guard cursor == .agentsHeader else { return super.keyDown(with: event) }
            setAgentsCollapsed(!isAgentsCollapsed)
        case 36, 76:
            switch cursor {
            case .workspace(let key, let id): beginRename(key, id)
            case .agent(let key, let pane): onOpenAgent?(key, pane)
            case .agentsHeader: setAgentsCollapsed(!isAgentsCollapsed)
            case nil: break
            }
        case 53:
            wantsKeyboard = false
            onFocusTerminal?()
        default:
            super.keyDown(with: event)
        }
    }

    private func move(by step: Int) {
        guard !order.isEmpty else { return }
        let index = cursor.flatMap { order.firstIndex(of: $0) } ?? (step > 0 ? -1 : order.count)
        let next = min(max(index + step, 0), order.count - 1)
        guard next != index else { return }
        go(to: order[next])
    }

    private func go(to item: Item) {
        cursor = item
        reveal(item)
        updateCursor()
        if case .workspace(let key, let id) = item { onSelect?(key, id) }
    }

    static func createWorkspaceTooltip(_ group: SidebarGroup) -> String {
        group.isConnected
            ? (group.isLocal ? "New Workspace on this Mac (⌘N)" : "New Workspace on \(group.title)")
            : "Connect to \(group.title) and make a workspace there"
    }

    /// A quiet "New Workspace" row, for a machine that has none: dim text in line with the workspace
    /// names, brightening under the pointer.
    private func makeCreateWorkspaceRow(for group: SidebarGroup) -> ChromeItem {
        let key = group.key
        let row = ChromeItem(closable: false)
        row.label.stringValue = "New Workspace"
        row.label.font = NSFont.systemFont(ofSize: s(12))
        row.constraints.filter { $0.firstItem === row.label && $0.firstAttribute == .leading }.forEach { $0.constant = SidebarRow.treeLabelInset }
        row.toolTip = Self.createWorkspaceTooltip(group)
        row.onClick = { [weak self] in self?.onCreateWorkspace?(key) }
        row.setAccessibilityLabel("New Workspace")
        if UserDefaults.standard.bool(forKey: "LogSidebar") { log("sidebar: \(group.title): New Workspace row") }
        return row
    }

    private func runPending() {
        let update = pending
        pending = nil
        update?()
    }

    /// A machine's workspace rows, top to bottom (drops; collapsed machines have none).
    func workspaceRows(of machine: MachineKey) -> [(id: WorkspaceID, row: SidebarRow)] {
        order.compactMap { item in
            guard case .workspace(let key, let id) = item, key == machine, let row = itemRows[item] as? SidebarRow else { return nil }
            return (id, row)
        }
    }

    private static func rowKey(_ machine: MachineKey, _ id: WorkspaceID) -> String { "\(machine)/\(id)" }

    /// A workspace just made here, renamed as soon as its row is listed (New Workspace is make + rename
    /// in one action). It waits for the daemon's model rather than a placeholder row, so a rebuild in
    /// between, or a remote machine's round trip, can't take the field away.
    private var renameOnArrival: (machine: MachineKey, id: WorkspaceID)?

    /// Starts the inline rename of a new workspace once its row is in the sidebar (now, if it already is).
    /// Return names it, Esc or an empty name keeps the default, and either way the terminal gets the keyboard.
    func renameWhenListed(_ machine: MachineKey, _ id: WorkspaceID) {
        renameOnArrival = (machine, id)
        startArrivedRename()
    }

    /// Called after every update: begins a waiting rename once its row exists. One turn of the run loop
    /// later, so the window's own focus changes for the new workspace have happened first.
    private func startArrivedRename() {
        guard let target = renameOnArrival, rows[Self.rowKey(target.machine, target.id)] != nil, !isEditing else { return }
        renameOnArrival = nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if UserDefaults.standard.bool(forKey: "LogSidebar") { log("sidebar: renaming new workspace \(target.id)") }
            beginRename(target.machine, target.id, thenTerminal: true)
        }
    }

    /// Edits a workspace's name in place. `thenTerminal`: the terminal takes the keyboard afterwards even
    /// if the sidebar had it.
    func beginRename(_ machine: MachineKey, _ id: WorkspaceID, thenTerminal: Bool = false) {
        expand(machine)
        guard let (row, name) = rows[Self.rowKey(machine, id)] else { return }
        row.scrollToVisible(row.bounds)
        let keyboard = hasKeyboard && !thenTerminal
        row.onEditingEnded = { [weak self] in
            guard let self else { return }
            if UserDefaults.standard.bool(forKey: "LogSidebar") { log("sidebar: editing ended, showing \(row.label.stringValue)") }
            if keyboard { window?.makeFirstResponder(self) } else { onEditingEnded?() }
            runPending()
        }
        row.beginEditing(name) { [weak self] text in
            guard let self, !text.isEmpty, text != name else { return }
            row.label.stringValue = text
            if UserDefaults.standard.bool(forKey: "LogSidebar") { log("sidebar: committed \(text), shown at once") }
            heldNames.hold(Self.rowKey(machine, id), from: name, to: text)
            DispatchQueue.main.asyncAfter(deadline: .now() + HeldTitles<String>.lifetime + 0.1) { [weak self] in
                guard let self, !isEditing else { return }
                latest?()
            }
            onRename?(machine, id, text)
        }
    }

    /// A view for one of the columns, its height (nil: its own), spacing after it, and whether it sits
    /// inside a machine's tree guide.
    private typealias SidebarEntry = (view: NSView, height: CGFloat?, spacingAfter: CGFloat?, indented: Bool)

    /// Puts `entries` in `stack` in place: the same views in the same order only get their heights checked,
    /// so reused rows aren't taken out and put back.
    private func reconcile(_ stack: NSStackView, _ entries: [SidebarEntry]) {
        if !entries.map(\.view).elementsEqual(stack.arrangedSubviews, by: ===) {
            for existing in stack.arrangedSubviews {
                stack.removeArrangedSubview(existing)
                existing.removeFromSuperview()
            }
            for entry in entries {
                add(entry.view, height: entry.height, indented: entry.indented, to: stack)
            }
        } else {
            for entry in entries {
                if let h = entry.height, let c = rowHeightConstraints[ObjectIdentifier(entry.view)], c.constant != h {
                    c.constant = h
                }
            }
        }
        for entry in entries {
            if let spacing = entry.spacingAfter {
                stack.setCustomSpacing(spacing, after: entry.view)
            }
        }
    }

    /// Adds `view` to `stack` (nil: the top part's column).
    private func add(_ view: NSView, height: CGFloat? = nil, indented: Bool = false, to stack: NSStackView? = nil) {
        let stack = stack ?? column
        stack.addArrangedSubview(view)
        // Everything spans its column (or the tree's content area when indented), so it follows the sidebar's width.
        let inset = indented ? MachineHeader.treeRowInset : 0
        view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -inset).isActive = true
        if let height {
            let id = ObjectIdentifier(view)
            if let existing = rowHeightConstraints[id] {
                existing.constant = height
                existing.isActive = true
            } else {
                let c = view.heightAnchor.constraint(equalToConstant: height)
                c.isActive = true
                rowHeightConstraints[id] = c
            }
        }
    }

    /// Positions the 1 pt vertical tree guide line beside each expanded machine's workspaces.
    private func updateTreeGuides() {
        guard let document = workspacesDocument, let hostLayer = document.layer else { return }
        while treeGuideLayers.count > treeGroups.count {
            treeGuideLayers.removeLast().removeFromSuperlayer()
        }
        while treeGuideLayers.count < treeGroups.count {
            let line = CALayer()
            hostLayer.addSublayer(line)
            treeGuideLayers.append(line)
        }
        var guideColor = NSColor.clear.cgColor
        withAppearance {
            guideColor = Theme.divider.withAlphaComponent(effectiveAppearance.isDark ? 0.55 : 0.65).cgColor
        }
        let x = (Self.columnLeading + MachineHeader.treeGuideX).rounded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, group) in treeGroups.enumerated() {
            let first = document.convert(group.first.bounds, from: group.first)
            let last = document.convert(group.last.bounds, from: group.last)
            let topY = min(first.minY, last.minY) + s(1)
            let bottomY = max(first.maxY, last.maxY) - s(1)
            let line = treeGuideLayers[index]
            line.backgroundColor = guideColor
            line.frame = CGRect(x: x, y: topY, width: 1, height: max(0, bottomY - topY))
        }
        CATransaction.commit()
    }

    /// A dim, single-line action, with its icon where row titles start.
    /// `inset`: where the icon starts (inside a machine's group, in line with the names).
    private func actionButton(_ title: String, symbol: String, tooltip: String, inset: CGFloat = 8,
                              action: @escaping () -> Void) -> NSView {
        let button = ClosureButton(title: title, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: s(10), weight: .medium))
        button.imagePosition = .imageLeading
        button.isBordered = false
        button.contentTintColor = Theme.dimText
        button.attributedTitle = NSAttributedString(string: " " + title, attributes: [.foregroundColor: Theme.dimText, .font: NSFont.systemFont(ofSize: s(12))])
        button.toolTip = tooltip
        let wrapper = NSView()
        button.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: inset),
            button.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            wrapper.heightAnchor.constraint(equalToConstant: Self.rowHeight),
        ])
        return wrapper
    }

    /// Drag the sidebar's right edge to resize it.
    var onResize: ((CGFloat) -> Void)?
    var onResizeEnd: (() -> Void)?

    // Empty sidebar space drags the window, like a title bar.
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}


/// A machine's compact tree header: laptop/server icon, Title Case name, subtle status dot,
/// optional collapsed chevron/urgent chip, and a quiet + for a new workspace. Right-click for the machine's menu.
final class MachineHeader: NSView, HoverRefreshing {
    var contextMenu: (() -> NSMenu?)?
    var onNewWorkspace: (() -> Void)?
    /// Clicking the header (not its +) collapses or expands the group, when set.
    var onToggle: (() -> Void)?
    /// The machine's leading icon (`laptopcomputer` for local, `server.rack` for remote).
    private(set) var iconView = NSImageView()
    /// The group's disclosure chevron (machines that can collapse).
    private(set) var chevron: DisclosureChevron?
    /// The quiet + that makes a workspace on this machine (shown when there's a tooltip for it).
    private(set) var newWorkspaceButton: QuietButton?
    /// Urgent chip shown on collapsed machine headers when agents on this machine need attention.
    private(set) var urgentChip: AgentChip?

    /// Leading inset of the machine's laptop/server icon (aligns under the window's traffic lights).
    static var iconInset: CGFloat { s(1) }
    /// Box width of the machine icon (wide enough so `laptopcomputer` isn't shrunk vertically vs `server.rack`).
    static var iconWidth: CGFloat { s(16) }
    /// Box height of the machine icon.
    static var iconSize: CGFloat { s(13) }
    /// Horizontal centre of the 1 pt vertical tree guide line under the machine icon.
    static var treeGuideX: CGFloat { iconInset + iconWidth / 2 }
    /// Leading inset of indented workspace rows inside the machine's tree.
    static var treeRowInset: CGFloat { s(11) }
    /// Where a machine's name starts (after its icon); indented workspace rows align their names here too.
    static var nameInset: CGFloat { s(21) }

    private let dot = NSView()
    private let statusColor: NSColor?
    private let isCollapsedState: Bool
    private(set) var isHovering = false {
        didSet {
            guard isHovering != oldValue else { return }
            applyHoverAppearance()
        }
    }

    /// `collapsed` nil: no disclosure chevron. `count` shows after the title while
    /// collapsed, so a closed group still says how many workspaces it holds.
    init(title: String, status: (color: NSColor?, text: String?), newWorkspaceTooltip: String?,
         collapsed: Bool? = nil, count: Int = 0, urgentCount: Int = 0, isLocal: Bool = false,
         customSymbol: String? = nil) {
        self.statusColor = status.color
        self.isCollapsedState = collapsed == true
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = s(5)

        let symbolName = customSymbol ?? (isLocal ? "laptopcomputer" : "server.rack")
        // `laptopcomputer` has a wider ~1.45:1 aspect ratio than `server.rack`, so a larger point size
        // gives both icons matching optical height and visual weight.
        let iconPt: CGFloat = customSymbol != nil ? s(11) : s(isLocal ? 12.5 : 10.5)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: isLocal ? "This Mac" : "Remote machine")?
            .withSymbolConfiguration(.init(pointSize: iconPt, weight: .medium))
        iconView.contentTintColor = Theme.dimText
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)

        let shownTitle = title + (collapsed == true && count > 0 ? "  \(count)" : "")
        let label = NSTextField(labelWithString: shownTitle)
        label.font = NSFont.systemFont(ofSize: s(11.5), weight: .semibold)
        label.textColor = Theme.secondaryText
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = s(2.5)
        dot.isHidden = status.color == nil

        let detail = NSTextField(wrappingLabelWithString: status.text ?? "")
        detail.font = NSFont.systemFont(ofSize: s(10.5))
        detail.textColor = Theme.dimText
        detail.maximumNumberOfLines = 3
        detail.isHidden = status.text == nil
        detail.toolTip = status.text

        let add = QuietButton(symbol: "plus", label: "New Workspace", pointSize: s(10.5)) { [weak self] in self?.onNewWorkspace?() }
        newWorkspaceButton = add
        add.toolTip = newWorkspaceTooltip
        add.isHidden = newWorkspaceTooltip == nil

        let chevron = DisclosureChevron(expanded: collapsed == false)
        chevron.isHidden = collapsed == nil
        chevron.setAccessibilityLabel(collapsed == true ? "Show workspaces" : "Hide workspaces")
        if collapsed != nil { self.chevron = chevron }

        let chip: AgentChip? = (collapsed == true && urgentCount > 0)
            ? AgentChip(AgentMarkCount(mark: .needsYou, count: urgentCount))
            : nil
        self.urgentChip = chip

        var subviewsList: [NSView] = [iconView, label, dot, detail, chevron, add]
        if let chip { subviewsList.append(chip) }
        for view in subviewsList {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        let chevronSize = s(12)
        var constraints: [NSLayoutConstraint] = [
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.iconInset),
            iconView.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconWidth),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconSize),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.nameInset),
            label.topAnchor.constraint(equalTo: topAnchor, constant: s(3)),
            dot.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: s(5)),
            dot.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: s(5)),
            dot.heightAnchor.constraint(equalToConstant: s(5)),
            add.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-4)),
            add.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            add.widthAnchor.constraint(equalToConstant: s(18)),
            add.heightAnchor.constraint(equalToConstant: s(18)),
            chevron.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: chevronSize),
            chevron.heightAnchor.constraint(equalToConstant: chevronSize),
            detail.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-8)),
            detail.topAnchor.constraint(equalTo: label.bottomAnchor, constant: s(2)),
            (status.text == nil ? label.bottomAnchor : detail.bottomAnchor).constraint(equalTo: bottomAnchor, constant: s(-2)),
        ]
        if let chip {
            constraints.append(contentsOf: [
                chip.trailingAnchor.constraint(equalTo: add.leadingAnchor, constant: s(-3)),
                chip.centerYAnchor.constraint(equalTo: label.centerYAnchor),
                chevron.trailingAnchor.constraint(equalTo: chip.leadingAnchor, constant: s(-3)),
                dot.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: s(-4)),
            ])
        } else {
            constraints.append(contentsOf: [
                chevron.trailingAnchor.constraint(equalTo: add.leadingAnchor, constant: s(-2)),
                dot.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: s(-4)),
            ])
        }
        NSLayoutConstraint.activate(constraints)
        applyHoverAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyHoverAppearance() {
        chevron?.alphaValue = isCollapsedState ? 0.85 : (isHovering ? 0.65 : 0)
        withAppearance {
            dot.layer?.backgroundColor = statusColor?.cgColor
            layer?.backgroundColor = isHovering ? Theme.hover.withAlphaComponent(0.55).cgColor : NSColor.clear.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyHoverAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        refreshHover()
    }

    func refreshHover() { isHovering = Pointer.isOver(self) }
    override func mouseEntered(with event: NSEvent) { refreshHover() }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // A header that toggles takes the press (it doesn't drag the window) and toggles on the release, once:
    // the second click of a double-click doesn't flip it back, and a press that leaves the header does nothing.
    // One that doesn't toggle drags the window, like the sidebar's empty space.
    override func mouseDown(with event: NSEvent) {
        if onToggle == nil { window?.performDrag(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let onToggle, event.clickCount <= 1, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggle()
    }
}

/// A section's title in the Agents panel ("NEEDS YOU", "DONE"): small, uppercase and dim,
/// with the section's count at the trailing edge.
final class SectionHeader: NSView {
    static var height: CGFloat { s(22) }
    var contextMenu: (() -> NSMenu?)?
    let title = NSTextField(labelWithString: "")
    let count = NSTextField(labelWithString: "")

    init(title text: String, count number: Int?) {
        super.init(frame: .zero)
        title.stringValue = text.uppercased()
        title.font = NSFont.systemFont(ofSize: s(10.5), weight: .semibold)
        title.textColor = Theme.dimText
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.stringValue = number.map { "\($0)" } ?? ""
        count.font = NSFont.monospacedDigitSystemFont(ofSize: s(10.5), weight: .semibold)
        count.textColor = Theme.dimText
        count.isHidden = number == nil
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(number.map { "\(text), \($0) \($0 == 1 ? "agent" : "agents")" } ?? text)
        for view in [title, count] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(10)),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            count.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-10)),
            count.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: count.leadingAnchor, constant: s(-6)),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

    // Like the rest of the sidebar's empty space, it drags the window.
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}


/// The Agents panel at the bottom of the sidebar: its header over its own scrolling rows. Hidden parts (the
/// rows while it is collapsed) are out of the accessibility tree, and its empty space drags the window.
final class AgentsPanelView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agents")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityChildren() -> [Any]? {
        super.accessibilityChildren()?.filter { !(($0 as? NSView)?.isHiddenOrHasHiddenAncestor ?? false) }
    }

    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

/// Cute, contextual empty state displayed inside the fixed-height Agents panel whenever no rows match
/// the active view: a sleepy Clotho loom-bot with floating `z z Z` when all is quiet, or a happy
/// twinkling bot with a live background summary when agents are humming along under `Needs you`.
final class AgentsEmptyStateView: NSView {
    enum Mood: Equatable {
        case snoozing
        case humming(working: Int, done: Int)
    }

    let mascot = AgentsEmptyMascotView()
    let titleLabel = PassthroughLabel(labelWithString: "Nothing needs you")
    let subtitleLabel = PassthroughLabel(labelWithString: "All quiet on the loom · agents are snoozing")
    private let stack = NSStackView()
    private var mascotWidth: NSLayoutConstraint!
    private var mascotHeight: NSLayoutConstraint!
    private var centerYConstraint: NSLayoutConstraint!
    private var isActive = false
    private(set) var mood: Mood = .snoozing

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        toolTip = "Agents that need you, finish or are working show here"

        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.init(200), for: .vertical)

        subtitleLabel.alignment = .center
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.init(200), for: .vertical)

        mascot.translatesAutoresizingMaskIntoConstraints = false
        mascotWidth = mascot.widthAnchor.constraint(equalToConstant: s(56))
        mascotHeight = mascot.heightAnchor.constraint(equalToConstant: s(44))
        mascotWidth.priority = NSLayoutConstraint.Priority(400)
        mascotHeight.priority = NSLayoutConstraint.Priority(400)

        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = s(4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentCompressionResistancePriority(.init(200), for: .vertical)
        for child in [mascot, titleLabel, subtitleLabel] as [NSView] {
            stack.addArrangedSubview(child)
        }
        stack.setCustomSpacing(s(6), after: mascot)
        addSubview(stack)

        // Keep every constraint below SidebarView's panel height priorities (450..480) and the window's
        // (500) so the empty state never pushes the panel open when collapsed or in a short window.
        centerYConstraint = stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -s(4))
        let lead = stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: s(14))
        let trail = stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -s(14))
        for c in [centerYConstraint!, lead, trail] {
            c.priority = NSLayoutConstraint.Priority(400)
        }

        NSLayoutConstraint.activate([
            mascotWidth, mascotHeight,
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerYConstraint, lead, trail,
        ])

        applyScale()
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(working: Int, done: Int) {
        let newMood: Mood = (working > 0 || done > 0) ? .humming(working: working, done: done) : .snoozing
        mood = newMood
        titleLabel.stringValue = "Nothing needs you"
        switch newMood {
        case .snoozing:
            subtitleLabel.stringValue = "All quiet on the loom · agents are snoozing"
        case .humming(let w, let d):
            if w > 0 && d > 0 {
                subtitleLabel.stringValue = "\(w) working quietly · \(d) done"
            } else if w > 0 {
                subtitleLabel.stringValue = "\(w) \(w == 1 ? "agent" : "agents") humming along"
            } else {
                subtitleLabel.stringValue = "All caught up · \(d) finished"
            }
        }
        mascot.setMood(isHumming: working > 0 || done > 0)
        applyColors()
    }

    func setActive(_ active: Bool) {
        isActive = active
        mascot.setAnimating(active)
    }

    func applyScale() {
        mascotWidth.constant = s(56)
        mascotHeight.constant = s(44)
        titleLabel.font = NSFont.systemFont(ofSize: s(12), weight: .medium)
        subtitleLabel.font = NSFont.systemFont(ofSize: s(10.5), weight: .regular)
        stack.spacing = s(3)
        stack.setCustomSpacing(s(6), after: mascot)
        centerYConstraint.constant = -s(4)
        mascot.invalidateIntrinsicContentSize()
        mascot.needsLayout = true
    }

    private func applyColors() {
        withAppearance {
            titleLabel.textColor = Theme.secondaryText
            subtitleLabel.textColor = Theme.dimText
        }
        mascot.refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        // When the panel is dragged very tight, gracefully hide the subtitle so nothing clips.
        let compact = bounds.height < s(96)
        if subtitleLabel.isHidden != compact {
            subtitleLabel.isHidden = compact
        }
        mascot.isHidden = bounds.height < s(56)
    }

    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

/// Custom vector Clotho loom-bot illustration rendered with crisp `CAShapeLayer`s:
/// - Snoozing mood: peaceful curved sleeping eyes, blush cheeks, soft floating `z z Z` bubbles.
/// - Humming mood: happy smiling eyes, mint-lit antenna, gently twinkling 4-point sparkles.
/// Respects Reduce Motion and pauses animations automatically when hidden or off-window.
final class AgentsEmptyMascotView: NSView {
    private let haloLayer = CAShapeLayer()
    private let shadowLayer = CAShapeLayer()
    private let botGroup = CALayer()
    private let antennaStem = CAShapeLayer()
    private let antennaTip = CAShapeLayer()
    private let leftEar = CAShapeLayer()
    private let rightEar = CAShapeLayer()
    private let headLayer = CAShapeLayer()
    private let leftEye = CAShapeLayer()
    private let rightEye = CAShapeLayer()
    private let smileLayer = CAShapeLayer()
    private let leftBlush = CAShapeLayer()
    private let rightBlush = CAShapeLayer()
    private let sleepZs: [CATextLayer] = [CATextLayer(), CATextLayer(), CATextLayer()]
    private let sparkles: [CAShapeLayer] = [CAShapeLayer(), CAShapeLayer(), CAShapeLayer()]

    private var isHumming = false
    private var wantsAnimation = false
    private var motionObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        guard let root = layer else { return }

        root.addSublayer(haloLayer)
        root.addSublayer(shadowLayer)
        root.addSublayer(botGroup)

        for sub in [antennaStem, leftEar, rightEar, headLayer, antennaTip, leftBlush, rightBlush, leftEye, rightEye, smileLayer] {
            botGroup.addSublayer(sub)
        }

        let zStrings = ["z", "z", "Z"]
        for (idx, z) in sleepZs.enumerated() {
            z.string = zStrings[idx]
            z.alignmentMode = .center
            z.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
            root.addSublayer(z)
        }
        for sp in sparkles {
            root.addSublayer(sp)
        }

        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncAnimations() }
        }
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(motionObserver) }
    }

    func setMood(isHumming: Bool) {
        guard self.isHumming != isHumming else { return }
        self.isHumming = isHumming
        needsLayout = true
        refreshColors()
        syncAnimations()
    }

    func setAnimating(_ on: Bool) {
        wantsAnimation = on
        syncAnimations()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        for z in sleepZs { z.contentsScale = scale }
        syncAnimations()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        guard w > 4, h > 4 else { return }
        let unit = min(w / 56.0, h / 44.0)
        let cx = w * 0.5
        let cy = h * 0.48

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        botGroup.frame = bounds

        // Soft ambient glow behind the bot
        let haloR = 17.5 * unit
        haloLayer.path = CGPath(ellipseIn: CGRect(x: cx - haloR, y: cy - haloR * 0.85, width: haloR * 2, height: haloR * 1.75), transform: nil)

        // Subtle hovering shadow underneath
        let shW = 20.0 * unit, shH = 3.6 * unit
        shadowLayer.path = CGPath(ellipseIn: CGRect(x: cx - shW / 2, y: cy - 15.5 * unit, width: shW, height: shH), transform: nil)

        // Rounded squircle bot head
        let headW = 27.0 * unit, headH = 20.0 * unit
        let headRect = CGRect(x: cx - headW / 2, y: cy - headH / 2, width: headW, height: headH)
        headLayer.path = CGPath(roundedRect: headRect, cornerWidth: 8.2 * unit, cornerHeight: 8.2 * unit, transform: nil)
        headLayer.lineWidth = max(1.0, 1.25 * unit)

        // Cute little ear nubs
        let earW = 3.2 * unit, earH = 6.2 * unit
        leftEar.path = CGPath(roundedRect: CGRect(x: headRect.minX - earW * 0.75, y: cy - earH / 2, width: earW, height: earH), cornerWidth: 1.5 * unit, cornerHeight: 1.5 * unit, transform: nil)
        rightEar.path = CGPath(roundedRect: CGRect(x: headRect.maxX - earW * 0.25, y: cy - earH / 2, width: earW, height: earH), cornerWidth: 1.5 * unit, cornerHeight: 1.5 * unit, transform: nil)

        // Antenna stem + glowing orb tip
        let stem = CGMutablePath()
        stem.move(to: CGPoint(x: cx, y: headRect.maxY))
        stem.addLine(to: CGPoint(x: cx, y: headRect.maxY + 4.4 * unit))
        antennaStem.path = stem
        antennaStem.lineWidth = max(1.0, 1.3 * unit)
        antennaStem.lineCap = .round

        let tipR = 2.4 * unit
        antennaTip.path = CGPath(ellipseIn: CGRect(x: cx - tipR, y: headRect.maxY + 4.2 * unit - tipR * 0.2, width: tipR * 2, height: tipR * 2), transform: nil)

        // Rosy blush cheeks
        let blushW = 4.0 * unit, blushH = 2.4 * unit
        let blushY = cy - 2.6 * unit
        leftBlush.path = CGPath(ellipseIn: CGRect(x: cx - 9.4 * unit, y: blushY - blushH / 2, width: blushW, height: blushH), transform: nil)
        rightBlush.path = CGPath(ellipseIn: CGRect(x: cx + 5.4 * unit, y: blushY - blushH / 2, width: blushW, height: blushH), transform: nil)

        // Eyes: happy upward arcs (`◠ ◠`) when humming, sleepy downward arcs (`◡ ◡`) when snoozing
        let eyeY = cy + 1.2 * unit
        let eyeW = 4.4 * unit
        let eyeCurve = (isHumming ? 2.6 : -2.4) * unit
        func eyePath(centerX: CGFloat) -> CGPath {
            let p = CGMutablePath()
            p.move(to: CGPoint(x: centerX - eyeW / 2, y: eyeY))
            p.addQuadCurve(to: CGPoint(x: centerX + eyeW / 2, y: eyeY), control: CGPoint(x: centerX, y: eyeY + eyeCurve))
            return p
        }
        leftEye.path = eyePath(centerX: cx - 5.2 * unit)
        rightEye.path = eyePath(centerX: cx + 5.2 * unit)
        for eye in [leftEye, rightEye] {
            eye.fillColor = nil
            eye.lineWidth = max(1.1, 1.45 * unit)
            eye.lineCap = .round
        }

        // Tiny cozy smile
        let sm = CGMutablePath()
        let smY = cy - 3.0 * unit
        let smHalf = (isHumming ? 2.6 : 1.8) * unit
        sm.move(to: CGPoint(x: cx - smHalf, y: smY))
        sm.addQuadCurve(to: CGPoint(x: cx + smHalf, y: smY), control: CGPoint(x: cx, y: smY - (isHumming ? 2.3 : 1.3) * unit))
        smileLayer.path = sm
        smileLayer.fillColor = nil
        smileLayer.lineWidth = max(1.0, 1.25 * unit)
        smileLayer.lineCap = .round

        // Floating `z z Z` positions (snoozing)
        let zSpecs: [(dx: CGFloat, dy: CGFloat, fontSize: CGFloat)] = [
            (15.5, 6.5, 7.5),
            (19.5, 11.5, 9.0),
            (23.5, 16.5, 10.5),
        ]
        for (idx, z) in sleepZs.enumerated() {
            let sp = zSpecs[idx]
            let sz = max(7.0, sp.fontSize * unit)
            z.font = NSFont.systemFont(ofSize: sz, weight: .semibold)
            z.fontSize = sz
            z.frame = CGRect(x: cx + sp.dx * unit - sz * 0.6, y: cy + sp.dy * unit - sz * 0.6, width: sz * 1.2, height: sz * 1.2)
            z.isHidden = isHumming
        }

        // Four-point star sparkles (humming)
        let spSpecs: [(dx: CGFloat, dy: CGFloat, r: CGFloat)] = [
            (-18.5, 9.5, 3.6),
            (18.5, 11.0, 4.2),
            (15.5, -6.0, 2.8),
        ]
        for (idx, spLayer) in sparkles.enumerated() {
            let sp = spSpecs[idx]
            let sx = cx + sp.dx * unit, sy = cy + sp.dy * unit
            let r = sp.r * unit, inner = r * 0.28
            let p = CGMutablePath()
            p.move(to: CGPoint(x: sx, y: sy + r))
            p.addQuadCurve(to: CGPoint(x: sx + r, y: sy), control: CGPoint(x: sx + inner, y: sy + inner))
            p.addQuadCurve(to: CGPoint(x: sx, y: sy - r), control: CGPoint(x: sx + inner, y: sy - inner))
            p.addQuadCurve(to: CGPoint(x: sx - r, y: sy), control: CGPoint(x: sx - inner, y: sy - inner))
            p.addQuadCurve(to: CGPoint(x: sx, y: sy + r), control: CGPoint(x: sx - inner, y: sy + inner))
            p.closeSubpath()
            spLayer.path = p
            spLayer.isHidden = !isHumming
        }

        CATransaction.commit()
    }

    func refreshColors() {
        withAppearance {
            let dark = effectiveAppearance.isDark
            let accentTint: NSColor = isHumming ? Theme.success : Theme.accent
            let haloAlpha: CGFloat = dark ? (isHumming ? 0.14 : 0.11) : (isHumming ? 0.12 : 0.09)
            haloLayer.fillColor = accentTint.withAlphaComponent(haloAlpha).cgColor
            shadowLayer.fillColor = (dark ? NSColor.black.withAlphaComponent(0.32) : NSColor.black.withAlphaComponent(0.08)).cgColor

            let headFill = dark
                ? Theme.sidebar.blended(withFraction: 0.14, of: .white) ?? Theme.pill
                : NSColor.white.blended(withFraction: 0.04, of: accentTint) ?? .white
            headLayer.fillColor = headFill.cgColor
            headLayer.strokeColor = accentTint.withAlphaComponent(dark ? 0.45 : 0.38).cgColor

            let earColor = accentTint.withAlphaComponent(dark ? 0.36 : 0.30).cgColor
            leftEar.fillColor = earColor
            rightEar.fillColor = earColor

            antennaStem.strokeColor = Theme.dimText.withAlphaComponent(0.65).cgColor
            antennaTip.fillColor = (isHumming ? Theme.success : Theme.accent.withAlphaComponent(0.75)).cgColor

            let faceStroke = (dark ? Theme.foreground.withAlphaComponent(0.86) : Theme.foreground.withAlphaComponent(0.78)).cgColor
            leftEye.strokeColor = faceStroke
            rightEye.strokeColor = faceStroke
            smileLayer.strokeColor = faceStroke

            let blush = NSColor.systemPink.withAlphaComponent(dark ? 0.32 : 0.24).cgColor
            leftBlush.fillColor = blush
            rightBlush.fillColor = blush

            let zColor = Theme.accent.withAlphaComponent(dark ? 0.72 : 0.65).cgColor
            for (idx, z) in sleepZs.enumerated() {
                z.foregroundColor = zColor
                z.opacity = Float(0.85 - Double(idx) * 0.16)
            }

            let sparkleColors: [NSColor] = [Theme.success, Theme.caution, Theme.accent]
            for (idx, sp) in sparkles.enumerated() {
                sp.fillColor = sparkleColors[idx % sparkleColors.count].withAlphaComponent(dark ? 0.85 : 0.75).cgColor
            }
        }
    }

    private func syncAnimations() {
        let shouldAnimate = wantsAnimation && window != nil && !isHidden && !AgentMarkView.reducesMotion()
            && NSClassFromString("XCTestCase") == nil

        botGroup.removeAnimation(forKey: "clothoBotFloat")
        haloLayer.removeAnimation(forKey: "clothoHaloBreath")
        for z in sleepZs { z.removeAnimation(forKey: "clothoSleepZ") }
        for sp in sparkles { sp.removeAnimation(forKey: "clothoSparkle") }

        guard shouldAnimate else { return }

        // Gentle vertical breathing hover for the bot
        let bob = CABasicAnimation(keyPath: "transform.translation.y")
        bob.fromValue = -1.2
        bob.toValue = 1.6
        bob.duration = isHumming ? 2.2 : 3.0
        bob.autoreverses = true
        bob.repeatCount = .infinity
        bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        botGroup.add(bob, forKey: "clothoBotFloat")

        // Subtle ambient halo breath
        let halo = CABasicAnimation(keyPath: "opacity")
        halo.fromValue = 0.65
        halo.toValue = 1.0
        halo.duration = isHumming ? 2.2 : 3.0
        halo.autoreverses = true
        halo.repeatCount = .infinity
        halo.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        haloLayer.add(halo, forKey: "clothoHaloBreath")

        if isHumming {
            // Twinkling sparkles
            for (idx, sp) in sparkles.enumerated() {
                let twinkle = CAKeyframeAnimation(keyPath: "opacity")
                twinkle.values = [0.25, 1.0, 0.25]
                twinkle.keyTimes = [0.0, 0.5, 1.0]
                twinkle.duration = 2.4
                twinkle.beginTime = CACurrentMediaTime() + Double(idx) * 0.7
                twinkle.repeatCount = .infinity
                twinkle.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                sp.add(twinkle, forKey: "clothoSparkle")
            }
        } else {
            // Soft staggered drifting `z z Z`
            for (idx, z) in sleepZs.enumerated() {
                let driftY = CABasicAnimation(keyPath: "transform.translation.y")
                driftY.fromValue = -2.0
                driftY.toValue = 4.5
                let driftX = CABasicAnimation(keyPath: "transform.translation.x")
                driftX.fromValue = -1.0
                driftX.toValue = 2.2
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [0.0, 0.85, 0.65, 0.0]
                fade.keyTimes = [0.0, 0.25, 0.72, 1.0]
                let group = CAAnimationGroup()
                group.animations = [driftY, driftX, fade]
                group.duration = 3.2
                group.beginTime = CACurrentMediaTime() + Double(idx) * 0.95
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                z.add(group, forKey: "clothoSleepZ")
            }
        }
    }
}

/// One clickable segment inside `AgentsPanelHeader`'s filter bar (`All 4`, `● 1`, `● 1`, `◌ 2`).
final class AgentFilterSegment: NSView, HoverRefreshing {
    let filter: SidebarView.AgentFilter
    var onSelect: (() -> Void)?
    var isActive = false { didSet { if isActive != oldValue { applyColors() } } }
    private(set) var hasUrgentItems = false
    private(set) var isHovering = false { didSet { if isHovering != oldValue { applyColors() } } }

    let label = NSTextField(labelWithString: "")
    private let dot = NSView()
    private let spinner: AgentMarkView?
    private let stack = NSStackView()
    private var dotConstraints: [NSLayoutConstraint] = []
    private var spinnerConstraints: [NSLayoutConstraint] = []

    init(filter: SidebarView.AgentFilter) {
        self.filter = filter
        self.spinner = filter == .working ? AgentMarkView(.working, side: s(7)) : nil
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = s(4.5)

        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        dot.wantsLayer = true
        dot.isHidden = !(filter == .needsYou || filter == .done)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = s(3)
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let spinner {
            spinner.setAccessibilityElement(false)
            stack.addArrangedSubview(spinner)
        } else if filter == .needsYou || filter == .done {
            stack.addArrangedSubview(dot)
        }
        stack.addArrangedSubview(label)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: s(3)),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: s(-3)),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        if filter == .needsYou {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(motionChanged),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        }
        applyScale()
        applyColors()
    }

    @objc private func motionChanged() { updateUrgentPulse() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateUrgentPulse()
    }

    override var isHidden: Bool {
        didSet { if isHidden != oldValue { updateUrgentPulse() } }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, tooltip: String, active: Bool, urgent: Bool = false) {
        if label.stringValue != text { label.stringValue = text }
        toolTip = tooltip
        setAccessibilityLabel(tooltip)
        isActive = active
        hasUrgentItems = urgent
        applyColors()
    }

    func applyScale() {
        layer?.cornerRadius = s(4.5)
        stack.spacing = s(3)
        label.font = NSFont.monospacedDigitSystemFont(ofSize: s(10), weight: isActive ? .semibold : .medium)
        NSLayoutConstraint.deactivate(dotConstraints + spinnerConstraints)
        let dotSide = s(5.5)
        dot.layer?.cornerRadius = dotSide / 2
        dotConstraints = [
            dot.widthAnchor.constraint(equalToConstant: dotSide),
            dot.heightAnchor.constraint(equalToConstant: dotSide),
        ]
        if let spinner {
            let spinSide = s(7)
            spinnerConstraints = [
                spinner.widthAnchor.constraint(equalToConstant: spinSide),
                spinner.heightAnchor.constraint(equalToConstant: spinSide),
            ]
        }
        NSLayoutConstraint.activate(dotConstraints + spinnerConstraints)
    }

    func applyColors() {
        let isUrgent = filter == .needsYou && hasUrgentItems
        label.font = NSFont.monospacedDigitSystemFont(ofSize: s(10), weight: (isActive || isUrgent) ? .semibold : .medium)
        if isUrgent {
            label.textColor = isActive ? Theme.foreground : Theme.caution
        } else {
            label.textColor = isActive ? Theme.foreground : (isHovering ? Theme.secondaryText : Theme.dimText)
        }
        withAppearance {
            let dark = effectiveAppearance.isDark
            if filter == .needsYou {
                dot.layer?.backgroundColor = (hasUrgentItems ? Theme.caution : Theme.caution.withAlphaComponent(isActive ? 0.85 : 0.45)).cgColor
            } else if filter == .done {
                dot.layer?.backgroundColor = Theme.success.cgColor
            }
            if isUrgent {
                let bgAlpha: CGFloat = isActive ? (dark ? 0.28 : 0.24) : (isHovering ? (dark ? 0.22 : 0.18) : (dark ? 0.16 : 0.14))
                layer?.backgroundColor = Theme.caution.withAlphaComponent(bgAlpha).cgColor
                layer?.borderWidth = 1
                layer?.borderColor = Theme.caution.withAlphaComponent(isActive ? 0.85 : 0.55).cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
                if isActive {
                    let bg = dark ? Theme.hover : Theme.raised
                    layer?.backgroundColor = bg.cgColor
                } else if isHovering {
                    layer?.backgroundColor = Theme.hover.withAlphaComponent(0.45).cgColor
                } else {
                    layer?.backgroundColor = NSColor.clear.cgColor
                }
            }
        }
        updateUrgentPulse()
    }

    private static let pulseKey = "needsYouPulse"

    private func updateUrgentPulse() {
        guard filter == .needsYou, let layer else { return }
        let shouldPulse = hasUrgentItems && !isHidden && window != nil && !AgentMarkView.reducesMotion()
        let pulsing = layer.animation(forKey: Self.pulseKey) != nil
        guard shouldPulse != pulsing else { return }
        guard shouldPulse else {
            layer.removeAnimation(forKey: Self.pulseKey)
            return
        }
        withAppearance {
            let low = Theme.caution.withAlphaComponent(isActive ? 0.65 : 0.35).cgColor
            let high = Theme.caution.withAlphaComponent(1.0).cgColor
            let anim = CABasicAnimation(keyPath: "borderColor")
            anim.fromValue = low
            anim.toValue = high
            anim.duration = 1.1
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            anim.isRemovedOnCompletion = false
            layer.add(anim, forKey: Self.pulseKey)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        refreshHover()
    }

    func refreshHover() { isHovering = Pointer.isOver(self) }
    override func mouseEntered(with event: NSEvent) { refreshHover() }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onSelect?()
    }

    override func isAccessibilitySelected() -> Bool { isActive }
    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }
}

/// The Agents panel's header: when open with agents, shows the collapse chevron alongside a sleek segmented
/// filter bar (`All` / `Needs you` / `Done` / `Working`); when collapsed or empty, shows "AGENTS" with the
/// amber Needs-you chip and total count. Right-click has the notification switches.
final class AgentsPanelHeader: NSView {
    static var height: CGFloat { s(28) }
    /// Where the collapsed/empty title starts and the count ends, at 100%.
    static let titleInset: CGFloat = 27
    static let trailingInset: CGFloat = 12

    var onToggle: (() -> Void)?
    var onSelectFilter: ((SidebarView.AgentFilter) -> Void)?
    var contextMenu: (() -> NSMenu?)?
    private(set) var chevron = DisclosureChevron(expanded: true)
    let title = NSTextField(labelWithString: "AGENTS")
    /// The panel's total, dim; hidden at 0.
    let count = NSTextField(labelWithString: "")
    /// How many need the user, in amber; hidden at 0.
    private(set) var needsYouChip = AgentChip(AgentMarkCount(mark: .needsYou, count: 1))
    private(set) var counts = (needsYou: 0, done: 0, working: 0)
    private(set) var isCollapsed = false
    private(set) var selectedFilter: SidebarView.AgentFilter = .all
    /// Segmented filter tabs shown when the panel is open and has agents.
    private(set) var filterTrack = NSView()
    private(set) var filterSegments: [SidebarView.AgentFilter: AgentFilterSegment] = [:]
    private let filterStack = NSStackView()
    /// A line along the top, where the divider's is when it drags (the panel collapsed or empty).
    var showsTopLine = false { didSet { topLine.isHidden = !showsTopLine } }
    /// The keyboard's cursor ring (the sidebar has the keyboard and the cursor is on the header), drawn as a
    /// row's: 1.5 pt of the accent at 0.8, inset as the rows are in their column.
    var showsCursor = false {
        didSet {
            guard showsCursor != oldValue else { return }
            cursorRing.isHidden = !showsCursor
            applyCursorRing()
        }
    }
    /// The cursor ring (tests). Clicks go through it to the header.
    let cursorRing: NSView = {
        final class Ring: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
        return Ring()
    }()
    private let topLine = NSView()
    private let trailing = NSStackView()
    private var scaled: [(NSLayoutConstraint, CGFloat)] = []
    private var chevronConstraints: [NSLayoutConstraint] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.textColor = Theme.dimText
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.textColor = Theme.dimText
        count.isHidden = true
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        needsYouChip.isHidden = true
        trailing.orientation = .horizontal
        trailing.alignment = .centerY
        trailing.addArrangedSubview(needsYouChip)
        trailing.addArrangedSubview(count)

        filterTrack.wantsLayer = true
        filterTrack.layer?.cornerRadius = s(6.5)
        filterTrack.layer?.borderWidth = 1
        filterTrack.isHidden = true
        filterStack.orientation = .horizontal
        filterStack.alignment = .centerY
        filterStack.distribution = .fillEqually
        filterStack.translatesAutoresizingMaskIntoConstraints = false
        filterTrack.addSubview(filterStack)
        for filter in SidebarView.AgentFilter.allCases {
            let seg = AgentFilterSegment(filter: filter)
            seg.onSelect = { [weak self] in self?.onSelectFilter?(filter) }
            filterSegments[filter] = seg
            filterStack.addArrangedSubview(seg)
            let h = seg.heightAnchor.constraint(equalTo: filterStack.heightAnchor, constant: -4)
            h.priority = NSLayoutConstraint.Priority(999)
            h.isActive = true
        }
        NSLayoutConstraint.activate([
            filterStack.topAnchor.constraint(equalTo: filterTrack.topAnchor),
            filterStack.bottomAnchor.constraint(equalTo: filterTrack.bottomAnchor),
            filterStack.leadingAnchor.constraint(equalTo: filterTrack.leadingAnchor),
            filterStack.trailingAnchor.constraint(equalTo: filterTrack.trailingAnchor),
        ])

        topLine.wantsLayer = true
        topLine.isHidden = true
        cursorRing.wantsLayer = true
        cursorRing.isHidden = true
        addSubview(cursorRing)
        for view in [topLine, title, trailing, filterTrack] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        scaled = [
            (title.leadingAnchor.constraint(equalTo: leadingAnchor), Self.titleInset),
            (trailing.trailingAnchor.constraint(equalTo: trailingAnchor), -Self.trailingInset),
            (title.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor), -6),
            (filterTrack.leadingAnchor.constraint(equalTo: leadingAnchor), 26),
            (filterTrack.trailingAnchor.constraint(equalTo: trailingAnchor), -10),
            (filterTrack.heightAnchor.constraint(equalToConstant: 0), 22),
        ]
        NSLayoutConstraint.activate(scaled.map(\.0) + [
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            filterTrack.centerYAnchor.constraint(equalTo: centerYAnchor),
            topLine.topAnchor.constraint(equalTo: topAnchor),
            topLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            topLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            topLine.heightAnchor.constraint(equalToConstant: 1),
        ])
        applyTrackAppearance()
        applyScale()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The counts of the panel's sections, whether it is collapsed, and the active filter tab.
    func configure(needsYou: Int, done: Int, working: Int, collapsed: Bool, selectedFilter: SidebarView.AgentFilter = .all) {
        counts = (needsYou, done, working)
        isCollapsed = collapsed
        self.selectedFilter = selectedFilter
        if chevron.isExpanded == collapsed { chevron.setExpanded(!collapsed, animated: false) }
        if needsYou > 0 { needsYouChip.value = AgentMarkCount(mark: .needsYou, count: needsYou) }
        needsYouChip.isHidden = needsYou == 0
        let total = needsYou + done + working
        count.stringValue = "\(total)"
        count.isHidden = total == 0

        let showTabs = !collapsed && (total > 0 || selectedFilter == .needsYou)
        filterTrack.isHidden = !showTabs
        title.isHidden = showTabs
        trailing.isHidden = showTabs

        filterSegments[.all]?.configure(text: "All \(total)", tooltip: "All agents (\(total))", active: selectedFilter == .all)
        filterSegments[.all]?.isHidden = false
        filterSegments[.needsYou]?.configure(text: "\(needsYou)", tooltip: "Needs you (\(needsYou))", active: selectedFilter == .needsYou, urgent: needsYou > 0)
        filterSegments[.needsYou]?.isHidden = false
        filterSegments[.done]?.configure(text: "\(done)", tooltip: "Done (\(done))", active: selectedFilter == .done)
        filterSegments[.done]?.isHidden = done == 0
        filterSegments[.working]?.configure(text: "\(working)", tooltip: "Working (\(working))", active: selectedFilter == .working)
        filterSegments[.working]?.isHidden = working == 0

        toolTip = collapsed ? "Show the Agents panel" : "Hide the Agents panel"
    }

    /// "Agents, 3 need you, 1 done, 2 working": the title and each count there is.
    static func spokenText(needsYou: Int, done: Int, working: Int) -> String {
        var parts = ["Agents"]
        if needsYou > 0 { parts.append("\(needsYou) \(needsYou == 1 ? "needs" : "need") you") }
        if done > 0 { parts.append("\(done) done") }
        if working > 0 { parts.append("\(working) working") }
        return parts.joined(separator: ", ")
    }

    private func applyTrackAppearance() {
        withAppearance {
            topLine.layer?.backgroundColor = Theme.divider.cgColor
            let trackBg = effectiveAppearance.isDark
                ? Theme.background.withAlphaComponent(0.75)
                : Theme.pill.withAlphaComponent(0.55)
            filterTrack.layer?.backgroundColor = trackBg.cgColor
            filterTrack.layer?.borderColor = Theme.divider.withAlphaComponent(0.45).cgColor
        }
    }

    /// Re-applies the app zoom: fonts, insets, and the chevron, chip and filter tabs.
    func applyScale() {
        for (constraint, points) in scaled { constraint.constant = s(points) }
        title.font = NSFont.systemFont(ofSize: s(10.5), weight: .semibold)
        count.font = NSFont.monospacedDigitSystemFont(ofSize: s(10.5), weight: .semibold)
        trailing.spacing = s(6)
        filterTrack.layer?.cornerRadius = s(6.5)
        filterStack.spacing = s(2)
        filterStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        filterSegments.values.forEach { $0.applyScale() }

        let chip = AgentChip(needsYouChip.value)
        chip.isHidden = needsYouChip.isHidden
        trailing.removeArrangedSubview(needsYouChip)
        needsYouChip.removeFromSuperview()
        trailing.insertArrangedSubview(chip, at: 0)
        needsYouChip = chip

        let expanded = chevron.isExpanded
        NSLayoutConstraint.deactivate(chevronConstraints)
        chevron.removeFromSuperview()
        chevron = DisclosureChevron(expanded: expanded)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevron)
        chevronConstraints = [
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(8.5)),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: DisclosureChevron.size),
            chevron.heightAnchor.constraint(equalToConstant: DisclosureChevron.size),
        ]
        NSLayoutConstraint.activate(chevronConstraints)
        applyCursorRing()
        needsLayout = true
    }

    /// The ring's look at this zoom and appearance.
    private func applyCursorRing() {
        withAppearance {
            cursorRing.layer?.borderWidth = showsCursor ? s(1.5) : 0
            cursorRing.layer?.borderColor = Theme.accent.withAlphaComponent(0.8).cgColor
            cursorRing.layer?.cornerRadius = s(6)
        }
    }

    override func layout() {
        super.layout()
        cursorRing.frame = bounds.insetBy(dx: s(6), dy: s(1))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTrackAppearance()
        applyCursorRing()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // The press is taken (it doesn't drag the window) and the release toggles, once: the second click of a
    // double-click doesn't flip the panel back, and a press that moves off the header does nothing.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard event.clickCount <= 1, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onToggle?()
    }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

    // One element: what it says is its label, so its parts aren't read on their own.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .disclosureTriangle }
    override func accessibilityLabel() -> String? {
        Self.spokenText(needsYou: counts.needsYou, done: counts.done, working: counts.working)
    }
    override func accessibilityValue() -> Any? { isCollapsed ? "collapsed" : "expanded" }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityPerformPress() -> Bool {
        onToggle?()
        return true
    }
}

/// The line between the Workspaces and the Agents panel. Drag it, while the panel is open with rows, to set
/// the panel's height; VoiceOver's increment and decrement step it a row at a time.
final class AgentsDivider: NSView {
    /// Where the divider's middle goes, in the sidebar, while dragging: the pointer's y less how far from the
    /// middle it was grabbed, so the divider doesn't jump to the pointer when the drag starts.
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    /// VoiceOver: the panel taller (positive) or shorter by this much.
    var onStep: ((CGFloat) -> Void)?
    /// The panel's height now, for VoiceOver.
    var heightValue: (() -> CGFloat)?
    /// Whether it drags (and draws its line): the panel is open and has rows.
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled else { return }
        Theme.divider.setFill()
        NSRect(x: 0, y: (bounds.height / 2).rounded(.down), width: bounds.width, height: 1).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .resizeUpDown) }
    }

    /// How far above the divider's middle the press was (the sidebar's points).
    private var grabOffset: CGFloat = 0

    // Taken, so a press here never moves the window.
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let sidebar = superview else { return }
        // The frame is in the sidebar's coordinates already.
        grabOffset = sidebar.convert(event.locationInWindow, from: nil).y - frame.midY
    }
    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, let sidebar = superview else { return }
        onDrag?(sidebar.convert(event.locationInWindow, from: nil).y - grabOffset)
    }
    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        onEnd?()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .splitter }
    override func accessibilityLabel() -> String? { "Agents panel height" }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityValue() -> Any? { heightValue.map { NSNumber(value: Double($0())) } }
    override func accessibilityPerformIncrement() -> Bool {
        guard isEnabled else { return false }
        onStep?(AgentRow.height)
        return true
    }
    override func accessibilityPerformDecrement() -> Bool {
        guard isEnabled else { return false }
        onStep?(-AgentRow.height)
        return true
    }
}

/// The sidebar's draggable right edge.
final class ResizeHandle: NSView {
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        guard let sidebar = superview else { return }
        // The pointer's distance from the sidebar's left edge is its new width.
        onDrag?(sidebar.convert(event.locationInWindow, from: nil).x)
    }
    override func mouseUp(with event: NSEvent) { onEnd?() }
}

/// A borderless button that runs a closure.
final class ClosureButton: NSButton {
    private var handler: (() -> Void)?

    convenience init(title: String, action handler: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        self.handler = handler
        target = self
        action = #selector(run)
    }

    @objc private func run() { handler?() }
}

/// A whisper-thin, low-contrast overlay scrollbar for the sidebar lists so scrolling never obscures
/// workspace tab counts or `+` buttons.
final class SidebarScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        drawKnob()
    }

    override func drawKnob() {
        let knob = rect(for: .knob)
        guard !knob.isEmpty else { return }
        let width: CGFloat = 3.5
        let inset = NSRect(
            x: knob.maxX - width - 2,
            y: knob.minY + 2,
            width: width,
            height: max(12, knob.height - 4)
        )
        let path = NSBezierPath(roundedRect: inset, xRadius: width / 2, yRadius: width / 2)
        let alpha: CGFloat = effectiveAppearance.isDark ? 0.28 : 0.24
        Theme.dimText.withAlphaComponent(alpha).setFill()
        path.fill()
    }
}

private final class FlippedView: NSView {
    var onLayout: (() -> Void)?
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        subviews.forEach { $0.layoutSubtreeIfNeeded() }
        onLayout?()
    }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}


/// A row of the sidebar's workspace list: the name in line with the machine's, and on the trailing edge the
/// workspace's agents chip (its most urgent agent state, and how many of its agents are in it) and a quiet
/// tab count digit when > 1, whose place the hover button takes. The name truncates before them.
class SidebarRow: ChromeItem {
    /// The agents chip; hidden while no agent in the workspace has a mark.
    let badge = AgentChip(AgentMarkCount(mark: .working, count: 1))
    /// Quiet monospaced digit when a workspace has > 1 tab (hidden at 1 tab; tooltip and accessibility always read full text).
    let tabCount = NSTextField(labelWithString: "")
    /// Leading inset of a workspace row's title inside its tree-indented frame (`treeRowInset + treeLabelInset == MachineHeader.nameInset`).
    static var treeLabelInset: CGFloat { s(10) }
    /// Where the hover button's centre sits, from the row's trailing edge.
    static var buttonInset: CGFloat { s(14) }
    /// Kept for compatibility; tab counts now always render as a quiet digit (when > 1).
    static var compactBelow: CGFloat { s(180) }

    private(set) var mark: AgentMarkCount?
    private(set) var tabs = 0
    private var nameToChip: NSLayoutConstraint!
    private var nameToCount: NSLayoutConstraint!

    static func tabsText(_ count: Int) -> String { count == 1 ? "1 tab" : "\(count) tabs" }

    /// "clotho, 1 needs you, 3 tabs".
    static func accessibilityText(name: String, mark: AgentMarkCount?, tabs: Int) -> String {
        ([name] + (mark.map { ["\($0.count) \($0.mark.label.lowercased())"] } ?? []) + [tabsText(tabs)]).joined(separator: ", ")
    }

    init(indent: CGFloat, fontSize: CGFloat, closable: Bool = true) {
        super.init(closable: closable)
        layer?.cornerRadius = s(5)
        label.font = NSFont.systemFont(ofSize: s(fontSize))
        selectionStyle = .row
        closeShowsWhenSelected = false
        badge.isHidden = true
        tabCount.font = NSFont.monospacedDigitSystemFont(ofSize: s(10.5), weight: .regular)
        tabCount.textColor = Theme.faintText
        tabCount.alignment = .right
        tabCount.setContentHuggingPriority(.required, for: .horizontal)
        tabCount.setContentCompressionResistancePriority(.required, for: .horizontal)
        tabCount.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        addSubview(tabCount)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        constraints.filter { $0.firstItem === label && $0.firstAttribute == .leading }.forEach { $0.constant = indent }
        // The name stops before the chip, or before the tab count slot when there's no chip.
        constraints.filter { $0.firstItem === label && $0.firstAttribute == .trailing }.forEach { $0.isActive = false }
        if closeButton.superview != nil {
            constraints.filter { $0.firstItem === closeButton && $0.firstAttribute == .trailing }.forEach { $0.isActive = false }
            closeButton.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -Self.buttonInset).isActive = true
        }
        nameToChip = label.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: s(-6))
        nameToCount = label.trailingAnchor.constraint(lessThanOrEqualTo: tabCount.leadingAnchor, constant: s(-6))
        NSLayoutConstraint.activate([
            tabCount.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-7)),
            tabCount.centerYAnchor.constraint(equalTo: centerYAnchor),
            // Reserve the hover button's room so hovering never shifts the chip or name.
            tabCount.widthAnchor.constraint(greaterThanOrEqualToConstant: s(14)),
            badge.trailingAnchor.constraint(equalTo: tabCount.leadingAnchor, constant: s(-5)),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameToCount,
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The workspace's mark (nil: no chip) and how many tabs it has.
    func set(mark: AgentMarkCount?, tabs: Int) {
        self.mark = mark
        self.tabs = tabs
        if let mark { badge.value = mark }
        badge.isHidden = mark == nil
        nameToChip.isActive = false
        nameToCount.isActive = false
        (mark == nil ? nameToCount : nameToChip)?.isActive = true
        tabCount.toolTip = Self.tabsText(tabs)
        tabCount.setAccessibilityLabel(Self.tabsText(tabs))
        applyTabCount()
        setAccessibilityLabel(Self.accessibilityText(name: label.stringValue, mark: mark, tabs: tabs))
        closeVisibilityChanged()
    }

    /// Selected, the tab count steps up to secondaryText for comfortable contrast on the selection fill.
    override var isSelected: Bool {
        didSet { tabCount.textColor = isSelected ? Theme.secondaryText : Theme.faintText }
    }

    /// Whether the row is narrow.
    var isCompact: Bool { bounds.width < Self.compactBelow }

    private func applyTabCount() {
        let text = tabs > 1 ? "\(tabs)" : ""
        if tabCount.stringValue != text { tabCount.stringValue = text }
        updateTabCountVisibility()
    }

    private func updateTabCountVisibility() {
        tabCount.isHidden = !closeButton.isHidden || tabs <= 1
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyTabCount()
    }

    /// The tab count gives its place to the hover button while that shows; the chip stays.
    override func closeVisibilityChanged() {
        updateTabCountVisibility()
    }
}

/// A workspace: its name, its agents chip and its quiet tab count (>1 only). Under the pointer it offers a
/// new tab (+) in the tab count's place; closing it is in its right-click menu (and ⇧⌘W), not on the row.
final class WorkspaceRow: SidebarRow {
    var onNewTab: (() -> Void)?
    /// The + that makes a tab in this workspace: the trailing button, shown on hover.
    var newTabButton: NSButton { closeButton }

    init() {
        super.init(indent: SidebarRow.treeLabelInset, fontSize: 12, closable: true)
        restingTextColor = Theme.foreground
        closeButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")?
            .withSymbolConfiguration(.init(pointSize: s(10), weight: .semibold))
        closeButton.setAccessibilityLabel("New Tab")
        closeButton.toolTip = "New Tab"
        closeButton.target = self
        closeButton.action = #selector(newTabTapped)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func newTabTapped() { onNewTab?() }

    override var hasTrailingAction: Bool { onNewTab != nil }
}

/// A strip under the tab bar for things that need the user's attention but shouldn't block anything,
/// such as an upgrade that needs clothod restarted.
final class NoticeBar: NSView {
    private var appearanceColors: (() -> Void)?

    /// While the Overview covers the window: not in the accessibility tree, as it takes no click and no
    /// keyboard there (the rule is in ChangesDiffView.swift). Not `isHidden`: that is the view's own state.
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withAppearance { appearanceColors?() }
    }

    init(message: String, detail: String?, action: String?, onAction: (() -> Void)?, onDismiss: @escaping () -> Void) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.noticeBackground.cgColor
        appearanceColors = { [weak self] in self?.layer?.backgroundColor = Theme.noticeBackground.cgColor }
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)!)
        icon.contentTintColor = Theme.caution
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = NSFont.systemFont(ofSize: s(12))
        label.textColor = Theme.foreground
        label.toolTip = detail
        var views: [NSView] = [icon, label]
        if let action, let onAction {
            let button = ClosureButton(title: action, action: onAction)
            button.bezelStyle = .rounded
            button.isBordered = true
            button.controlSize = .small
            views.append(button)
        }
        let close = ClosureButton(title: "", action: onDismiss)
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Dismiss")?
            .withSymbolConfiguration(.init(pointSize: s(9), weight: .semibold))
        close.isBordered = false
        close.contentTintColor = Theme.dimText
        views.append(close)
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = s(10)
        stack.edgeInsets = NSEdgeInsets(top: s(6), left: s(12), bottom: s(6), right: s(12))
        stack.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// A disclosure chevron: SF Symbols chevron.right, turned down when expanded (animated). It's drawn in its
/// own layer, so the rotation animates around its centre without disturbing Auto Layout.
final class DisclosureChevron: NSView {
    static var size: CGFloat { s(14) }
    private let glyph = CALayer()
    private(set) var isExpanded: Bool

    init(expanded: Bool) {
        isExpanded = expanded
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        wantsLayer = true
        let config = NSImage.SymbolConfiguration(pointSize: s(9), weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [Theme.dimText]))
        glyph.contents = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        glyph.contentsGravity = .center
        glyph.setAffineTransform(Self.transform(expanded))
        layer?.addSublayer(glyph)
        setAccessibilityRole(.disclosureTriangle)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func transform(_ expanded: Bool) -> CGAffineTransform {
        // Clockwise a quarter turn: right becomes down.
        expanded ? CGAffineTransform(rotationAngle: -.pi / 2) : .identity
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyph.bounds = bounds
        glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
        glyph.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        glyph.contentsScale = window?.backingScaleFactor ?? 2
    }

    /// Turns the chevron, then calls `done` (after the animation when animated).
    func setExpanded(_ expanded: Bool, animated: Bool, then done: (() -> Void)? = nil) {
        isExpanded = expanded
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.15 : 0)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        CATransaction.setDisableActions(!animated)
        CATransaction.setCompletionBlock { done?() }
        glyph.setAffineTransform(Self.transform(expanded))
        CATransaction.commit()
    }
}

/// A section header that opens and closes, such as the inbox's Working section: a row that highlights on
/// hover and toggles on click, with the chevron in the rows' icon column, the title in secondary text, and a
/// small count badge at the end, like Mail's and Finder's sidebars.
final class DisclosureRow: ChromeItem {
    let chevron: DisclosureChevron
    private let badge = NSTextField(labelWithString: "")
    private let pill = NSView()

    init(title: String, count: Int, expanded: Bool) {
        chevron = DisclosureChevron(expanded: expanded)
        super.init(closable: false)
        colorsOwnTitle = true
        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: s(12), weight: .medium)
        label.textColor = Theme.dimText
        badge.stringValue = "\(count)"
        badge.font = NSFont.monospacedDigitSystemFont(ofSize: s(10), weight: .medium)
        badge.textColor = Theme.faintText
        badge.alignment = .center
        pill.wantsLayer = true
        pill.layer?.backgroundColor = Theme.pill.cgColor
        pill.layer?.cornerRadius = s(7)
        pill.isHidden = count == 0
        setAccessibilityLabel("\(title), \(count) agents")
        for view in [chevron, pill, badge] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // The title follows the chevron, which sits where the agent rows show their marks.
        constraints.filter { $0.firstItem === label && $0.firstAttribute == .leading }.forEach { $0.isActive = false }
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(10)),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: DisclosureChevron.size),
            chevron.heightAnchor.constraint(equalToConstant: DisclosureChevron.size),
            label.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: s(6)),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-8)),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),
            pill.heightAnchor.constraint(equalToConstant: s(14)),
            pill.widthAnchor.constraint(greaterThanOrEqualToConstant: 20),
            badge.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: s(5)),
            badge.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: s(-5)),
            badge.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: pill.leadingAnchor, constant: s(-6)),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}


/// The sidebar's bottom bar: icon buttons for Machines (Manage Machines…), Settings, and light or dark.
/// Pinned under the lists, with a thin separator on top, in the sidebar's quiet style.
final class SidebarFooter: NSView {
    static var height: CGFloat { s(34) }
    var onMachines: (() -> Void)?
    var onSettings: (() -> Void)?
    /// Opens/toggles Overview (`⌘O`) directly from sidebar chrome.
    var onOverview: (() -> Void)?
    /// Light, Dark or Match System, chosen here.
    var onSetAppearance: ((Theme.Mode) -> Void)?

    private(set) var machinesButton: QuietButton!
    private(set) var settingsButton: QuietButton!
    /// A click switches between Light and Dark; its right-click menu also offers Match System.
    private(set) var appearanceButton: QuietButton!
    /// Visible Overview (`⌘O`) button at the trailing end of the footer. Its live Tier-1 count is a corner
    /// badge on the icon, so it takes no width of its own; clicks on the badge go to the button.
    private(set) var overviewButton: QuietButton!
    private(set) var overviewBadge: NSTextField = PassthroughLabel(labelWithString: "")
    private let separator = NSView()
    private let row = NSStackView()
    private var heightConstraint: NSLayoutConstraint!
    private var leading: NSLayoutConstraint!
    /// Every constraint with a size in it, remade at each zoom.
    private var scaled: [NSLayoutConstraint] = []

    /// The narrowest the footer lays out in without anything overlapping: the leading inset, the three
    /// buttons and their gaps, the least gap before Overview, Overview and its trailing inset. (The badge
    /// sits on Overview's corner and adds nothing.) The sidebar never gets narrower than this.
    static var minimumWidth: CGFloat { s(12) + 3 * s(24) + 2 * s(10) + s(6) + s(24) + s(10) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        separator.wantsLayer = true
        separator.layer?.backgroundColor = Theme.divider.cgColor
        machinesButton = QuietButton(symbol: "server.rack", label: "Machines", pointSize: s(12)) { [weak self] in self?.onMachines?() }
        machinesButton.toolTip = "Machines: add, edit, remove and reorder them"
        settingsButton = QuietButton(symbol: "gearshape", label: "Settings", pointSize: s(12)) { [weak self] in self?.onSettings?() }
        settingsButton.toolTip = "Settings (⌘,)"
        appearanceButton = QuietButton(symbol: "moon", label: "Appearance", pointSize: s(12)) { [weak self] in self?.toggleAppearance() }
        overviewButton = QuietButton(symbol: "square.grid.2x2", label: "Overview", pointSize: s(12)) { [weak self] in self?.onOverview?() }
        overviewButton.toolTip = "Overview (\(Shortcut.overviewKeys))"

        overviewBadge.textColor = .black
        overviewBadge.alignment = .center
        overviewBadge.wantsLayer = true
        overviewBadge.layer?.backgroundColor = Theme.caution.cgColor
        overviewBadge.layer?.masksToBounds = true
        // Never clipped: pushed against the footer's edge, a long count moves left instead.
        overviewBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        overviewBadge.isHidden = true

        row.orientation = .horizontal
        row.alignment = .centerY
        for button in [machinesButton!, settingsButton!, appearanceButton!] { row.addArrangedSubview(button) }
        // The badge last, so it draws over the button it sits on.
        for view in [separator, row, overviewButton!, overviewBadge] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        leading = row.leadingAnchor.constraint(equalTo: leadingAnchor)
        NSLayoutConstraint.activate([
            heightConstraint, leading,
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            row.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 0.5),
            overviewButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 0.5),
        ])
        applyScale()
    }

    func setUrgentCount(_ count: Int) {
        overviewBadge.isHidden = count <= 0
        if count > 0 {
            overviewBadge.stringValue = " \(count) "
            overviewButton.toolTip = "Overview (\(Shortcut.overviewKeys)) — \(count) need\(count == 1 ? "s" : "") you"
            overviewButton.setAccessibilityLabel("Overview, \(count) needs you")
        } else {
            overviewBadge.stringValue = ""
            overviewButton.toolTip = "Overview (\(Shortcut.overviewKeys))"
            overviewButton.setAccessibilityLabel("Overview")
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        withAppearance {
            separator.layer?.backgroundColor = Theme.divider.cgColor
            overviewBadge.layer?.backgroundColor = Theme.caution.cgColor
        }
        updateAppearanceButton()
    }

    /// Whether the window shows dark now (whatever chose it).
    private var showsDark: Bool { effectiveAppearance.isDark }

    private func toggleAppearance() { onSetAppearance?(showsDark ? .light : .dark) }

    /// The toggle's icon shows what's in effect (a half circle while it follows the system); its tooltip
    /// and right-click menu say what it does.
    func updateAppearanceButton() {
        let mode = Theme.Mode.current
        let symbol = mode == .system ? "circle.lefthalf.filled" : (mode == .dark ? "moon" : "sun.max")
        appearanceButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Appearance")?
            .withSymbolConfiguration(.init(pointSize: s(12), weight: .medium))
        let target = showsDark ? "Light" : "Dark"
        appearanceButton.toolTip = mode == .system
            ? "Switch to \(target) (now matching the system)"
            : "Switch to \(target) (right-click to match the system)"
        appearanceButton.setAccessibilityValue(mode.title)
        let menu = NSMenu()
        for each in Theme.Mode.allCases {
            let item = menu.addItem(withTitle: each.title, action: #selector(chooseAppearance(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = each.rawValue
            item.state = each == mode ? .on : .off
        }
        appearanceButton.menu = menu
    }

    @objc private func chooseAppearance(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = Theme.Mode(rawValue: raw) else { return }
        onSetAppearance?(mode)
    }

    /// Re-applies the app zoom (the footer is built once).
    func applyScale() {
        heightConstraint.constant = Self.height
        leading.constant = s(12)
        row.spacing = s(10)
        for (button, symbol) in [(machinesButton!, "server.rack"), (settingsButton!, "gearshape"), (overviewButton!, "square.grid.2x2")] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: button.accessibilityLabel())?
                .withSymbolConfiguration(.init(pointSize: s(12), weight: .medium))
        }
        overviewBadge.font = NSFont.monospacedDigitSystemFont(ofSize: s(9.5), weight: .bold)
        overviewBadge.layer?.cornerRadius = s(6.5)
        NSLayoutConstraint.deactivate(scaled)
        scaled = [machinesButton!, settingsButton!, appearanceButton!, overviewButton!].flatMap {
            [$0.widthAnchor.constraint(equalToConstant: s(24)), $0.heightAnchor.constraint(equalToConstant: s(24))]
        }
        // On Overview's top-trailing corner, high and out enough to cover only the icon's corner. A long count
        // moves left rather than past the footer's edge (the pill drawn is the label's frame, wider than its
        // alignment rect by the label's insets).
        let badgeCenter = overviewBadge.centerXAnchor.constraint(equalTo: overviewButton.trailingAnchor, constant: s(-2))
        badgeCenter.priority = .init(999)
        // Below its minimum width the footer lets the buttons meet Overview rather than log a conflict.
        let gap = row.trailingAnchor.constraint(lessThanOrEqualTo: overviewButton.leadingAnchor, constant: s(-6))
        gap.priority = .init(999)
        scaled += [
            overviewButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-10)),
            badgeCenter, gap,
            overviewBadge.centerYAnchor.constraint(equalTo: overviewButton.topAnchor, constant: s(3)),
            overviewBadge.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -s(2) - overviewBadge.alignmentRectInsets.right),
            overviewBadge.heightAnchor.constraint(equalToConstant: s(13)),
            overviewBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: s(16)),
        ]
        NSLayoutConstraint.activate(scaled)
        updateAppearanceButton()
    }
}
