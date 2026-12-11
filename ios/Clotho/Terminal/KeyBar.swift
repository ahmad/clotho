import ClothoKit
import SwiftTerm
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Pure, unit-testable trackpad cursor scrub step calculator for panning across `KeyBar`'s arrow cluster.
struct TrackpadScrubCalculator: Equatable {
    enum Step: Equatable, Sendable {
        case left, right, up, down
    }

    var stepDistance: CGFloat
    private var accumX: CGFloat = 0
    private var accumY: CGFloat = 0
    private var lastTranslation: CGPoint = .zero

    init(stepDistance: CGFloat = 18) {
        self.stepDistance = max(4, stepDistance)
    }

    mutating func reset() {
        accumX = 0
        accumY = 0
        lastTranslation = .zero
    }

    /// Feeds cumulative pan `translation` and returns any paced arrow steps crossed since the previous update.
    mutating func update(translation: CGPoint) -> [Step] {
        accumX += translation.x - lastTranslation.x
        accumY += translation.y - lastTranslation.y
        lastTranslation = translation

        var steps: [Step] = []
        while accumX >= stepDistance {
            steps.append(.right)
            accumX -= stepDistance
        }
        while accumX <= -stepDistance {
            steps.append(.left)
            accumX += stepDistance
        }
        while accumY >= stepDistance {
            steps.append(.down)
            accumY -= stepDistance
        }
        while accumY <= -stepDistance {
            steps.append(.up)
            accumY += stepDistance
        }
        return steps
    }
}

/// Reusable SwiftUI wrapper around native `UIPasteControl` that reads clipboard items ONCE via
/// `NSItemProvider` without triggering iOS's "Allow Paste" permission alert.
struct PasteControlButton: UIViewRepresentable {
    var displayMode: UIPasteControl.DisplayMode = .iconOnly
    var cornerStyle: UIButton.Configuration.CornerStyle = .medium
    var backgroundColor: UIColor = KeyBar.keyBackground
    var foregroundColor: UIColor = KeyBar.keyForeground
    var accessibilityID: String = "pasteControlButton"
    var onPasteProviders: ([NSItemProvider]) -> Void

    final class TargetView: UIView {
        var onPasteProviders: (([NSItemProvider]) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: KeyBar.pasteTypeIdentifiers)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func paste(itemProviders: [NSItemProvider]) {
            onPasteProviders?(itemProviders)
        }
    }

    func makeUIView(context: Context) -> TargetView {
        let host = TargetView(frame: .zero)
        host.onPasteProviders = onPasteProviders
        let config = UIPasteControl.Configuration()
        config.displayMode = displayMode
        config.cornerStyle = cornerStyle
        config.baseBackgroundColor = backgroundColor
        config.baseForegroundColor = foregroundColor
        let control = UIPasteControl(configuration: config)
        control.target = host
        control.accessibilityLabel = "Paste"
        control.accessibilityIdentifier = accessibilityID
        control.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            control.topAnchor.constraint(equalTo: host.topAnchor),
            control.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        return host
    }

    func updateUIView(_ uiView: TargetView, context: Context) {
        uiView.onPasteProviders = onPasteProviders
    }
}

/// Compact 2-layer terminal accessory bar above the software keyboard.
///
/// - Layer 1 (Essentials): fits ALL 7 essentials (`Esc`, `Ctrl` [menu -> ^C/^D/^Z/^L], `Tab`, compact 4-way
///   arrow pad with **Trackpad Cursor Scrub** pan gesture + haptic ticks, `Newline`, native **`UIPasteControl`**
///   [single clipboard read, zero "Allow Paste" dialog!], `⋯`, `Hide Keyboard`) inside 390pt iPhone width
///   with ZERO horizontal scrolling.
/// - Layer 2 (Symbols & Tools): `Back`, `| ~ / - \ "`, **Copy Text** (`CopyTextSheet`), **Prev / Next Command**
///   (OSC 133 jump chips), **Photo Paste**, and **Paste History & Snippets** (`ClothoKit.PasteHistoryBuffer`).
final class KeyBar: UIInputView {
    /// Taller than 44pt minimum so every key has a comfortable one-handed hit target.
    static let height: CGFloat = 52
    /// Keys in dark, and the Mac's light hover grey (#E1E3E1) with the light terminal's text in light.
    static let keyBackground = UIColor { $0.userInterfaceStyle == .light ? UIColor(hex: 0xE1E3E1) : UIColor(white: 0.32, alpha: 1) }
    static let keyForeground = UIColor { $0.userInterfaceStyle == .light ? UIColor(hex: 0x2B3035) : .white }
    static let separatorColor = UIColor { $0.userInterfaceStyle == .light ? UIColor(white: 0, alpha: 0.14) : UIColor(white: 1, alpha: 0.16) }

