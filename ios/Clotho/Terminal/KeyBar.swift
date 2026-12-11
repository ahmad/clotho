import SwiftTerm
import UIKit

/// Compact 2-layer terminal accessory bar above the software keyboard.
///
/// - Layer 1 (Essentials): fits ALL 7 essentials (`Esc`, `Ctrl` [menu -> ^C/^D/^Z/^L], `Tab`, compact arrow
///   cluster, `Newline`, `Attach/Paste`, `Hide Keyboard`) plus `⋯` layer toggle inside a single 390pt iPhone
///   width with ZERO horizontal scrolling.
/// - Layer 2 (Symbols & Tools): `|`, `~`, `/`, `-`, `\`, `"`, Photo Paste, and Snippets menu.
final class KeyBar: UIInputView {
    /// Taller than 44pt minimum so every key has a comfortable one-handed hit target.
    static let height: CGFloat = 52
    /// Keys in dark, and the Mac's light hover grey (#E1E3E1) with the light terminal's text in light.
    static let keyBackground = UIColor { $0.userInterfaceStyle == .light ? UIColor(hex: 0xE1E3E1) : UIColor(white: 0.32, alpha: 1) }
    static let keyForeground = UIColor { $0.userInterfaceStyle == .light ? UIColor(hex: 0x2B3035) : .white }
    static let separatorColor = UIColor { $0.userInterfaceStyle == .light ? UIColor(white: 0, alpha: 0.14) : UIColor(white: 1, alpha: 0.16) }

    /// Quick terminal snippets offered in Layer 2's Snippets menu.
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

    /// Invoked when the user picks "Paste Photo…" from Paste's menu or Layer 2's Photo button.
    var onPastePhoto: (() -> Void)?

    private let primaryStack = UIStackView()
    private let secondaryStack = UIStackView()
    private var ctrlButton: UIButton!
    private var primaryKeyButtons: [UIButton] = []
    private var secondaryKeyButtons: [UIButton] = []
    private var resetObserver: NSObjectProtocol?

    private(set) var isShowingSecondaryLayer = false

    private enum Key {
        case esc, ctrl, tab, up, down, left, right, text(String), newline, paste, photoPaste, more, hideKeyboard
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

    /// The currently visible key buttons in order (for tests).
    var keyButtons: [UIButton] {
        isShowingSecondaryLayer ? secondaryKeyButtons : primaryKeyButtons
    }

    /// All Layer-1 buttons (for layout verification tests).
    var essentialButtons: [UIButton] { primaryKeyButtons }

    /// All Layer-2 buttons (for layout verification tests).
    var secondaryButtons: [UIButton] { secondaryKeyButtons }

    func toggleLayer() {
        setSecondaryLayer(!isShowingSecondaryLayer)
    }

    func setSecondaryLayer(_ showSecondary: Bool) {
        guard isShowingSecondaryLayer != showSecondary else { return }
        isShowingSecondaryLayer = showSecondary
        primaryStack.isHidden = showSecondary
        secondaryStack.isHidden = !showSecondary
    }

