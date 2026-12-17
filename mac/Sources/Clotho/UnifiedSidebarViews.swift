import AppKit
import ClothoKit

/// How the unified `VIEWS` section in the sidebar organizes top-level Views:
/// - `.byMachine` (default): grouped under familiar collapsible machine headers (`MacBook`, remote
///   servers, plus a `Multi-Machine` group whenever a View combines multiple machines).
/// - `.flat`: one unified flat list with subtle per-View machine icons for manual cross-machine ordering.
enum SidebarViewsGrouping: String, CaseIterable, Sendable {
    case byMachine = "by_machine"
    case flat = "flat"

    static let defaultsKey = "SidebarViewsGrouping"

    static var current: SidebarViewsGrouping {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let mode = SidebarViewsGrouping(rawValue: raw) else { return .byMachine }
            return mode
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }
}

/// Display model for one top-level Sidebar View (`RootView`) in the unified Views list.
struct UnifiedSidebarViewItem: Equatable {
    let id: RootViewID
    let title: String
    /// Balanced SF Symbol showing which machine(s) back this View (`laptopcomputer`, `server.rack`, or `square.stack.3d.up`).
    let machineSymbol: String
    let machineTooltip: String
    /// Total nested Views (tabs + splits) inside this Sidebar View (quiet digit shown when > 1).
    let viewCount: Int
    let mark: AgentMarkCount?
    let highlight: WorkspaceHighlight?
    let isSelected: Bool
    let isPoppedOutElsewhere: Bool
}

/// One machine section in the sidebar when `SidebarViewsGrouping.current == .byMachine`.
struct UnifiedSidebarMachineGroup {
    let key: MachineKey
    let title: String
    let status: (color: NSColor?, text: String?)
    let isLocal: Bool
    let isConnected: Bool
    let retryPaused: String?
    let isMultiMachineSection: Bool
    let items: [UnifiedSidebarViewItem]
}

/// Machine option shown in the `+` New View picker in the unified Views section header.
struct MachinePickerChoice: Equatable {
    let key: MachineKey
    let title: String
    let isLocal: Bool
    let isConnected: Bool
}

/// Header row for the unified `VIEWS` section at the top of the sidebar, with:
/// - a grouping toggle (`By Machine` vs `Flat List`), and
/// - a `+` button (click creates a View on the default machine; chevron lets you pick any machine).
final class UnifiedViewsSectionHeader: NSView {
    static var height: CGFloat { s(24) }

    var onCreateDefault: (() -> Void)?
    var onCreateOnMachine: ((MachineKey) -> Void)?
    var onConnectMachine: ((MachineKey) -> Void)?
    var onToggleGrouping: (() -> Void)?

    private let titleLabel = NSTextField(labelWithString: "VIEWS")
    private(set) var groupingButton: QuietButton!
    private var addButton: QuietButton!
    private var pickerButton: QuietButton!
    private var choices: [MachinePickerChoice] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        titleLabel.font = .systemFont(ofSize: s(10.5), weight: .semibold)
        titleLabel.textColor = Theme.dimText
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        groupingButton = QuietButton(symbol: "list.bullet.indent", label: "Group Views by Machine", pointSize: s(10.5)) { [weak self] in
            self?.onToggleGrouping?()
        }
        groupingButton.translatesAutoresizingMaskIntoConstraints = false

        addButton = QuietButton(symbol: "plus", label: "New View", pointSize: s(11)) { [weak self] in
            self?.onCreateDefault?()
        }
        addButton.toolTip = "New View (⌘N)"
        addButton.translatesAutoresizingMaskIntoConstraints = false