    static let pasteTypeIdentifiers: [String] = [
        UTType.utf8PlainText.identifier,
        UTType.plainText.identifier,
        UTType.png.identifier,
        UTType.jpeg.identifier,
        UTType.image.identifier,
    ]

    /// Quick terminal snippets offered alongside recent paste history in Layer 2's Snippets/History menu.
    static let snippets: [(title: String, text: String, submit: Bool)] = [
        ("/compact", "/compact", true),
        ("/clear", "/clear", true),
        ("git status", "git status", true),
        ("git diff --stat", "git diff --stat", true),
        ("Continue", "Continue", true),
    ]

    weak var terminal: TerminalView? {
        didSet { observeControlReset() }
    }

    /// Invoked when the user picks "Paste Photo…" in Layer 2.
    var onPastePhoto: (() -> Void)?
    /// Invoked when `UIPasteControl` delivers clipboard `NSItemProvider`s (single read, zero system dialog).
    var onPasteItemProviders: (([NSItemProvider]) -> Void)?
    /// Invoked when the user selects a snippet or entry from Paste History.
    var onPasteText: ((String) -> Void)?
    /// Invoked when the user taps "Copy Text" in Layer 2.
    var onCopyText: (() -> Void)?
    /// Invoked when the user taps Prev / Next Command (OSC 133 jump) in Layer 2.
    var onCommandJump: ((CommandJump.Direction) -> Void)?

    private let primaryStack = UIStackView()
    private let secondaryStack = UIStackView()
    private var ctrlButton: UIButton!
    private(set) var pasteControl: UIPasteControl!
    private var arrowContainer: UIView!
    private var primaryControls: [UIControl] = []
    private var secondaryControls: [UIControl] = []
    private var resetObserver: NSObjectProtocol?
    private var scrubCalculator = TrackpadScrubCalculator()
    private let scrubHaptic = UIImpactFeedbackGenerator(style: .light)

    private(set) var isShowingSecondaryLayer = false

    private enum Key {
        case esc, ctrl, tab, up, down, left, right, text(String), newline, copyText, prevCommand, nextCommand, photoPaste, more, hideKeyboard
    }

    override init(frame: CGRect, inputViewStyle: UIInputView.Style) {
        super.init(frame: frame, inputViewStyle: inputViewStyle)
        setup()
    }