    private func setup() {
        autoresizingMask = [.flexibleWidth]
        allowsSelfSizing = true

        configureStack(primaryStack)
        configureStack(secondaryStack)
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

    private func configureStack(_ stack: UIStackView) {
        stack.axis = .horizontal
        stack.alignment = .fill
        stack.distribution = .fill
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
    }

    /// Layer 1: Esc, Ctrl (long-press ^C/^D/^Z/^L), Tab, compact Arrow Cluster, Newline, Attach/Paste, ⋯, Hide Keyboard.
    /// Designed to fit 100% cleanly within 390pt iPhone width (even with iOS 26+ input accessory margins) with zero scrolling.
    private func buildPrimaryLayer() {
        let esc = makeButton("esc", .esc, minWidth: 32, fontSize: 13)
        let ctrl = makeButton("ctrl", .ctrl, minWidth: 34, fontSize: 13)
        ctrl.menu = makeCtrlMenu()
        ctrl.showsMenuAsPrimaryAction = false
        ctrlButton = ctrl

        let tab = makeButton("tab", .tab, minWidth: 32, fontSize: 13)
        let arrows = makeArrowCluster()
        let newline = makeButton("return", .newline, minWidth: 30, symbolSize: 15)
        let paste = makeButton("doc.on.clipboard", .paste, minWidth: 30, symbolSize: 15)
        paste.menu = makePasteMenu()
        paste.showsMenuAsPrimaryAction = false
        let more = makeButton("ellipsis", .more, minWidth: 28, symbolSize: 15)
        let hide = makeButton("keyboard.chevron.compact.down", .hideKeyboard, minWidth: 30, symbolSize: 15)

        for view in [esc, ctrl, tab, arrows.container, newline, paste, more, hide] as [UIView] {
            primaryStack.addArrangedSubview(view)
        }
        // Allow proportional expansion across iPhone/iPad widths while staying well inside 390pt.
        for btn in [esc, ctrl, tab, newline, paste, more, hide] {
            btn.setContentHuggingPriority(.defaultLow, for: .horizontal)
            btn.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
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
        primaryKeyButtons = [esc, ctrl, tab] + arrows.buttons + [newline, paste, more, hide]
    }

    /// Compact 4-way arrow cluster inside a single rounded capsule (~104pt on 390pt iPhone).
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
        return (container, buttons)
    }

    /// Layer 2: back button, symbols (`| ~ / - \ "`), Photo Paste, and Snippets menu.
    private func buildSecondaryLayer() {
        let back = makeButton("chevron.backward", .more, minWidth: 34, symbolSize: 15)
        back.accessibilityLabel = "Essential keys"
        back.accessibilityIdentifier = "key.back"

        let symbols: [UIButton] = ["|", "~", "/", "-", "\\", "\""].map { sym in
            makeButton(sym, .text(sym), minWidth: 32, fontSize: 16)
        }

        let photo = makeButton("photo.on.rectangle", .photoPaste, minWidth: 36, symbolSize: 15)
        let snippetsButton = makeSnippetsButton()

        let all = [back] + symbols + [photo, snippetsButton]
        for btn in all {
            btn.setContentHuggingPriority(.defaultLow, for: .horizontal)
            secondaryStack.addArrangedSubview(btn)
        }
        if let firstSym = symbols.first {
            for sym in symbols.dropFirst() {
                let eq = sym.widthAnchor.constraint(equalTo: firstSym.widthAnchor)
                eq.priority = UILayoutPriority(750)
                eq.isActive = true
            }
        }
        secondaryKeyButtons = all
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

    private func makePasteMenu() -> UIMenu {
        UIMenu(title: "Attach & Paste", children: [
            UIAction(title: "Paste Clipboard", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                self?.press(.paste)
            },
            UIAction(title: "Paste Photo…", image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in
                self?.press(.photoPaste)
            },
        ])
    }

    private func makeSnippetsButton() -> UIButton {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = Self.keyBackground
        config.baseForegroundColor = Self.keyForeground
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
        config.image = UIImage(systemName: "text.insert", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        let button = UIButton(configuration: config)
        button.isPointerInteractionEnabled = true
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(title: "Snippets", children: Self.snippets.map { item in
            UIAction(title: item.title) { [weak self] _ in
                self?.sendSnippet(item.text, submit: item.submit)
            }
        })
        button.accessibilityLabel = "Snippets"
        button.accessibilityIdentifier = "key.snippets"
        let minWidth = button.widthAnchor.constraint(greaterThanOrEqualToConstant: 36)
        minWidth.priority = UILayoutPriority(900)
        minWidth.isActive = true
        return button
    }

    private func makeButton(_ label: String, _ key: Key, minWidth: CGFloat, fontSize: CGFloat = 15, symbolSize: CGFloat = 15) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = Self.keyBackground
        config.baseForegroundColor = Self.keyForeground
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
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
        case .paste: ("Paste", "key.paste")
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
        case .paste:
            terminal.paste(nil)
        case .hideKeyboard:
            _ = terminal.resignFirstResponder()
        case .more, .photoPaste:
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
