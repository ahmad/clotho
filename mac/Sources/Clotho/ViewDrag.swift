import AppKit
import ClothoKit

// Unified drag-and-drop engine for Views, ViewGroups, and Sidebar RootViews across all Clotho windows,
// plus drag-to-desktop pop-out into a new peer window.

enum ViewDragPayload: Equatable, Sendable {
    case view(ViewID)
    case group(ViewGroupID)
    case root(RootViewID)

    var encoded: String {
        switch self {
        case .view(let id): return "view\t\(id.uuidString)"
        case .group(let id): return "group\t\(id.uuidString)"
        case .root(let id): return "root\t\(id.uuidString)"
        }
    }

    init?(encoded: String) {
        let parts = encoded.split(separator: "\t", maxSplits: 1).map(String.init)
        guard parts.count == 2, let uuid = UUID(uuidString: parts[1]) else { return nil }
        switch parts[0] {
        case "view": self = .view(uuid)
        case "group": self = .group(uuid)
        case "root": self = .root(uuid)
        default: return nil
        }
    }
}

/// Coordinates active View drags across all peer Clotho windows.
@MainActor
enum ViewDrag {
    static let type = NSPasteboard.PasteboardType("app.clotho.view-drag")
    static let ended = Notification.Name("ClothoViewDragEnded")

    private(set) static var current: ViewDragPayload?
    private(set) static var sourceWindowNumber: Int?
    private(set) static var didDropInsideClotho = false

    static var isActive: Bool { current != nil }

    /// Invoked when a drag ends outside every Clotho window so the dragged View/Group pops out into a new window.
    static var onPopOutAtPoint: ((ViewDragPayload, NSPoint) -> Void)?

    static func begin(_ payload: ViewDragPayload, sourceWindow: NSWindow?) {
        current = payload
        sourceWindowNumber = sourceWindow?.windowNumber
        didDropInsideClotho = false
    }

    static func markAccepted() {
        didDropInsideClotho = true
    }

    static func finish(endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard let payload = current else { return }
        let accepted = didDropInsideClotho || operation != []
        current = nil
        sourceWindowNumber = nil
        didDropInsideClotho = false
        NotificationCenter.default.post(name: ended, object: nil)

        guard !accepted else { return }
        // Pop out when dropped outside all visible Clotho windows (dragging onto the desktop!).
        let insideAnyClothoWindow = NSApp.windows.contains { win in
            win.isVisible && !win.isMiniaturized && win.frame.contains(screenPoint)
                && (win is FramelessWindow || win.windowController is ClothoWindowController || win.windowController is MainWindowController)
        }
        if !insideAnyClothoWindow {
            onPopOutAtPoint?(payload, screenPoint)
        }
    }

    static func payload(_ sender: NSDraggingInfo) -> ViewDragPayload? {
        current ?? sender.draggingPasteboard.string(forType: type).flatMap(ViewDragPayload.init(encoded:))
    }

    /// Creates a crisp pill-shaped drag preview image for a View or ViewGroup.
    static func snapshotImage(title: String, symbol: String) -> NSImage {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let textAttr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let textSize = (title as NSString).size(withAttributes: textAttr)
        let w = min(220, max(90, ceil(textSize.width) + 38))
        let h: CGFloat = 28
        return NSImage(size: NSSize(width: w, height: h), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
            NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
            path.fill()
            Theme.accent.withAlphaComponent(0.85).setStroke()
            path.lineWidth = 1.25
            path.stroke()

            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) {
                let tinted = NSImage(size: img.size, flipped: false) { r in
                    img.draw(in: r)
                    Theme.accent.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: NSRect(x: 9, y: (h - img.size.height) / 2, width: img.size.width, height: img.size.height))
            }
            let drawRect = NSRect(x: 28, y: (h - textSize.height) / 2, width: w - 36, height: textSize.height)
            (title as NSString).draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor,
            ])
            return true
        }
    }
}

/// Translucent 5-zone drop preview overlay shown over a `ViewGroupView` while dragging a View.
final class ViewDropOverlay: NSView {
    private let box = NSView()
    private(set) var currentZone: ViewDropZone?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 2
        addSubview(box)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyColors() {
        withAppearance {
            box.layer?.backgroundColor = Theme.accent.withAlphaComponent(0.18).cgColor
            box.layer?.borderColor = Theme.accent.withAlphaComponent(0.85).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func show(zone: ViewDropZone) {
        currentZone = zone
        isHidden = false
        let target = zone.highlightRect(in: bounds, isFlipped: true).insetBy(dx: 3, dy: 3)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.09
            box.animator().frame = target
        }
    }

    func hide() {
        currentZone = nil
        isHidden = true
    }
}
