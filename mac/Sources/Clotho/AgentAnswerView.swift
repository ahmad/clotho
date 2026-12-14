import AppKit
import ClothoKit

// The question an Antigravity agent's picker shows, as controls: one view for the menu bar's Needs you
// card, the Pane's answer bar and the Overview's Quick Look. It draws from an `AgentAnswerPolicy` and
// nothing else: a button or the Write-in field only where the policy allows one, the options as plain
// text otherwise. There is no Allow or Deny here: a picker question is answered, not permitted.
//
// The view sends nothing itself and never retries. A press calls `onAnswer` once; whether it goes, and
// what comes of it, is the host's (`AppDelegate.answerQuestion`), which configures the view again.
//
// An option's words are what the user answers with, and an answer can't be taken back: a label too long
// for one line wraps, to `AnswerOptionButton.maxLines` lines, in every host.

/// One option of a picker question, to press: a button whose title wraps where it is too long for one
/// line (a system bezel draws one line only). It draws itself: a rounded fill and border in its tint.
final class AnswerOptionButton: NSButton {
    /// The most lines an option's label takes before its last one ends in "…" (the tooltip has it all).
    static let maxLines = 3

    /// The option's words as drawn: wrapping, never tail-truncated to one line.
    private(set) var shownTitle = NSAttributedString()
    private var tint = NSColor.labelColor
    private var lineHeight: CGFloat = 15
    private var hInset: CGFloat = 8
    private var vInset: CGFloat = 3

