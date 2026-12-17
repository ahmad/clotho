import AppKit
import ClothoKit

/// Display descriptor for one View tab inside a `ViewGroupView`.
struct ViewTabDescriptor: Equatable {
    let id: ViewID
    let title: String
    let iconSymbol: String
    let machineBadge: String?
    let agentMark: AgentMark?
    let isActive: Bool
}

/// One draggable View tab pill inside `ViewGroupView`'s header strip.
final class ViewTabPill: NSView, NSDraggingSource {
    let viewID: ViewID
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onContextMenu: (() -> NSMenu?)?

    private let iconView = NSImageView()
    private var markView: AgentMarkView?
    private let titleLabel = NSTextField(labelWithString: "")
    private let machineBadge = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let stack = NSStackView()

    private var descriptor: ViewTabDescriptor
    private var isHovering = false
    private var mouseDownPoint: NSPoint?
    private var didDrag = false

    init(descriptor: ViewTabDescriptor) {
        self.viewID = descriptor.id
        self.descriptor = descriptor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = s(5)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.widthAnchor.constraint(equalToConstant: s(12)).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: s(12)).isActive = true

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        machineBadge.font = .systemFont(ofSize: s(9.5), weight: .medium)
        machineBadge.wantsLayer = true
        machineBadge.layer?.cornerRadius = s(3)
        machineBadge.setContentHuggingPriority(.required, for: .horizontal)
        machineBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close View")?
            .withSymbolConfiguration(.init(pointSize: s(8.5), weight: .semibold))
        closeButton.imagePosition = .imageOnly
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.alphaValue = 0
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.widthAnchor.constraint(equalToConstant: s(14)).isActive = true
        closeButton.heightAnchor.constraint(equalToConstant: s(14)).isActive = true

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = s(5)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: s(7), bottom: 0, right: s(5))
        stack.translatesAutoresizingMaskIntoConstraints = false
        for child in [iconView, titleLabel, machineBadge, closeButton] as [NSView] {
            stack.addArrangedSubview(child)
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: s(72)),
            widthAnchor.constraint(lessThanOrEqualToConstant: s(220)),
        ])

        update(descriptor)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ d: ViewTabDescriptor) {
        descriptor = d
        titleLabel.stringValue = d.title
        toolTip = d.machineBadge.map { "\(d.title) (\($0))" } ?? d.title

        if let mark = d.agentMark {
            iconView.isHidden = true
            if let existing = markView {
                existing.mark = mark
                existing.isHidden = false
            } else {
                let mv = AgentMarkView(mark, side: s(8))
                mv.translatesAutoresizingMaskIntoConstraints = false
                mv.setContentHuggingPriority(.required, for: .horizontal)
                stack.insertArrangedSubview(mv, at: 0)
                markView = mv
            }
        } else {
            markView?.isHidden = true
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: d.iconSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: s(10.5), weight: .medium))
        }

        if let badge = d.machineBadge, !badge.isEmpty {
            machineBadge.stringValue = " \(badge) "
            machineBadge.isHidden = false
        } else {
            machineBadge.isHidden = true
        }
        applyColors()
    }

    func applyColors() {
        withAppearance {
            let active = descriptor.isActive
            if active {
                layer?.backgroundColor = Theme.accent.withAlphaComponent(effectiveAppearance.isDark ? 0.24 : 0.16).cgColor
                layer?.borderWidth = 0.75
                layer?.borderColor = Theme.accent.withAlphaComponent(0.45).cgColor
                titleLabel.font = .systemFont(ofSize: s(11.5), weight: .semibold)
                titleLabel.textColor = Theme.foreground
                iconView.contentTintColor = Theme.accent
            } else if isHovering {
                layer?.backgroundColor = Theme.hover.cgColor
                layer?.borderWidth = 0
                titleLabel.font = .systemFont(ofSize: s(11.5), weight: .regular)
                titleLabel.textColor = Theme.foreground
                iconView.contentTintColor = Theme.secondaryText
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                titleLabel.font = .systemFont(ofSize: s(11.5), weight: .regular)
                titleLabel.textColor = Theme.secondaryText
                iconView.contentTintColor = Theme.dimText
            }
            machineBadge.textColor = Theme.dimText
            machineBadge.layer?.backgroundColor = Theme.pill.cgColor
            closeButton.contentTintColor = Theme.dimText
            closeButton.alphaValue = (isHovering || active) ? 0.85 : 0
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        applyColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        applyColors()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didDrag = false
        if !descriptor.isActive {
            onSelect?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !didDrag else { return }
        let cur = convert(event.locationInWindow, from: nil)
        guard hypot(cur.x - start.x, cur.y - start.y) >= 4 else { return }
        didDrag = true

        let payload = ViewDragPayload.view(viewID)
        let pbItem = NSPasteboardItem()
        pbItem.setString(payload.encoded, forType: ViewDrag.type)
        let dragItem = NSDraggingItem(pasteboardWriter: pbItem)
        let img = ViewDrag.snapshotImage(title: descriptor.title, symbol: descriptor.iconSymbol)
        dragItem.setDraggingFrame(NSRect(origin: NSPoint(x: cur.x - img.size.width / 2, y: cur.y - img.size.height / 2), size: img.size), contents: img)
        ViewDrag.begin(payload, sourceWindow: window)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        if !didDrag {
            onSelect?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenu?()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        ViewDrag.finish(endedAt: screenPoint, operation: operation)
    }

    @objc private func closeTapped() { onClose?() }
}

/// Draggable header bar of a `ViewGroupView`: displays View tabs, accepts tab-index drops, and lets the
/// user drag empty bar space to move or pop out the ENTIRE `ViewGroup` (all its tabs).
final class ViewGroupHeaderBar: NSView, NSDraggingSource {
    let groupID: ViewGroupID
    var onDragGroupTitle: (() -> String)?
    var onDropOnTabBar: ((ViewDragPayload, Int) -> Void)?

    let tabsScroll = NSScrollView()
    let tabsStack = NSStackView()
    let addButton = NSButton()
    let splitButton = NSButton()
    let popOutButton = NSButton()
    let bottomRule = NSBox()
    let dropLine = DropIndicator()

    private var mouseDownPoint: NSPoint?
    private var didDrag = false
    private(set) var pills: [ViewTabPill] = []

    init(groupID: ViewGroupID) {
        self.groupID = groupID
        super.init(frame: .zero)
        wantsLayer = true
        registerForDraggedTypes([ViewDrag.type])

        tabsStack.orientation = .horizontal
        tabsStack.alignment = .centerY
        tabsStack.spacing = s(3)
        tabsStack.edgeInsets = NSEdgeInsets(top: 0, left: s(6), bottom: 0, right: s(6))
        tabsStack.translatesAutoresizingMaskIntoConstraints = false

        let doc = NSView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(tabsStack)
        NSLayoutConstraint.activate([
            tabsStack.topAnchor.constraint(equalTo: doc.topAnchor),
            tabsStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            tabsStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            tabsStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        ])

        tabsScroll.documentView = doc
        tabsScroll.drawsBackground = false
        tabsScroll.hasHorizontalScroller = false
        tabsScroll.hasVerticalScroller = false
        tabsScroll.borderType = .noBorder
        tabsScroll.translatesAutoresizingMaskIntoConstraints = false

        for (btn, symbol, tip) in [
            (addButton, "plus", "New View tab in this group"),
            (splitButton, "rectangle.split.2x1", "Split View right"),
            (popOutButton, "arrow.up.forward.square", "Pop out View into new window (⌥-click for whole group)"),
        ] {
            btn.bezelStyle = .inline
            btn.isBordered = false
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: s(11), weight: .medium))
            btn.imagePosition = .imageOnly
            btn.toolTip = tip
            btn.setAccessibilityLabel(tip)
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.widthAnchor.constraint(equalToConstant: s(22)).isActive = true
            btn.heightAnchor.constraint(equalToConstant: s(22)).isActive = true
        }

        let actions = NSStackView(views: [addButton, splitButton, popOutButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = s(2)
        actions.edgeInsets = NSEdgeInsets(top: 0, left: s(4), bottom: 0, right: s(6))
        actions.translatesAutoresizingMaskIntoConstraints = false

        bottomRule.boxType = .custom
        bottomRule.borderWidth = 0
        bottomRule.translatesAutoresizingMaskIntoConstraints = false

        addSubview(tabsScroll)
        addSubview(actions)
        addSubview(bottomRule)
        addSubview(dropLine)

        let scrollTrail = tabsScroll.trailingAnchor.constraint(equalTo: actions.leadingAnchor)
        scrollTrail.priority = .init(999)
        let docHeight = doc.heightAnchor.constraint(equalTo: tabsScroll.heightAnchor)
        docHeight.priority = .init(999)
        let actionsBottom = actions.bottomAnchor.constraint(equalTo: bottomRule.topAnchor)
        actionsBottom.priority = .init(999)
        let scrollBottom = tabsScroll.bottomAnchor.constraint(equalTo: bottomRule.topAnchor)
        scrollBottom.priority = .init(999)

        NSLayoutConstraint.activate([
            tabsScroll.topAnchor.constraint(equalTo: topAnchor),
            scrollBottom,
            tabsScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollTrail,
            docHeight,
            actions.topAnchor.constraint(equalTo: topAnchor),
            actionsBottom,
            actions.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomRule.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomRule.heightAnchor.constraint(equalToConstant: 1),
        ])
        applyColors(focused: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setTabs(_ descriptors: [ViewTabDescriptor],
                 onSelect: @escaping (ViewID) -> Void,
                 onClose: @escaping (ViewID) -> Void,
                 onMenu: @escaping (ViewID) -> NSMenu?) {
        // Reuse pills when the exact ordered IDs match; otherwise rebuild cleanly.
        if pills.map(\.viewID) == descriptors.map(\.id) {
            for (pill, desc) in zip(pills, descriptors) {
                pill.update(desc)
            }
            return
        }
        for old in pills { old.removeFromSuperview() }
        pills = descriptors.map { desc in
            let pill = ViewTabPill(descriptor: desc)
            pill.heightAnchor.constraint(equalToConstant: s(22)).isActive = true
            pill.onSelect = { onSelect(desc.id) }
            pill.onClose = { onClose(desc.id) }
            pill.onContextMenu = { onMenu(desc.id) }
            tabsStack.addArrangedSubview(pill)
            return pill
        }
    }

    func applyColors(focused: Bool) {
        withAppearance {
            layer?.backgroundColor = (focused ? Theme.sidebar : Theme.background).cgColor
            bottomRule.fillColor = focused ? Theme.accent.withAlphaComponent(0.45) : Theme.divider
            for btn in [addButton, splitButton, popOutButton] {
                btn.contentTintColor = focused ? Theme.secondaryText : Theme.dimText
            }
        }
        for pill in pills { pill.applyColors() }
    }

    // Drag empty space in the header bar to drag the ENTIRE `ViewGroup`!
    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !didDrag else { return }
        let cur = convert(event.locationInWindow, from: nil)
        guard hypot(cur.x - start.x, cur.y - start.y) >= 4 else { return }
        didDrag = true

        let payload = ViewDragPayload.group(groupID)
        let pbItem = NSPasteboardItem()
        pbItem.setString(payload.encoded, forType: ViewDrag.type)
        let dragItem = NSDraggingItem(pasteboardWriter: pbItem)
        let title = onDragGroupTitle?() ?? "View Group"
        let img = ViewDrag.snapshotImage(title: title, symbol: "rectangle.stack")
        dragItem.setDraggingFrame(NSRect(origin: NSPoint(x: cur.x - img.size.width / 2, y: cur.y - img.size.height / 2), size: img.size), contents: img)
        ViewDrag.begin(payload, sourceWindow: window)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        ViewDrag.finish(endedAt: screenPoint, operation: operation)
    }

    // MARK: Tab Bar Drop Target

    private func dropIndex(at pointInWindow: NSPoint) -> (index: Int, lineX: CGFloat) {
        let local = convert(pointInWindow, from: nil)
        let rects = pills.map { convert($0.bounds, from: $0) }
        let idx = ChromeDrag.insertionIndex(at: local.x, middles: rects.map(\.midX))
        let lineX: CGFloat
        if rects.isEmpty {
            lineX = s(8)
        } else if idx == 0 {
            lineX = max(s(4), rects[0].minX - 2)
        } else if idx >= rects.count {
            lineX = rects.last!.maxX + 2
        } else {
            lineX = (rects[idx - 1].maxX + rects[idx].minX) / 2
        }
        return (idx, lineX)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard ViewDrag.payload(sender) != nil else { dropLine.hide(); return [] }
        let (_, x) = dropIndex(at: sender.draggingLocation)
        dropLine.show(NSRect(x: x - 1, y: s(4), width: 2, height: bounds.height - s(8)))
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropLine.hide() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropLine.hide()
        guard let payload = ViewDrag.payload(sender) else { return false }
        let (idx, _) = dropIndex(at: sender.draggingLocation)
        ViewDrag.markAccepted()
        onDropOnTabBar?(payload, idx)
        return true
    }
}

/// Renders one `ViewGroup` split cell: unified draggable tab/header bar + hosted View content
/// (`PaneHostView`, `FilePreviewView`, or `ChangesDiffView`) + 5-zone split/merge drop overlay.
final class ViewGroupView: NSView {
    static var headerHeight: CGFloat { s(30) }

    let groupID: ViewGroupID
    let headerBar: ViewGroupHeaderBar
    private let contentHost = NSView()
    private let dropOverlay = ViewDropOverlay()
    private var hostedContent: NSView?
    private var isFocusedGroup = false
    private var headerHeightConstraint: NSLayoutConstraint!

    var onFocusGroup: (() -> Void)?
    var onSelectView: ((ViewID) -> Void)?
    var onCloseView: ((ViewID) -> Void)?
    var onAddView: (() -> Void)?
    var onSplitRight: (() -> Void)?
    var onPopOut: ((Bool) -> Void)? // true if Option-click (whole group)
    var onViewMenu: ((ViewID) -> NSMenu?)?
    var onDropOnTabBar: ((ViewDragPayload, Int) -> Void)?
    var onDropInZone: ((ViewDragPayload, ViewDropZone) -> Void)?

    init(groupID: ViewGroupID) {
        self.groupID = groupID
        self.headerBar = ViewGroupHeaderBar(groupID: groupID)
        super.init(frame: .zero)
        wantsLayer = true
        registerForDraggedTypes([ViewDrag.type])

        headerBar.translatesAutoresizingMaskIntoConstraints = false
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        dropOverlay.translatesAutoresizingMaskIntoConstraints = false

        headerBar.addButton.target = self
        headerBar.addButton.action = #selector(addTapped)
        headerBar.splitButton.target = self
        headerBar.splitButton.action = #selector(splitTapped)
        headerBar.popOutButton.target = self
        headerBar.popOutButton.action = #selector(popOutTapped)
        headerBar.onDropOnTabBar = { [weak self] payload, idx in
            self?.onDropOnTabBar?(payload, idx)
        }

        addSubview(headerBar)
        addSubview(contentHost)
        addSubview(dropOverlay)

        headerHeightConstraint = headerBar.heightAnchor.constraint(equalToConstant: Self.headerHeight)
        headerHeightConstraint.priority = .init(999)
        let contentBottom = contentHost.bottomAnchor.constraint(equalTo: bottomAnchor)
        contentBottom.priority = .init(999)
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerHeightConstraint,
            contentHost.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            contentBottom,
            contentHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            dropOverlay.topAnchor.constraint(equalTo: contentHost.topAnchor),
            dropOverlay.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
            dropOverlay.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            dropOverlay.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(tabs: [ViewTabDescriptor], content: NSView?, focused: Bool) {
        isFocusedGroup = focused
        headerHeightConstraint.constant = Self.headerHeight
        headerBar.onDragGroupTitle = {
            tabs.count == 1 ? tabs[0].title : "\(tabs.first(where: \.isActive)?.title ?? "Views") (+\(tabs.count - 1))"
        }
        headerBar.setTabs(
            tabs,
            onSelect: { [weak self] id in self?.onSelectView?(id) },
            onClose: { [weak self] id in self?.onCloseView?(id) },
            onMenu: { [weak self] id in self?.onViewMenu?(id) }
        )
        headerBar.applyColors(focused: focused)

        if hostedContent !== content {
            hostedContent?.removeFromSuperview()
            hostedContent = content
            if let content {
                content.translatesAutoresizingMaskIntoConstraints = false
                content.isHidden = false
                contentHost.addSubview(content)
                NSLayoutConstraint.activate([
                    content.topAnchor.constraint(equalTo: contentHost.topAnchor),
                    content.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
                    content.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
                    content.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
                ])
            }
        }
    }

    func applyColors() {
        headerBar.applyColors(focused: isFocusedGroup)
    }

    override func mouseDown(with event: NSEvent) {
        onFocusGroup?()
        super.mouseDown(with: event)
    }

    @objc private func addTapped() { onAddView?() }
    @objc private func splitTapped() { onSplitRight?() }
    @objc private func popOutTapped() {
        let wholeGroup = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        onPopOut?(wholeGroup)
    }

    // MARK: 5-Zone Content Drop Target (Left / Right / Top / Bottom / Center)

    private func zone(for sender: NSDraggingInfo) -> ViewDropZone? {
        guard let payload = ViewDrag.payload(sender) else { return nil }
        // Don't split a group onto itself when it's the whole group or its only view.
        if case .group(let gid) = payload, gid == groupID { return nil }
        if case .view(let vid) = payload, headerBar.pills.count == 1, headerBar.pills[0].viewID == vid { return nil }
        let pt = contentHost.convert(sender.draggingLocation, from: nil)
        guard contentHost.bounds.contains(pt) else { return nil }
        return ViewDropZone.zone(at: pt, in: contentHost.bounds, isFlipped: false)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let z = zone(for: sender) else {
            dropOverlay.hide()
            return []
        }
        dropOverlay.show(zone: z)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropOverlay.hide()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropOverlay.hide() }
        guard let payload = ViewDrag.payload(sender), let z = zone(for: sender) else { return false }
        ViewDrag.markAccepted()
        onDropInZone?(payload, z)
        return true
    }
}
