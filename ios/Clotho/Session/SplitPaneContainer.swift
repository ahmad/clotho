import ClothoKit
import SwiftUI
import UIKit

/// Pure layout helpers for `SplitPaneContainer` and hardware-keyboard `⌘⌥←→↑↓` pane navigation.
enum SplitPaneMath {
    static let dividerThickness: CGFloat = 6

    /// Applies any in-flight drag ratios on top of `layout` so split dividers drag smoothly at 60fps
    /// before the daemon's `state` echo arrives.
    static func applying(overrides: [SplitID: Double], to layout: ClothoKit.Layout) -> ClothoKit.Layout {
        guard !overrides.isEmpty else { return layout }
        switch layout {
        case .pane:
            return layout
        case let .split(id, axis, ratio, a, b):
            return .split(
                id: id,
                axis: axis,
                ratio: overrides[id] ?? ratio,
                a: applying(overrides: overrides, to: a),
                b: applying(overrides: overrides, to: b)
            )
        }
    }

    /// Computes the neighbor pane in `direction` from `current` inside `layout`.
    static func neighbor(of current: PaneID, toward direction: Direction, in layout: ClothoKit.Layout,
                         bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 1000)) -> PaneID? {
        let frames = layout.frames(in: bounds, divider: dividerThickness).panes
        return ClothoKit.Layout.neighbor(of: current, toward: direction, in: frames)
    }
}

/// True iPad multi-pane split view: renders ALL leaves of `tab.layout` simultaneously using ClothoKit's
/// `Layout.frames(in:divider:)`, supports live draggable split dividers (`split.set_ratio`), highlights the
/// focused leaf, and lets tapping any leaf focus it cleanly without stealing superviews.
struct SplitPaneContainer: UIViewRepresentable {
    let layout: ClothoKit.Layout
    let focusedPane: PaneID?
    let hosts: [PaneID: PaneHostView]
    let interactivePanes: Set<PaneID>
    let canResize: Bool
    var onFocusPane: (PaneID) -> Void
    var onSetRatio: (SplitID, Double) -> Void
    var onMode: (Subscription.Mode) -> Void
    var onCopy: () -> Void
    var onSwipeTab: (Int) -> Void
    var onZoom: (CGFloat) -> Void
    var onGlanceModeChange: (PaneID, Bool) -> Void
    var onScrolledBackChange: (PaneID, Bool) -> Void
    var onPastePhoto: () -> Void
    var onCopyText: () -> Void = {}
    var onCommandJump: (CommandJump.Direction) -> Void = { _ in }
    var onLargePastePrompt: (String, Bool) -> Void = { _, _ in }
    var onToast: (String) -> Void = { _ in }

    func makeUIView(context: Context) -> SplitPaneHostView {
        let view = SplitPaneHostView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: SplitPaneHostView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: SplitPaneHostView) {
        view.canResize = canResize
        view.onFocusPane = onFocusPane
        view.onSetRatio = onSetRatio
        view.onMode = onMode
        view.onCopy = onCopy
        view.onSwipeTab = onSwipeTab
        view.onZoom = onZoom
        view.onGlanceModeChange = onGlanceModeChange
        view.onScrolledBackChange = onScrolledBackChange
        view.onPastePhoto = onPastePhoto
        view.onCopyText = onCopyText
        view.onCommandJump = onCommandJump
        view.onLargePastePrompt = onLargePastePrompt
        view.onToast = onToast
        view.update(layout: layout, focusedPane: focusedPane, hosts: hosts, interactivePanes: interactivePanes)
    }
}

/// UIKit container laying out simultaneous `PaneHostView` leaves and interactive `SplitDividerView` handles.
final class SplitPaneHostView: UIView {
    private var layout: ClothoKit.Layout?
    private var lastDaemonLayout: ClothoKit.Layout?
    private var focusedPane: PaneID?
    private var prevFocusedPane: PaneID?
    private var hosts: [PaneID: PaneHostView] = [:]
    private var wrappers: [PaneID: LeafFrameView] = [:]
    private var dividers: [SplitID: SplitDividerView] = [:]
    private var liveRatios: [SplitID: Double] = [:]
    private var draggingSplit: SplitID?
    private var lastSentRatioAt: [SplitID: Date] = [:]