    convenience init(frame: CGRect) {
        self.init(frame: frame, inputViewStyle: .keyboard)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let resetObserver { NotificationCenter.default.removeObserver(resetObserver) }
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: Self.height) }

    /// The currently visible key controls in order (for tests).
    var keyButtons: [UIControl] {
        isShowingSecondaryLayer ? secondaryControls : primaryControls
    }

    /// All Layer-1 essential controls (for layout verification tests).
    var essentialButtons: [UIControl] { primaryControls }

    /// All Layer-2 symbol & tool controls (for layout verification tests).
    var secondaryButtons: [UIControl] { secondaryControls }

    func toggleLayer() {
        setSecondaryLayer(!isShowingSecondaryLayer)
    }

    func setSecondaryLayer(_ showSecondary: Bool) {
        guard isShowingSecondaryLayer != showSecondary else { return }
        isShowingSecondaryLayer = showSecondary
        primaryStack.isHidden = showSecondary
        secondaryStack.isHidden = !showSecondary
    }

    override func paste(itemProviders: [NSItemProvider]) {
        UIDevice.current.playInputClick()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let onPasteItemProviders {
            onPasteItemProviders(itemProviders)
        } else {
            terminal?.paste(itemProviders: itemProviders)
        }
    }

    private func setup() {
        autoresizingMask = [.flexibleWidth]
        allowsSelfSizing = true
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: Self.pasteTypeIdentifiers)

        configureStack(primaryStack, spacing: 3)
        configureStack(secondaryStack, spacing: 2)
        secondaryStack.isHidden = true

        buildPrimaryLayer()
        buildSecondaryLayer()

        let primaryTrailing = primaryStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4)
        primaryTrailing.priority = UILayoutPriority(999)
        let secondaryTrailing = secondaryStack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4)
        secondaryTrailing.priority = UILayoutPriority(999)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            primaryStack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 4),
            primaryTrailing,
            primaryStack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            primaryStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            secondaryStack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 4),
            secondaryTrailing,
            secondaryStack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            secondaryStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    private func configureStack(_ stack: UIStackView, spacing: CGFloat) {
        stack.axis = .horizontal
        stack.alignment = .fill
        stack.distribution = .fill
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
    }

    /// Layer 1: Esc, Ctrl (long-press ^C/^D/^Z/^L), Tab, compact Arrow Cluster (with Trackpad Cursor Scrub),
    /// Newline, native `UIPasteControl` (zero "Allow Paste" prompt), ⋯, Hide Keyboard.
    /// Designed to fit 100% cleanly within 390pt iPhone width with zero scrolling.
    private func buildPrimaryLayer() {
        let esc = makeButton("esc", .esc, minWidth: 32, fontSize: 13)
        let ctrl = makeButton("ctrl", .ctrl, minWidth: 34, fontSize: 13)
        ctrl.menu = makeCtrlMenu()
        ctrl.showsMenuAsPrimaryAction = false
        ctrlButton = ctrl

        let tab = makeButton("tab", .tab, minWidth: 32, fontSize: 13)
        let arrows = makeArrowCluster()
        arrowContainer = arrows.container
        let newline = makeButton("return", .newline, minWidth: 30, symbolSize: 15)
        let paste = makePasteControl(minWidth: 30)
        pasteControl = paste
        let more = makeButton("ellipsis", .more, minWidth: 28, symbolSize: 15)
        let hide = makeButton("keyboard.chevron.compact.down", .hideKeyboard, minWidth: 30, symbolSize: 15)

        for view in [esc, ctrl, tab, arrows.container, newline, paste, more, hide] as [UIView] {
            primaryStack.addArrangedSubview(view)
        }
        // Allow proportional expansion across iPhone/iPad widths while staying well inside 390pt.
        for control in [esc, ctrl, tab, newline, paste, more, hide] as [UIControl] {
            control.setContentHuggingPriority(.defaultLow, for: .horizontal)
            control.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        let ratios = [
            ctrl.widthAnchor.constraint(equalTo: esc.widthAnchor, multiplier: 1.06),
            tab.widthAnchor.constraint(equalTo: esc.widthAnchor),
            paste.widthAnchor.constraint(equalTo: newline.widthAnchor),
            hide.widthAnchor.constraint(equalTo: newline.widthAnchor),
            more.widthAnchor.constraint(equalTo: newline.widthAnchor, multiplier: 0.94),
        ]
        for c in ratios { c.priority = UILayoutPriority(750) }
        NSLayoutConstraint.activate(ratios)
        primaryControls = [esc, ctrl, tab] + arrows.buttons + [newline, paste, more, hide]
    }

    private func makePasteControl(minWidth: CGFloat) -> UIPasteControl {
        let config = UIPasteControl.Configuration()
        config.displayMode = .iconOnly
        config.cornerStyle = .medium
        config.baseBackgroundColor = Self.keyBackground
        config.baseForegroundColor = Self.keyForeground
        let control = UIPasteControl(configuration: config)
        control.target = self
        control.accessibilityLabel = "Paste"
        control.accessibilityIdentifier = "key.paste"
        let minConstraint = control.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth)
        minConstraint.priority = UILayoutPriority(900)
        minConstraint.isActive = true
        return control
    }

    /// Compact 4-way arrow cluster inside a single rounded capsule (~100pt on 390pt iPhone) with
    /// an attached **Trackpad Cursor Scrub** pan gesture for smooth cursor movement + light haptic ticks.
    private func makeArrowCluster() -> (container: UIView, buttons: [UIButton]) {
        let container = UIView()
        container.backgroundColor = Self.keyBackground
        container.layer.cornerRadius = 8
        container.layer.cornerCurve = .continuous
        container.clipsToBounds = true
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .fill
        row.distribution = .fillEqually
        row.spacing = 0
        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)

        let arrowMinWidth = container.widthAnchor.constraint(greaterThanOrEqualToConstant: 88)
        arrowMinWidth.priority = UILayoutPriority(900)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            arrowMinWidth,
        ])

        let specs: [(String, Key)] = [
            ("arrow.left", .left), ("arrow.down", .down), ("arrow.up", .up), ("arrow.right", .right),
        ]
        var buttons: [UIButton] = []
        for (index, (symbol, key)) in specs.enumerated() {
            var config = UIButton.Configuration.plain()
            config.baseForegroundColor = Self.keyForeground
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)
            config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
            let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.press(key) })
            button.isPointerInteractionEnabled = true
            let (spoken, identifier) = Self.accessibility(for: key, label: symbol)
            button.accessibilityLabel = spoken
            button.accessibilityIdentifier = identifier
            if index > 0 {
                let divider = UIView()
                divider.backgroundColor = Self.separatorColor
                divider.translatesAutoresizingMaskIntoConstraints = false
                button.addSubview(divider)
                NSLayoutConstraint.activate([
                    divider.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                    divider.topAnchor.constraint(equalTo: button.topAnchor, constant: 8),
                    divider.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -8),
                    divider.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
                ])
            }
            row.addArrangedSubview(button)
            buttons.append(button)
        }

        // Smooth Trackpad Cursor Scrub pan gesture over the arrow pad.
        let scrub = UIPanGestureRecognizer(target: self, action: #selector(handleArrowScrub(_:)))
        scrub.cancelsTouchesInView = true
        container.addGestureRecognizer(scrub)

        return (container, buttons)
    }

    @objc private func handleArrowScrub(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            scrubCalculator.reset()
            scrubHaptic.prepare()
            arrowContainer.layer.borderWidth = 1.5
            arrowContainer.layer.borderColor = Theme.accent.cgColor
        case .changed:
            let steps = scrubCalculator.update(translation: pan.translation(in: arrowContainer))
            guard !steps.isEmpty, let terminal else { return }
            for step in steps {
                switch step {
                case .left: terminal.sendKeyLeft()
                case .right: terminal.sendKeyRight()
                case .up: terminal.sendKeyUp()
                case .down: terminal.sendKeyDown()
                }
                scrubHaptic.impactOccurred(intensity: 0.65)
            }
            scrubHaptic.prepare()
        case .ended, .cancelled, .failed:
            scrubCalculator.reset()
            arrowContainer.layer.borderWidth = 0
            arrowContainer.layer.borderColor = nil
        default:
            break
        }
    }

    /// Layer 2: Back, symbols (`| ~ / - \ "`), Copy Text, Prev/Next Command (OSC 133), Photo Paste,
    /// and Paste History & Snippets — all fitting inside 390pt width with zero scrolling.
    private func buildSecondaryLayer() {
        let back = makeButton("chevron.backward", .more, minWidth: 26, symbolSize: 14)
        back.accessibilityLabel = "Essential keys"
        back.accessibilityIdentifier = "key.back"

        let symbols: [UIButton] = ["|", "~", "/", "-", "\\", "\""].map { sym in
            makeButton(sym, .text(sym), minWidth: 26, fontSize: 15)
        }

        let copyText = makeButton("doc.on.doc", .copyText, minWidth: 26, symbolSize: 13)
        let cmdJump = makeCommandJumpCluster()
        let photo = makeButton("photo.on.rectangle", .photoPaste, minWidth: 26, symbolSize: 13)
        let snippetsButton = makeSnippetsButton(minWidth: 26)

        let arranged: [UIView] = [back] + symbols + [copyText, cmdJump.container, photo, snippetsButton]
        for view in arranged {
            view.setContentHuggingPriority(.defaultLow, for: .horizontal)
            secondaryStack.addArrangedSubview(view)
        }
        if let firstSym = symbols.first {
            for sym in symbols.dropFirst() {
                let eq = sym.widthAnchor.constraint(equalTo: firstSym.widthAnchor)
                eq.priority = UILayoutPriority(750)
                eq.isActive = true
            }
            for tool in [back, copyText, photo, snippetsButton] {
                let eq = tool.widthAnchor.constraint(equalTo: firstSym.widthAnchor)
                eq.priority = UILayoutPriority(740)
                eq.isActive = true
            }
        }
        secondaryControls = [back] + symbols + [copyText] + cmdJump.buttons + [photo, snippetsButton]
    }

    /// Compact Prev / Next Command (OSC 133) jump capsule in Layer 2.
    private func makeCommandJumpCluster() -> (container: UIView, buttons: [UIButton]) {
        let container = UIView()
        container.backgroundColor = Self.keyBackground
        container.layer.cornerRadius = 8
        container.layer.cornerCurve = .continuous
        container.clipsToBounds = true
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .fill
        row.distribution = .fillEqually
        row.spacing = 0
        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)

        let minWidth = container.widthAnchor.constraint(greaterThanOrEqualToConstant: 50)
        minWidth.priority = UILayoutPriority(900)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            minWidth,
        ])

        let specs: [(String, Key)] = [
            ("arrow.up.to.line", .prevCommand),
            ("arrow.down.to.line", .nextCommand),
        ]
        var buttons: [UIButton] = []
        for (index, (symbol, key)) in specs.enumerated() {
            var config = UIButton.Configuration.plain()
            config.baseForegroundColor = Self.keyForeground
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)
            config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
            let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.press(key) })
            button.isPointerInteractionEnabled = true
            let (spoken, identifier) = Self.accessibility(for: key, label: symbol)
            button.accessibilityLabel = spoken
            button.accessibilityIdentifier = identifier
            if index > 0 {
                let divider = UIView()
                divider.backgroundColor = Self.separatorColor
                divider.translatesAutoresizingMaskIntoConstraints = false
                button.addSubview(divider)
                NSLayoutConstraint.activate([
                    divider.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                    divider.topAnchor.constraint(equalTo: button.topAnchor, constant: 8),
                    divider.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -8),
                    divider.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
                ])
            }
            row.addArrangedSubview(button)
            buttons.append(button)
        }
        return (container, buttons)
    }

    private func makeCtrlMenu() -> UIMenu {
        let items: [(String, UInt8)] = [
            ("^C  Interrupt", 0x03),
            ("^D  EOF", 0x04),
            ("^Z  Suspend", 0x1a),
            ("^L  Clear", 0x0c),
        ]
        return UIMenu(title: "Control", children: items.map { title, byte in
            UIAction(title: title) { [weak self] _ in self?.sendControl(byte) }
        })
    }

    /// Dynamic Paste History (`ClothoKit.PasteHistoryBuffer`) & Snippets menu rebuilt on every open.
    private func makeSnippetsButton(minWidth: CGFloat) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = Self.keyBackground
        config.baseForegroundColor = Self.keyForeground
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 3, bottom: 0, trailing: 3)
        config.image = UIImage(systemName: "text.insert", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        let button = UIButton(configuration: config)
        button.isPointerInteractionEnabled = true
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(title: "Paste History & Snippets", children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                MainActor.assumeIsolated {
                    completion(self?.buildSnippetsAndHistoryElements() ?? [])
                }
            }
        ])
        button.accessibilityLabel = "Snippets"
        button.accessibilityIdentifier = "key.snippets"
        let minConstraint = button.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth)
        minConstraint.priority = UILayoutPriority(900)
        minConstraint.isActive = true
        return button
    }

    private func buildSnippetsAndHistoryElements() -> [UIMenuElement] {
        var sections: [UIMenuElement] = []

        let history = PasteHistoryStore.shared.items
        if !history.isEmpty {
            var historyActions: [UIAction] = history.prefix(12).map { item in
                let subtitle = item.lineCount > 1
                    ? "\(item.lineCount) lines · \(TextPasteRouter.formattedSize(item.byteCount))"
                    : TextPasteRouter.formattedSize(item.byteCount)
                return UIAction(title: item.preview, subtitle: subtitle, image: UIImage(systemName: "clock.arrow.circlepath")) { [weak self] _ in
                    self?.pasteHistoryText(item.text)
                }
            }
            historyActions.append(UIAction(title: "Clear Paste History", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                PasteHistoryStore.shared.clear()
            })
            sections.append(UIMenu(title: "Recent Pastes", options: .displayInline, children: historyActions))
        }

        let snippetActions = Self.snippets.map { item in
            UIAction(title: item.title, image: UIImage(systemName: "text.insert")) { [weak self] _ in
                self?.sendSnippet(item.text, submit: item.submit)
            }
        }
        sections.append(UIMenu(title: "Snippets", options: .displayInline, children: snippetActions))
        return sections
    }

    private func makeButton(_ label: String, _ key: Key, minWidth: CGFloat, fontSize: CGFloat = 15, symbolSize: CGFloat = 15) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = Self.keyBackground
        config.baseForegroundColor = Self.keyForeground
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 3, bottom: 0, trailing: 3)
        let isSymbol = (label.contains(".") || label == "return" || label == "ellipsis") && UIImage(systemName: label) != nil
        if isSymbol {
            config.image = UIImage(systemName: label, withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium))
        } else {
            var title = AttributedString(label)
            title.font = .monospacedSystemFont(ofSize: fontSize, weight: .medium)
            config.attributedTitle = title
        }
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.press(key) })
        button.isPointerInteractionEnabled = true
        let (spoken, identifier) = Self.accessibility(for: key, label: label)
        button.accessibilityLabel = spoken
        button.accessibilityIdentifier = identifier
        let minConstraint = button.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth)
        minConstraint.priority = UILayoutPriority(900)
        minConstraint.isActive = true
        return button
    }

    /// What VoiceOver says for a key, and its identifier for tests ("key.left", "key.hideKeyboard").
    private static func accessibility(for key: Key, label: String) -> (label: String, identifier: String) {
        switch key {
        case .esc: (label, "key.esc")
        case .ctrl: (label, "key.ctrl")
        case .tab: (label, "key.tab")
        case .left: ("Left Arrow", "key.left")
        case .down: ("Down Arrow", "key.down")
        case .up: ("Up Arrow", "key.up")
        case .right: ("Right Arrow", "key.right")
        case .text(let text): (label, "key.\(text)")
        case .newline: ("Newline", "key.newline")
        case .copyText: ("Copy Text", "key.copyText")
        case .prevCommand: ("Previous Command", "key.prevCommand")
        case .nextCommand: ("Next Command", "key.nextCommand")
        case .photoPaste: ("Paste Photo", "key.photoPaste")
        case .more: ("More keys", "key.more")
        case .hideKeyboard: ("Hide Keyboard", "key.hideKeyboard")
        }
    }

    private func sendControl(_ byte: UInt8) {
        guard let terminal else { return }
        UIDevice.current.playInputClick()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        terminal.controlModifier = false
        updateCtrl()
        terminal.send([byte])
    }

    private func pasteHistoryText(_ text: String) {
        UIDevice.current.playInputClick()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        setSecondaryLayer(false)
        if let onPasteText {
            onPasteText(text)
        } else {
            terminal?.pasteText(text)
        }
    }

    private func sendSnippet(_ text: String, submit: Bool) {
        guard let terminal else { return }
        UIDevice.current.playInputClick()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        terminal.send(txt: text)
        if submit { terminal.send([0x0d]) }
        setSecondaryLayer(false)
    }

    private func press(_ key: Key) {
        UIDevice.current.playInputClick()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch key {
        case .more:
            toggleLayer()
            return
        case .copyText:
            setSecondaryLayer(false)
            onCopyText?()
            return
        case .prevCommand:
            onCommandJump?(.previous)
            return
        case .nextCommand:
            onCommandJump?(.next)
            return
        case .photoPaste:
            setSecondaryLayer(false)
            onPastePhoto?()
            return
        default:
            break
        }
        guard let terminal else { return }
        switch key {
        case .esc: terminal.send([0x1b])
        case .tab: terminal.send([0x09])
        case .up: terminal.sendKeyUp()
        case .down: terminal.sendKeyDown()
        case .left: terminal.sendKeyLeft()
        case .right: terminal.sendKeyRight()
        case .text(let text): terminal.send(txt: text)
        case .ctrl:
            terminal.controlModifier.toggle()
            updateCtrl()
        case .newline:
            terminal.send(EditingKeys.newline(kitty: (terminal as? PaneTerminalView)?.kittyKeyboard ?? false))
        case .hideKeyboard:
            _ = terminal.resignFirstResponder()
        case .more, .copyText, .prevCommand, .nextCommand, .photoPaste:
            break
        }
    }

    private func updateCtrl() {
        let on = terminal?.controlModifier ?? false
        ctrlButton.configuration?.baseBackgroundColor = on ? Theme.accent : Self.keyBackground
        ctrlButton.configuration?.baseForegroundColor = on ? .white : Self.keyForeground
    }

    private func observeControlReset() {
        if let resetObserver { NotificationCenter.default.removeObserver(resetObserver) }
        resetObserver = NotificationCenter.default.addObserver(forName: .terminalViewControlModifierReset, object: terminal,
                                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateCtrl() }
        }
    }
}

extension KeyBar: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}