    /// The width the button may take, told by `AgentAnswerView` before it is measured; 0 until then.
    var wrapWidth: CGFloat = 0 {
        didSet {
            guard wrapWidth != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    init(title: NSAttributedString, tint: NSColor, lineHeight: CGFloat, scale: CGFloat) {
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryPushIn)
        focusRingType = .exterior
        show(title: title, tint: tint, lineHeight: lineHeight, scale: scale)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(title: NSAttributedString, tint: NSColor, lineHeight: CGFloat, scale: CGFloat) {
        shownTitle = title
        attributedTitle = title
        self.tint = tint
        self.lineHeight = lineHeight
        hInset = (8 * scale).rounded()
        vInset = (3 * scale).rounded()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private static let drawing: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]

    /// The title's height when it wraps at `width`, at most `maxLines` lines.
    private func titleHeight(forWidth width: CGFloat) -> CGFloat {
        let wanted = shownTitle.boundingRect(with: NSSize(width: max(width, 1), height: .greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return ceil(min(max(wanted, lineHeight), lineHeight * CGFloat(Self.maxLines)))
    }

    /// The size the button takes when it may be `limit` wide: its title's own width where that fits on
    /// one line, `limit` and as many lines as the title needs (to `maxLines`) where it doesn't.
    func size(forWidth limit: CGFloat) -> NSSize {
        let natural = ceil(shownTitle.size().width) + 1
        let textWidth = max(1, min(natural, limit - hInset * 2))
        return NSSize(width: ceil(textWidth + hInset * 2), height: titleHeight(forWidth: textWidth) + vInset * 2)
    }

    /// How many lines the title takes in the button as it is laid out now.
    var shownLineCount: Int {
        max(1, Int(((bounds.height - vInset * 2) / lineHeight).rounded()))
    }

    override var intrinsicContentSize: NSSize {
        size(forWidth: wrapWidth > 0 ? wrapWidth : .greatestFiniteMagnitude)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        tint.withAlphaComponent(isEnabled ? (isHighlighted ? 0.22 : 0.08) : 0.03).setFill()
        shape.fill()
        tint.withAlphaComponent(isEnabled ? 0.28 : 0.10).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        shownTitle.draw(with: bounds.insetBy(dx: hInset, dy: vInset), options: Self.drawing)
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

final class AgentAnswerView: NSView, NSTextFieldDelegate {
    enum Style: Equatable {
        /// In a card (the menu bar popover, the Overview's Quick Look): system colors, "Open Pane".
        case card
        /// In the Pane's own answer bar: the terminal theme's colors, and "Go to Terminal", which hands
        /// the keyboard to the Pane (the host does, in `onOpenPane`).
        case bar
        /// In the Overview's Quick Look drawer: the terminal theme's colors, and "Open Pane".
        case drawer

        var openPaneTitle: String { self == .bar ? "Go to Terminal" : "Open Pane" }
        /// Drawn on the terminal theme, at the app's zoom.
        var isThemed: Bool { self != .card }
    }

    /// The question's id and the answer the user pressed. Called once per press.
    var onAnswer: ((String, AgentAnswer) -> Void)?
    var onOpenPane: (() -> Void)?
    /// Esc in the Write-in field, for a host that gives the keyboard back (the Pane's answer bar).
    var onEscape: (() -> Void)?

    /// One per option, in the policy's order; empty when the question is view-only.
    private(set) var optionButtons: [AnswerOptionButton] = []
    /// The options as plain text, one per option, when the question is view-only.
    private(set) var optionLabels: [NSTextField] = []
    /// "2 more options in the terminal".
    private(set) var moreOptionsLabel: NSTextField?
    private(set) var writeInField: NSTextField?
    private(set) var sendButton: NSButton?
    private(set) var skipButton: NSButton?
    /// "Answer in the terminal", or "Answered. Waiting for Antigravity."
    private(set) var viewOnlyLabel: NSTextField?
    private(set) var failureLabel: NSTextField?
    /// "Open Pane" ("Go to Terminal" in a bar): for a view-only question, and beside a failure that offers it.
    private(set) var openPaneButton: NSButton?

    private(set) var policy: AgentAnswerPolicy?
    private(set) var isEnabled = true
    private(set) var isSending = false
    private(set) var failure: AgentAnswerFailure?
    private(set) var style: Style = .card
    private(set) var agentName = ""

    private let stack = NSStackView()
    private var options: [AgentAnswerPolicy.Option] = []
    /// The wrapping lines (the notes, and a view-only question's options), measured at the view's width.
    private var notes: [NSTextField] = []

    /// What the Write-in field holds: a host that builds a new view for the same question carries it over.
    var writeInText: String {
        get { writeInField?.stringValue ?? "" }
        set { writeInField?.stringValue = newValue }
    }

    /// Whether the answer controls take a press now: the host allows it, no answer is on its way, and
    /// the last one wasn't refused for good (after `busy` the user may press again).
    var acceptsAnswers: Bool {
        isEnabled && !isSending && (failure?.canRetry ?? true) && policy?.canAnswer == true && policy?.questionID != nil
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Draws `policy`. `enabled` false or `sending` true turns every answer control off; so does a
    /// `failure` other than `busy`. A Write-in draft and the keyboard stay while the question is the same.
    func configure(policy: AgentAnswerPolicy, enabled: Bool, sending: Bool, failure: AgentAnswerFailure?, style: Style,
                   agentName: String) {
        if self.policy == policy, isEnabled == enabled, isSending == sending, self.failure == failure, self.style == style,
           self.agentName == agentName {
            return
        }
        let sameQuestion = self.policy != nil && self.policy?.questionID == policy.questionID
        let draft = sameQuestion ? writeInText : ""
        let hadKeyboard = sameQuestion && writeInHasKeyboard

        self.policy = policy
        isEnabled = enabled
        isSending = sending
        self.failure = failure
        self.style = style
        self.agentName = agentName
        rebuild()

        writeInText = draft
        if hadKeyboard { focusWriteIn() }
        setAccessibilityLabel("\(DiffText.display(agentName)) asks: \(DiffText.display(policy.prompt))")
        invalidateIntrinsicContentSize()
    }

    /// Gives the keyboard to the Write-in field. False when there is none or it can't take it now.
    @discardableResult
    func focusWriteIn() -> Bool {
        guard let field = writeInField, field.isEnabled, let window else { return false }
        return window.makeFirstResponder(field)
    }

    /// The height the view needs at `width`: its rows' own heights (a note wraps at `width`) and the
    /// spacing between them. Summed here, not asked of Auto Layout, so a host that sizes the view by hand
    /// (the Pane's answer bar, inside its own layout pass) gets the same answer whenever it asks.
    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        let rows = stack.arrangedSubviews
        guard !rows.isEmpty else { return 0 }
        let width = max(width, 1)
        wrapOptions(at: width)
        var total = stack.spacing * CGFloat(rows.count - 1)
        for row in rows {
            if let option = row as? AnswerOptionButton {
                total += option.size(forWidth: width).height
            } else if let note = row as? NSTextField, notes.contains(where: { $0 === note }) {
                var height = ceil(note.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height
                                  ?? note.intrinsicContentSize.height)
                if note.maximumNumberOfLines > 0 {
                    height = min(height, ceil(lineHeight * CGFloat(note.maximumNumberOfLines)))
                }
                total += height
            } else {
                total += ceil(row.fittingSize.height)
            }
        }
        return ceil(total)
    }

    /// Tells each option button the width it may wrap at. True when that changed one.
    @discardableResult
    private func wrapOptions(at width: CGFloat) -> Bool {
        guard width > 0 else { return false }
        var changed = false
        for button in optionButtons where abs(button.wrapWidth - width) > 0.5 {
            button.wrapWidth = width
            changed = true
        }
        return changed
    }

    /// An option's height follows the view's width: once that is known, the options wrap at it.
    override func layout() {
        super.layout()
        if wrapOptions(at: bounds.width) { super.layout() }
    }

    /// Draws again at the app's current zoom (a bar's fonts follow it), keeping the draft and the keyboard.
    func applyScale() {
        guard policy != nil else { return }
        let draft = writeInText
        let hadKeyboard = writeInHasKeyboard
        rebuild()
        writeInText = draft
        if hadKeyboard { focusWriteIn() }
        invalidateIntrinsicContentSize()
    }

    // MARK: Building

    /// Whether the Write-in field is being typed in.
    var writeInHasKeyboard: Bool {
        guard let field = writeInField, let editor = field.currentEditor() else { return false }
        return window?.firstResponder === editor
    }

    private var primaryColor: NSColor { style.isThemed ? Theme.foreground : .labelColor }
    private var secondaryColor: NSColor { style.isThemed ? Theme.secondaryText : .secondaryLabelColor }
    private var textFont: NSFont { .systemFont(ofSize: style.isThemed ? s(12) : 11.5) }
    private var smallFont: NSFont { .systemFont(ofSize: style.isThemed ? s(10.5) : 10.5) }
    /// One line of an option's label.
    private var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: textFont)) }

    private func rebuild() {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        optionButtons = []
        optionLabels = []
        moreOptionsLabel = nil
        writeInField = nil
        sendButton = nil
        skipButton = nil
        viewOnlyLabel = nil
        failureLabel = nil
        openPaneButton = nil
        notes = []
        guard let policy else { return }
        options = policy.options
        let live = acceptsAnswers

        if policy.canAnswer {
            for (offset, option) in policy.options.enumerated() {
                let pickable = live && option.canPick
                let button = AnswerOptionButton(title: optionTitle(option, enabled: pickable), tint: primaryColor,
                                                lineHeight: lineHeight, scale: style.isThemed ? s(1) : 1)
                button.target = self
                button.action = #selector(optionPressed(_:))
                button.tag = offset
                button.isEnabled = pickable
                button.toolTip = DiffText.display(option.label)
                button.setAccessibilityLabel("Answer: \(DiffText.display(option.label))")
                button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                if bounds.width > 0 { button.wrapWidth = bounds.width }
                add(button)
                optionButtons.append(button)
            }
        } else {
            for option in policy.options {
                // To read, not to press: it wraps as a button's title does.
                let label = NSTextField(wrappingLabelWithString: "")
                label.attributedStringValue = optionTitle(option, enabled: true)
                label.maximumNumberOfLines = AnswerOptionButton.maxLines
                label.cell?.truncatesLastVisibleLine = true
                label.isSelectable = false
                label.toolTip = DiffText.display(option.label)
                label.setAccessibilityLabel("Option: \(DiffText.display(option.label))")
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                add(label, fills: true)
                notes.append(label)
                optionLabels.append(label)
            }
        }

        if let more = policy.moreOptionsText {
            moreOptionsLabel = addNote(more, color: secondaryColor)
        }

        if policy.allowsWriteIn {
            let field = NSTextField()
            field.placeholderString = policy.writeInPlaceholder
            field.font = textFont
            field.controlSize = .small
            field.lineBreakMode = .byTruncatingTail
            field.cell?.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.delegate = self
            field.isEnabled = live
            field.setAccessibilityLabel("Write-in answer")
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let send = NSButton(title: "Send", target: self, action: #selector(sendPressed))
            send.bezelStyle = .rounded
            send.controlSize = .small
            send.isEnabled = live
            send.setAccessibilityLabel("Send write-in answer")
            send.setContentHuggingPriority(.required, for: .horizontal)
            let row = NSStackView(views: [field, send])
            row.orientation = .horizontal
            row.spacing = 6
            add(row, fills: true)
            writeInField = field
            sendButton = send
        }

        if policy.allowsSkip {
            let skip = NSButton(title: "Skip", target: self, action: #selector(skipPressed))
            skip.bezelStyle = .rounded
            skip.controlSize = .small
            skip.isEnabled = live
            skip.setAccessibilityLabel("Skip question")
            add(skip)
            skipButton = skip
        }

        if let text = policy.viewOnlyText {
            viewOnlyLabel = addNote(text, color: secondaryColor)
        }
        if let failure {
            failureLabel = addNote(failure.message, color: Theme.caution)
        }
        if !policy.canAnswer || failure?.offersOpenPane == true {
            // Not an answer: it sends nothing, so it stays on whatever the answer controls do.
            let open = NSButton(title: style.openPaneTitle, target: self, action: #selector(openPanePressed))
            open.bezelStyle = .rounded
            open.controlSize = .small
            open.setAccessibilityLabel(style.openPaneTitle)
            add(open)
            openPaneButton = open
        }
    }

    /// The option's words, sanitized, all of them kept: a leading "(Recommended) " is drawn smaller and
    /// dimmer, as a tag, and the rest as the title.
    private func optionTitle(_ option: AgentAnswerPolicy.Option, enabled: Bool) -> NSAttributedString {
        let whole = DiffText.display(option.label)
        let main = enabled ? primaryColor : NSColor.disabledControlTextColor
        let dim = enabled ? secondaryColor : NSColor.disabledControlTextColor
        let paragraph = NSMutableParagraphStyle()
        // Wrapping: a tail-truncating paragraph is one line however much room it has.
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .left
        let text = NSMutableAttributedString(string: whole, attributes: [.font: textFont, .foregroundColor: main, .paragraphStyle: paragraph])
        let title = DiffText.display(option.title)
        if option.tag != nil, whole.count > title.count, whole.hasSuffix(title) {
            let prefix = NSRange(location: 0, length: (whole as NSString).length - (title as NSString).length)
            text.addAttributes([.font: smallFont, .foregroundColor: dim], range: prefix)
        }
        return text
    }

    private func addNote(_ text: String, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = smallFont
        label.textColor = color
        label.isSelectable = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        add(label, fills: true)
        notes.append(label)
        return label
    }

    /// Adds a row: never wider than the view, and as wide as it when `fills`.
    private func add(_ view: NSView, fills: Bool = false) {
        stack.addArrangedSubview(view)
        if fills {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
    }

    // MARK: Presses

    @objc private func optionPressed(_ sender: NSButton) {
        guard acceptsAnswers, let id = policy?.questionID, options.indices.contains(sender.tag) else { return }
        let option = options[sender.tag]
        guard option.canPick else { return }
        onAnswer?(id, .option(option.index))
    }

    /// Sends what the Write-in field holds, trimmed; nothing when that is empty.
    @objc private func sendPressed() {
        guard acceptsAnswers, let policy, policy.allowsWriteIn, let id = policy.questionID else { return }
        let text = writeInText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onAnswer?(id, .text(text))
    }

    @objc private func skipPressed() {
        guard acceptsAnswers, let policy, policy.allowsSkip, let id = policy.questionID else { return }
        onAnswer?(id, .skip)
    }

    @objc private func openPanePressed() {
        onOpenPane?()
    }

    /// Return in the Write-in field sends it.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === writeInField else { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            sendPressed()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)), let onEscape {
            onEscape()
            return true
        }
        return false
    }
}