    var canResize = true
    var onFocusPane: ((PaneID) -> Void)?
    var onSetRatio: ((SplitID, Double) -> Void)?
    var onMode: ((Subscription.Mode) -> Void)?
    var onCopy: (() -> Void)?
    var onSwipeTab: ((Int) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var onGlanceModeChange: ((PaneID, Bool) -> Void)?
    var onScrolledBackChange: ((PaneID, Bool) -> Void)?
    var onPastePhoto: (() -> Void)?
    var onCopyText: (() -> Void)?
    var onCommandJump: ((CommandJump.Direction) -> Void)?
    var onLargePastePrompt: ((String, Bool) -> Void)?
    var onToast: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Theme.background
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Whether `host` is the Pane its split focuses, or sits in no split.
    static func focuses(_ host: PaneHostView) -> Bool {
        var view = host.superview
        while let current = view {
            if let split = current as? SplitPaneHostView { return split.focusedPane == host.paneID }
            view = current.superview
        }
        return true
    }

    func update(layout: ClothoKit.Layout, focusedPane: PaneID?, hosts: [PaneID: PaneHostView], interactivePanes: Set<PaneID>) {
        self.layout = layout
        let focusChanged = focusedPane != prevFocusedPane
        self.focusedPane = focusedPane
        self.prevFocusedPane = focusedPane
        self.hosts = hosts
        backgroundColor = Theme.background

        // First responder changes never run inside this call. It runs from SwiftUI's `makeUIView` and
        // `updateUIView`, and a resign or become there makes UIKit ask the hosting view
        // `canBecomeFirstResponder`, which starts a second view-graph update inside the one in progress and
        // crashes in SwiftUI's layout (iPad, 2026-12-12). `engageInteractive` takes first responder too and
        // reports the mode change back into SwiftUI state. They are collected here and run on the next
        // main-queue turn, each re-checking what it checked when it was queued. Whether the engage also brings
        // up the keyboard is decided here, as it was before the deferral: a host with no window yet (the first
        // call, from `makeUIView`) engages without it, so opening a Tab of split panes doesn't raise the keyboard.
        var resigns: [PaneID] = []
        var engage: (pane: PaneID, showKeyboard: Bool)?
        var become: PaneID?

        let livePaneIDs = Set(layout.panes)
        // Drop stale leaf wrappers.
        for (id, wrapper) in wrappers where !livePaneIDs.contains(id) {
            wrapper.removeFromSuperview()
            wrappers.removeValue(forKey: id)
        }
        // Ensure every live leaf has a wrapper hosting its PaneHostView.
        for id in layout.panes {
            let wrapper: LeafFrameView
            if let existing = wrappers[id] {
                wrapper = existing
            } else {
                wrapper = LeafFrameView(paneID: id)
                wrapper.onTap = { [weak self] tappedID in
                    self?.onFocusPane?(tappedID)
                }
                addSubview(wrapper)
                wrappers[id] = wrapper
            }
            let isFocused = id == focusedPane
            wrapper.setFocused(isFocused)

            if let host = hosts[id] {
                if host.superview !== wrapper, host.window == nil || host.window === window {
                    wrapper.install(host: host)
                }
                bindCallbacks(for: host, paneID: id, isFocused: isFocused)
                if !isFocused && focusChanged && host.terminal.isFirstResponder {
                    resigns.append(id)
                }
                if isFocused {
                    if interactivePanes.contains(id) && host.glanceMode && !host.readOnly {
                        engage = (id, host.window != nil)
                    } else if focusChanged && !host.glanceMode && !host.readOnly && host.window != nil && !host.terminal.isFirstResponder {
                        become = id
                    }
                }
            }
        }

        // One block, so the order doesn't depend on where the panes sit in the layout: when focus moves
        // between two panes in one update, the old pane resigns before the new one becomes first responder.
        if !resigns.isEmpty || engage != nil || become != nil {
            DispatchQueue.main.async { [weak self, resigns, engage, become] in
                guard let self else { return }
                for id in resigns {
                    guard let host = self.hosts[id], self.focusedPane != id,
                          host.terminal.isFirstResponder else { continue }
                    _ = host.terminal.resignFirstResponder()
                }
                if let engage, let host = self.hosts[engage.pane], self.focusedPane == engage.pane,
                   host.glanceMode, !host.readOnly {
                    host.engageInteractive(showKeyboard: engage.showKeyboard && host.window != nil)
                }
                if let id = become, let host = self.hosts[id], self.focusedPane == id,
                   !host.glanceMode, !host.readOnly, host.window != nil {
                    _ = host.terminal.becomeFirstResponder()
                }
            }
        }

        // Clear ratio overrides once the daemon echoes a new layout and no drag is active.
        if draggingSplit == nil, layout != lastDaemonLayout {
            liveRatios.removeAll()
        }
        lastDaemonLayout = layout

        setNeedsLayout()
    }

    private func bindCallbacks(for host: PaneHostView, paneID: PaneID, isFocused: Bool) {
        host.onTappedLeaf = { [weak self] in
            self?.onFocusPane?(paneID)
        }
        host.onSwipeTab = { [weak self] delta in
            self?.onSwipeTab?(delta)
        }
        host.onZoom = { [weak self] size in
            self?.onZoom?(size)
        }
        host.onPastePhoto = { [weak self] in
            self?.onPastePhoto?()
        }
        host.onCopyText = { [weak self] in
            self?.onCopyText?()
        }
        host.onCommandJump = { [weak self] dir in
            self?.onCommandJump?(dir)
        }
        host.onLargePastePrompt = { [weak self] text, fileOnly in
            self?.onLargePastePrompt?(text, fileOnly)
        }
        host.onToast = { [weak self] msg in
            self?.onToast?(msg)
        }
        host.onGlanceModeChange = { [weak self] glancing in
            self?.onGlanceModeChange?(paneID, glancing)
        }
        host.onScrolledBackChange = { [weak self] scrolled in
            self?.onScrolledBackChange?(paneID, scrolled)
        }
        if isFocused {
            host.onModeChange = onMode
            host.onCopy = onCopy
        } else {
            host.onModeChange = nil
            host.onCopy = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let layout, bounds.width > 0, bounds.height > 0 else { return }
        let effective = SplitPaneMath.applying(overrides: liveRatios, to: layout)
        let frames = effective.frames(in: bounds, divider: SplitPaneMath.dividerThickness)

        for (id, rect) in frames.panes {
            guard let wrapper = wrappers[id] else { continue }
            if wrapper.frame != rect { wrapper.frame = rect }
        }

        let activeSplits = Set(frames.dividers.map(\.split))
        for (splitID, view) in dividers where !activeSplits.contains(splitID) {
            view.removeFromSuperview()
            dividers.removeValue(forKey: splitID)
        }

        for item in frames.dividers {
            let dividerView: SplitDividerView
            if let existing = dividers[item.split] {
                dividerView = existing
            } else {
                dividerView = SplitDividerView(split: item.split, axis: item.axis)
                dividerView.onDrag = { [weak self] splitID, phase, locationInParent in
                    self?.handleDividerDrag(split: splitID, phase: phase, location: locationInParent)
                }
                addSubview(dividerView)
                dividers[item.split] = dividerView
            }
            dividerView.frame = item.rect
            dividerView.dividerFrame = item
            dividerView.isUserInteractionEnabled = canResize
            bringSubviewToFront(dividerView)
        }
    }

    private func handleDividerDrag(split: SplitID, phase: UIGestureRecognizer.State, location: CGPoint) {
        guard canResize, let dividerView = dividers[split], let item = dividerView.dividerFrame else { return }
        let ratio = ClothoKit.Layout.ratio(at: location, in: item.container, axis: item.axis, divider: SplitPaneMath.dividerThickness)
        switch phase {
        case .began:
            draggingSplit = split
            liveRatios[split] = ratio
            UISelectionFeedbackGenerator().selectionChanged()
            setNeedsLayout()
        case .changed:
            liveRatios[split] = ratio
            setNeedsLayout()
            let now = Date()
            if now.timeIntervalSince(lastSentRatioAt[split] ?? .distantPast) >= 0.08 {
                lastSentRatioAt[split] = now
                onSetRatio?(split, ratio)
            }
        case .ended, .cancelled, .failed:
            draggingSplit = nil
            liveRatios[split] = ratio
            setNeedsLayout()
            onSetRatio?(split, ratio)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        default:
            break
        }
    }
}

/// Thin visual frame wrapping one `PaneHostView` leaf with a crisp focus border and tap-to-focus.
private final class LeafFrameView: UIView {
    let paneID: PaneID
    var onTap: ((PaneID) -> Void)?
    private let borderLayer = CAShapeLayer()
    private var isPaneFocused = false

    init(paneID: PaneID) {
        self.paneID = paneID
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = Theme.background

        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 1.5
        layer.addSublayer(borderLayer)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: LeafFrameView, _: UITraitCollection) in
            self.updateBorder()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .terminalThemeChanged, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func themeChanged() {
        backgroundColor = Theme.background
        updateBorder()
    }

    required init?(coder: NSCoder) { fatalError() }

    func install(host: PaneHostView) {
        subviews.forEach { $0.removeFromSuperview() }
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.frame = bounds
        addSubview(host)
        layer.addSublayer(borderLayer)
    }

    func setFocused(_ isFocused: Bool) {
        isPaneFocused = isFocused
        updateBorder()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        subviews.forEach { $0.frame = bounds }
        borderLayer.frame = bounds
        borderLayer.path = UIBezierPath(rect: bounds.insetBy(dx: 0.75, dy: 0.75)).cgPath
        updateBorder()
    }

    private func updateBorder() {
        let palette = TerminalPalette.current(traitCollection)
        borderLayer.strokeColor = isPaneFocused
            ? UIColor(hex: palette.accent).cgColor
            : UIColor(hex: palette.divider).withAlphaComponent(0.55).cgColor
        borderLayer.lineWidth = isPaneFocused ? 2.0 : 0.75
    }

    @objc private func handleTap() {
        onTap?(paneID)
    }
}

/// Interactive split divider with a thin visual strip, centered pill grip, and generous 24pt touch hit area.
private final class SplitDividerView: UIView {
    let split: SplitID
    let axis: ClothoKit.Axis
    var dividerFrame: DividerFrame?
    var onDrag: ((SplitID, UIGestureRecognizer.State, CGPoint) -> Void)?
    private let pill = UIView()

    init(split: SplitID, axis: ClothoKit.Axis) {
        self.split = split
        self.axis = axis
        super.init(frame: .zero)
        backgroundColor = UIColor.separator.withAlphaComponent(0.35)
        pill.backgroundColor = UIColor.secondaryLabel.withAlphaComponent(0.55)
        pill.layer.cornerRadius = 1.5
        addSubview(pill)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
        addInteraction(UIPointerInteraction(delegate: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if axis == .horizontal {
            pill.frame = CGRect(x: (bounds.width - 3) / 2, y: (bounds.height - 28) / 2, width: 3, height: 28)
        } else {
            pill.frame = CGRect(x: (bounds.width - 28) / 2, y: (bounds.height - 3) / 2, width: 28, height: 3)
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: axis == .horizontal ? -10 : 0, dy: axis == .vertical ? -10 : 0).contains(point)
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let parent = superview else { return }
        onDrag?(split, pan.state, pan.location(in: parent))
    }
}

extension SplitDividerView: UIPointerInteractionDelegate {
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        let preview = UITargetedPreview(view: pill)
        return UIPointerStyle(effect: .highlight(preview))
    }
}
