import AppKit
import ClothoKit

/// Renders a `RootView`'s recursive `ViewLayout` split tree as crisp `ViewGroupView` split cells
/// separated by thin draggable dividers.
final class ViewCanvasView: NSView {
    static let dividerWidth: CGFloat = 1
    static let grabWidth: CGFloat = 7

    var onRatioChange: ((ViewSplitID, Double) -> Void)?

    private(set) var layoutTree: ViewLayout?
    private(set) var maximizedGroup: ViewGroupID?
    private(set) var groupViews: [ViewGroupID: ViewGroupView] = [:]
    private var dividers: [ViewSplitDivider] = []
    private var draggedRatios: [ViewSplitID: Double] = [:]

    override var isFlipped: Bool { true }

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

    func show(layout: ViewLayout?, groups newGroups: [ViewGroupID: ViewGroupView], maximized: ViewGroupID?) {
        layoutTree = layout
        maximizedGroup = maximized.flatMap { layout?.contains($0) == true ? $0 : nil }
        for (id, gv) in groupViews where newGroups[id] !== gv {
            gv.removeFromSuperview()
        }
        for (_, gv) in newGroups where gv.superview !== self {
            addSubview(gv)
        }
        groupViews = newGroups
        if let layout {
            draggedRatios = draggedRatios.filter { id, ratio in
                layout.ratio(of: id).map { abs($0 - ratio) > 0.0001 } ?? false
            }
        }
        needsLayout = true
    }

    func applyColors() {
        for gv in groupViews.values { gv.applyColors() }
        for d in dividers { d.needsDisplay = true }
    }

    override func layout() {
        super.layout()
        guard let layoutTree else {
            dividers.forEach { $0.removeFromSuperview() }
            dividers = []
            return
        }
        let frames: ViewLayoutFrames
        if let maximizedGroup {
            frames = ViewLayoutFrames(groups: [maximizedGroup: bounds], dividers: [])
        } else {
            frames = applyingDrags(layoutTree).frames(in: bounds, divider: Self.dividerWidth)
        }

        for (id, gv) in groupViews {
            if let rect = frames.groups[id] {
                gv.isHidden = false
                if gv.frame != rect { gv.frame = rect }
            } else {
                gv.isHidden = true
            }
        }

        while dividers.count < frames.dividers.count {
            let d = ViewSplitDivider()
            addSubview(d)
            dividers.append(d)
        }
        while dividers.count > frames.dividers.count {
            dividers.popLast()?.removeFromSuperview()
        }
        for (i, spec) in frames.dividers.enumerated() {
            let d = dividers[i]
            let half = (Self.grabWidth - Self.dividerWidth) / 2
            d.frame = spec.axis == .horizontal
                ? spec.rect.insetBy(dx: -half, dy: 0)
                : spec.rect.insetBy(dx: 0, dy: -half)
            d.axis = spec.axis
            d.onDrag = { [weak self] pointInCanvas in
                guard let self else { return }
                let raw = spec.axis == .horizontal
                    ? (pointInCanvas.x - spec.container.minX) / max(1, spec.container.width)
                    : (pointInCanvas.y - spec.container.minY) / max(1, spec.container.height)
                let ratio = min(max(raw, ViewLayout.ratioRange.lowerBound), ViewLayout.ratioRange.upperBound)
                self.draggedRatios[spec.id] = ratio
                self.needsLayout = true
                self.onRatioChange?(spec.id, ratio)
            }
        }
        window?.invalidateCursorRects(for: self)
    }

    private func applyingDrags(_ tree: ViewLayout) -> ViewLayout {
        draggedRatios.reduce(tree) { current, entry in
            current.settingRatio(entry.value, for: entry.key)
        }
    }
}

private final class ViewSplitDivider: NSView {
    var axis: Axis = .horizontal { didSet { needsDisplay = true } }
    var onDrag: ((NSPoint) -> Void)?

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: axis == .horizontal ? .resizeLeftRight : .resizeUpDown)
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.divider.setFill()
        let line: NSRect = axis == .horizontal
            ? NSRect(x: ((bounds.width - ViewCanvasView.dividerWidth) / 2).rounded(), y: 0, width: ViewCanvasView.dividerWidth, height: bounds.height)
            : NSRect(x: 0, y: ((bounds.height - ViewCanvasView.dividerWidth) / 2).rounded(), width: bounds.width, height: ViewCanvasView.dividerWidth)
        line.fill()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview else { return }
        onDrag?(superview.convert(event.locationInWindow, from: nil))
    }
}