        pickerButton = QuietButton(symbol: "chevron.down", label: "New View on Machine…", pointSize: s(8.5)) { [weak self] in
            self?.showMachineMenu()
        }
        pickerButton.toolTip = "New View on specific machine…"
        pickerButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(groupingButton)
        addSubview(addButton)
        addSubview(pickerButton)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(4)),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            pickerButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -s(2)),
            pickerButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            pickerButton.widthAnchor.constraint(equalToConstant: s(16)),
            pickerButton.heightAnchor.constraint(equalToConstant: s(18)),
            addButton.trailingAnchor.constraint(equalTo: pickerButton.leadingAnchor, constant: -s(1)),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: s(18)),
            addButton.heightAnchor.constraint(equalToConstant: s(18)),
            groupingButton.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -s(3)),
            groupingButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            groupingButton.widthAnchor.constraint(equalToConstant: s(20)),
            groupingButton.heightAnchor.constraint(equalToConstant: s(18)),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(choices: [MachinePickerChoice], grouping: SidebarViewsGrouping) {
        self.choices = choices
        pickerButton.isHidden = choices.count <= 1
        let symbol = grouping == .byMachine ? "list.bullet.indent" : "list.bullet"
        groupingButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Toggle View Grouping")?
            .withSymbolConfiguration(.init(pointSize: s(10.5), weight: .medium))
        if grouping == .byMachine {
            groupingButton.toolTip = "Grouped by machine — click to switch to flat View list"
            groupingButton.setAccessibilityLabel("Grouped by machine")
        } else {
            groupingButton.toolTip = "Flat View list — click to group Views by machine"
            groupingButton.setAccessibilityLabel("Flat View list")
        }
    }

    private func showMachineMenu() {
        let menu = NSMenu()
        for choice in choices {
            let symbol = choice.isLocal ? "laptopcomputer" : "server.rack"
            let title = choice.isConnected ? "New View on \(choice.title)" : "Connect \(choice.title)…"
            let item = ClosureMenuItem(title: title) { [weak self] in
                if choice.isConnected {
                    self?.onCreateOnMachine?(choice.key)
                } else {
                    self?.onConnectMachine?(choice.key)
                }
            }
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            menu.addItem(item)
        }
        let anchor = NSPoint(x: 0, y: pickerButton.bounds.height + 2)
        menu.popUp(positioning: nil, at: anchor, in: pickerButton)
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

/// One top-level Sidebar View (`RootView`) row in the unified Views sidebar.
///
/// Supports optional leading machine icon (shown in flat/multi-machine lists, hidden under a machine header
/// so titles align cleanly on the tree rail), inline double-click rename, hover `+` to add a nested View tab,
/// aggregated agent badge, quiet View count digit, and full `ViewDrag` drag-out.
final class UnifiedViewSidebarRow: SidebarRow {
    let rootID: RootViewID
    var onNewViewTab: (() -> Void)?

    private let machineIconView = NSImageView()
    private let windowDot = NSView()
    private var labelLeadingConstraint: NSLayoutConstraint?
    private var dragStartPoint: NSPoint?
    private var didStartViewDrag = false
    private var currentSymbol = "laptopcomputer"

    init(rootID: RootViewID) {
        self.rootID = rootID
        super.init(indent: SidebarRow.treeLabelInset, fontSize: 12, closable: true)
        restingTextColor = Theme.foreground
        labelLeadingConstraint = constraints.first { $0.firstItem === label && $0.firstAttribute == .leading }

        machineIconView.imageScaling = .scaleProportionallyDown
        machineIconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(machineIconView)

        windowDot.wantsLayer = true
        windowDot.layer?.cornerRadius = s(2.5)
        windowDot.isHidden = true
        windowDot.toolTip = "Open in another window"
        windowDot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(windowDot)

        closeButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New View Tab")?
            .withSymbolConfiguration(.init(pointSize: s(10), weight: .semibold))
        closeButton.setAccessibilityLabel("New View Tab")
        closeButton.toolTip = "New View Tab inside this View"
        closeButton.target = self
        closeButton.action = #selector(newViewTapped)

        NSLayoutConstraint.activate([
            machineIconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(8)),
            machineIconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            machineIconView.widthAnchor.constraint(equalToConstant: s(13)),
            machineIconView.heightAnchor.constraint(equalToConstant: s(13)),
            windowDot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: s(3)),
            windowDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            windowDot.widthAnchor.constraint(equalToConstant: s(4)),
            windowDot.heightAnchor.constraint(equalToConstant: s(4)),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: UnifiedSidebarViewItem, showsMachineIcon: Bool = true) {
        if label.stringValue != item.title { label.stringValue = item.title }
        currentSymbol = item.machineSymbol
        machineIconView.isHidden = !showsMachineIcon
        labelLeadingConstraint?.constant = showsMachineIcon ? s(26) : SidebarRow.treeLabelInset
        if showsMachineIcon {
            let pointSize: CGFloat = item.machineSymbol == "laptopcomputer" ? s(11.5) : s(10.5)
            machineIconView.image = NSImage(systemSymbolName: item.machineSymbol, accessibilityDescription: item.machineTooltip)?
                .withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium))
            machineIconView.contentTintColor = item.isSelected ? Theme.foreground.withAlphaComponent(0.85) : Theme.dimText
        }
        highlight = item.highlight?.color
        isSelected = item.isSelected
        windowDot.isHidden = !item.isPoppedOutElsewhere
        withAppearance {
            windowDot.layer?.backgroundColor = Theme.accent.withAlphaComponent(0.75).cgColor
        }
        set(mark: item.mark, tabs: item.viewCount)
        let viewWord = item.viewCount == 1 ? "1 view" : "\(item.viewCount) views"
        toolTip = "\(item.title) · \(item.machineTooltip) · \(viewWord)"
    }

    override var hasTrailingAction: Bool { onNewViewTab != nil }

    @objc private func newViewTapped() { onNewViewTab?() }

    override func mouseDown(with event: NSEvent) {
        dragStartPoint = event.locationInWindow
        didStartViewDrag = false
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartPoint, !didStartViewDrag, !isEditing, !ViewDrag.isActive else { return }
        let cur = event.locationInWindow
        guard hypot(cur.x - start.x, cur.y - start.y) > 4 else { return }
        didStartViewDrag = true
        dragStartPoint = nil

        let payload = ViewDragPayload.root(rootID)
        let pbItem = NSPasteboardItem()
        pbItem.setString(payload.encoded, forType: ViewDrag.type)
        let dragging = NSDraggingItem(pasteboardWriter: pbItem)
        let img = ViewDrag.snapshotImage(title: label.stringValue, symbol: currentSymbol)
        let local = convert(cur, from: nil)
        dragging.setDraggingFrame(
            NSRect(origin: NSPoint(x: local.x - img.size.width / 2, y: local.y - img.size.height / 2), size: img.size),
            contents: img
        )
        ViewDrag.begin(payload, sourceWindow: window)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartPoint = nil
        didStartViewDrag = false
        super.mouseUp(with: event)
    }

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    override func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        session.animatesToStartingPositionsOnCancelOrFail = false
        alphaValue = 0.38
    }

    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        alphaValue = 1.0
        ViewDrag.finish(endedAt: screenPoint, operation: operation)
    }
}
