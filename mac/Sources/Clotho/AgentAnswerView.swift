import AppKit
import ClothoKit

// The question an Antigravity agent's picker shows, as controls: one view for the menu bar's Needs you
// card, the Pane's answer bar and the Overview's Quick Look. It draws from an `AgentAnswerPolicy` and
// nothing else: a button or the Write-in field only where the policy allows one, the options as plain
// text otherwise. There is no Allow or Deny here: a picker question is answered, not permitted.
//
// With `agent.answer.steps` it draws the step the picker shows: a single-select step as buttons, a
// multi-select step as boxes to tick and a Submit button, and a step to finish in the terminal as plain
// text with Skip (where it may) and Open Pane. Ticks and a Write-in draft belong to one step: they go
// when the step changes.
//
// The view sends nothing itself and never retries. A press calls `onAnswer` once; whether it goes, and
// what comes of it, is the host's (`AppDelegate.answerQuestion`), which configures the view again.
//
// An option's words are what the user answers with, and an answer can't be taken back: a label too long
// for one line wraps, to `AnswerOptionButton.maxLines` lines, in every host.

/// One option of a picker question, to press: a button whose title wraps where it is too long for one
/// line (a system bezel draws one line only). It draws itself: a rounded fill and border in its tint.
/// Checkable (an option of a multi-select step), it draws a box before its title, and a press ticks it.
final class AnswerOptionButton: NSButton {
    /// The most lines an option's label takes before its last one ends in "…" (the tooltip has it all).
    static let maxLines = 3

    /// The option's words as drawn: wrapping, never tail-truncated to one line.
    private(set) var shownTitle = NSAttributedString()
    private var tint = NSColor.labelColor
    private var lineHeight: CGFloat = 15
    private var hInset: CGFloat = 8
    private var vInset: CGFloat = 3
    private var scale: CGFloat = 1

    /// Whether the option is ticked rather than sent by a press: it draws a box before its title, and is
    /// a checkbox to accessibility.
    private(set) var isCheckable = false

    /// Whether the box is ticked (checkable only).
    var isChecked = false {
        didSet {
            guard isChecked != oldValue else { return }
            needsDisplay = true
            if isCheckable { setAccessibilityValue(NSNumber(value: isChecked)) }
        }
    }

    /// The width the button may take, told by `AgentAnswerView` before it is measured; 0 until then.
    var wrapWidth: CGFloat = 0 {
        didSet {
            guard wrapWidth != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    init(title: NSAttributedString, tint: NSColor, lineHeight: CGFloat, scale: CGFloat, checkable: Bool = false) {
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryPushIn)
        focusRingType = .exterior
        isCheckable = checkable
        if checkable {
            setAccessibilityRole(.checkBox)
            setAccessibilityValue(NSNumber(value: false))
        }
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
        self.scale = scale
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

    /// The box's side, when checkable.
    private var boxSide: CGFloat { min(lineHeight, (12 * scale).rounded()) }

    /// What the box takes before the title, with the gap after it: 0 unless checkable.
    private var boxWidth: CGFloat { isCheckable ? boxSide + (6 * scale).rounded() : 0 }

    /// The size the button takes when it may be `limit` wide: its title's own width where that fits on
    /// one line, `limit` and as many lines as the title needs (to `maxLines`) where it doesn't. A
    /// checkable button's box is in it.
    func size(forWidth limit: CGFloat) -> NSSize {
        let natural = ceil(shownTitle.size().width) + 1
        let textWidth = max(1, min(natural, limit - hInset * 2 - boxWidth))
        return NSSize(width: ceil(textWidth + hInset * 2 + boxWidth), height: titleHeight(forWidth: textWidth) + vInset * 2)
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
        var textRect = bounds.insetBy(dx: hInset, dy: vInset)
        if isCheckable {
            drawBox()
            textRect.origin.x += boxWidth
            textRect.size.width = max(0, textRect.width - boxWidth)
        }
        shownTitle.draw(with: textRect, options: Self.drawing)
    }

    /// The box before a checkable option's title, on its first line: ticked, it is filled in the accent
    /// color with a check mark.
    private func drawBox() {
        let side = boxSide
        let lineTop = isFlipped ? vInset : bounds.height - vInset - lineHeight
        let box = NSRect(x: hInset, y: (lineTop + (lineHeight - side) / 2).rounded(), width: side, height: side)
        let shape = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        if isChecked {
            NSColor.controlAccentColor.withAlphaComponent(alpha).setFill()
            shape.fill()
            let mark = NSBezierPath()
            let (x, y, w, h) = (box.minX, box.minY, box.width, box.height)
            // Drawn the same way up in a flipped view and in one that isn't.
            let flipped = isFlipped
            func point(_ fx: CGFloat, _ fy: CGFloat) -> NSPoint {
                NSPoint(x: x + w * fx, y: flipped ? y + h * fy : y + h * (1 - fy))
            }
            mark.move(to: point(0.25, 0.52))
            mark.line(to: point(0.43, 0.70))
            mark.line(to: point(0.76, 0.30))
            mark.lineWidth = max(1.5, 1.5 * scale)
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            NSColor.white.withAlphaComponent(alpha).setStroke()
            mark.stroke()
        } else {
            tint.withAlphaComponent(isEnabled ? 0.55 : 0.2).setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

extension NSLayoutConstraint.Priority {
    /// For the far edges (trailing, bottom) of what a view pins inside itself when its host frames it by
    /// hand: just under required, so it holds against every content size and gives way, without a
    /// conflict, while the host has the view at no size (before its first layout, or out of sight).
    static let yieldingEdge = NSLayoutConstraint.Priority(999)
}

/// The Write-in field: it stops at the longest answer the daemon takes (`AgentAnswer.writeInLimit`),
/// whoever its delegate is (the menu bar's popover takes its own fields' delegate), so a Write-in is
/// never refused for its length.
final class WriteInField: NSTextField {
    /// What the field holds changed: typed, pasted, cut to the limit, or set.
    var onChange: (() -> Void)?

    override func textDidChange(_ notification: Notification) {
        clamp()
        super.textDidChange(notification)
        onChange?()
    }

    override var stringValue: String {
        get { super.stringValue }
        set {
            super.stringValue = AgentAnswer.clampedWriteIn(newValue).text
            onChange?()
        }
    }

    /// Cuts what is over the limit from just before the insertion point (the end of what was typed or
    /// pasted), and beeps. Not while an input method is still composing: its text isn't final.
    private func clamp() {
        guard let editor = currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
        let text = editor.string
        guard AgentAnswer.writeInLength(text) > AgentAnswer.writeInLimit else { return }
        let cut = AgentAnswer.clampedWriteIn(text, caret: editor.selectedRange().location)
        editor.string = cut.text
        editor.setSelectedRange(NSRange(location: cut.caret, length: 0))
        NSSound.beep()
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

    /// What the press answers (the question, and its step with `agent.answer.steps`) and the answer the
    /// user pressed. Called once per press.
    var onAnswer: ((AgentAnswerTarget, AgentAnswer) -> Void)?
    var onOpenPane: (() -> Void)?
    /// Esc in the Write-in field, for a host that gives the keyboard back (the Pane's answer bar).
    var onEscape: (() -> Void)?

    /// One per option, in the policy's order; empty when the question is view-only. Checkable (a box to
    /// tick) on a multi-select step.
    private(set) var optionButtons: [AnswerOptionButton] = []
    /// The options as plain text, one per option, when the question is view-only.
    private(set) var optionLabels: [NSTextField] = []
    /// "2 more options in the terminal".
    private(set) var moreOptionsLabel: NSTextField?
    private(set) var writeInField: NSTextField?
    /// "500/512", beside the Write-in field once its text is within `countShownWithin` of the limit.
    private(set) var writeInCountLabel: NSTextField?
    private(set) var sendButton: NSButton?
    private(set) var skipButton: NSButton?
    /// Submit ("Submit All Answers" on the last step of several): sends the ticked options of a
    /// multi-select step.
    private(set) var submitButton: NSButton?
    /// "Last question: your answer submits all answers.", above the controls of the last step of several.
    private(set) var submitsAllLabel: NSTextField?
    /// "To write your own answer, type it in the terminal.", where a step takes no Write-in from here.
    private(set) var writeInTerminalLabel: NSTextField?
    /// Why a step's options can only be read here (an option is already ticked in the terminal, or the
    /// Pane is too short to show them all), with Skip where it may.
    private(set) var skipOnlyLabel: NSTextField?
    /// "Answer in the terminal", "Sending your answer…" or "Answered. Waiting for Antigravity."
    private(set) var viewOnlyLabel: NSTextField?
    private(set) var failureLabel: NSTextField?
    /// "The Write-in can't be sent from here…", while the Write-in is refused and the failure shown is
    /// about something else (or gone).
    private(set) var writeInRefusedLabel: NSTextField?
    /// "Open Pane" ("Go to Terminal" in a bar): for a view-only question, and beside a failure that offers it.
    private(set) var openPaneButton: NSButton?

    private(set) var policy: AgentAnswerPolicy?
    private(set) var isEnabled = true
    private(set) var isSending = false
    private(set) var failure: AgentAnswerFailure?
    private(set) var style: Style = .card
    private(set) var agentName = ""

    /// The options of a multi-select step ticked here, by their place in the picker (from 1). Kept across
    /// redraws (`rebuild` makes every control again) while the step is the same, dropped when it changes.
    private(set) var ticked: Set<Int> = []

    private let stack = NSStackView()
    private var options: [AgentAnswerPolicy.Option] = []
    /// The wrapping lines (the notes, and a view-only question's options), measured at the view's width.
    private var notes: [NSTextField] = []

    /// What the Write-in field holds: a host that builds a new view for the same question carries it over.
    var writeInText: String {
        get { writeInField?.stringValue ?? "" }
        set { writeInField?.stringValue = newValue }
    }

    /// Whether answers are taken now: the host allows it, no answer is on its way, and the question
    /// isn't over (`stale`). After any other refusal the user may press again. Which controls take a
    /// press is the policy's: a way the daemon refused for this question is off, the others stay on.
    var acceptsAnswers: Bool {
        isEnabled && !isSending && failure?.locksQuestion != true && policy?.canAnswer == true && policy?.answerTarget != nil
    }

    /// How near the limit the Write-in's count shows.
    static let countShownWithin = 32

    /// The Write-in field had the keyboard when a redraw turned it off (the host's settle, an answer on
    /// its way): it gets the keyboard back when it is on again, unless the user took it elsewhere.
    private var keyboardOwed = false
    /// Where the insertion point was in the Write-in field when it last had the keyboard.
    private var writeInSelection: NSRange?

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // The far edges give way: a host that frames the view by hand (the Pane's answer bar) has it at
        // no size before its first layout, and at less than its rows need while it is out of sight. The
        // rows keep their own sizes then and the view clips nothing it shows.
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        trailing.priority = .yieldingEdge
        bottom.priority = .yieldingEdge
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailing,
            bottom,
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Draws `policy`. `enabled` false or `sending` true turns every answer control off; so does a
    /// `stale` failure. A Write-in draft, the ticks and the keyboard stay while the question (and its
    /// step) is the same, and go when it changes: a field that is turned off while it is typed in takes
    /// the keyboard again when it is back on.
    func configure(policy: AgentAnswerPolicy, enabled: Bool, sending: Bool, failure: AgentAnswerFailure?, style: Style,
                   agentName: String) {
        if self.policy == policy, isEnabled == enabled, isSending == sending, self.failure == failure, self.style == style,
           self.agentName == agentName {
            return
        }
        let sameQuestion = self.policy != nil && self.policy?.answerTarget == policy.answerTarget
        let draft = sameQuestion ? writeInText : ""
        if !sameQuestion {
            keyboardOwed = false
            writeInSelection = nil
            ticked = []
        }
        let wantsKeyboard = sameQuestion && claimKeyboard()

        self.policy = policy
        isEnabled = enabled
        isSending = sending
        self.failure = failure
        self.style = style
        self.agentName = agentName
        rebuild()

        writeInText = draft
        giveKeyboardBack(wantsKeyboard)
        let position = policy.positionText.map { ", \($0)" } ?? ""
        let question = DiffText.display(policy.prompt)
        setAccessibilityLabel("\(DiffText.display(agentName)) asks\(position)\(question.isEmpty ? "" : ": \(question)")")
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
        let wantsKeyboard = claimKeyboard()
        rebuild()
        writeInText = draft
        giveKeyboardBack(wantsKeyboard)
        invalidateIntrinsicContentSize()
    }

    /// Whether the keyboard belongs in the Write-in field across a redraw: it is typed in now, or it was
    /// when a redraw turned it off and nothing else has taken the keyboard since. Remembers where the
    /// insertion point is. Call before `rebuild`.
    private func claimKeyboard() -> Bool {
        if writeInHasKeyboard {
            writeInSelection = writeInField?.currentEditor()?.selectedRange
            return true
        }
        guard keyboardOwed, let window else { return keyboardOwed }
        // A field taken out of the window leaves the keyboard with the window itself. Anything else
        // holding it is the user's choice.
        if window.firstResponder == nil || window.firstResponder === window { return true }
        keyboardOwed = false
        return false
    }

    /// After `rebuild`: gives the keyboard to the new Write-in field with the insertion point where it
    /// was (a field that takes the keyboard selects all it holds, and the next key would replace the
    /// draft), or remembers that it is owed while the field is off.
    private func giveKeyboardBack(_ wanted: Bool) {
        guard wanted else { return }
        guard writeInField != nil else {
            keyboardOwed = false
            return
        }
        guard focusWriteIn() else {
            keyboardOwed = true
            return
        }
        keyboardOwed = false
        guard let editor = writeInField?.currentEditor() else { return }
        let length = (editor.string as NSString).length
        let wantedRange = writeInSelection ?? NSRange(location: length, length: 0)
        let location = min(wantedRange.location, length)
        editor.selectedRange = NSRange(location: location, length: min(wantedRange.length, length - location))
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
        writeInCountLabel = nil
        writeInRefusedLabel = nil
        sendButton = nil
        skipButton = nil
        submitButton = nil
        submitsAllLabel = nil
        writeInTerminalLabel = nil
        skipOnlyLabel = nil
        viewOnlyLabel = nil
        failureLabel = nil
        openPaneButton = nil
        notes = []
        guard let policy else { return }
        options = policy.options
        let live = acceptsAnswers
        // A multi-select step (`agent.answer.steps`) is answered with boxes and Submit; one whose options
        // can only be read here (skip-only) and one with no way to submit shows them as text.
        let checkable = policy.isMultiSelect && policy.target != nil
        let pressable = policy.canAnswer && !policy.optionsReadOnly && (!checkable || policy.allowsSubmit)
        ticked = ticked.filter { index in options.contains { $0.index == index && $0.canPick } }

        if policy.canAnswer, policy.submitsAll, let text = policy.submitsAllText {
            submitsAllLabel = addNote(text, color: secondaryColor)
        }

        if pressable {
            for (offset, option) in policy.options.enumerated() {
                let pickable = live && option.canPick
                let button = AnswerOptionButton(title: optionTitle(option, enabled: pickable), tint: primaryColor,
                                                lineHeight: lineHeight, scale: style.isThemed ? s(1) : 1, checkable: checkable)
                button.target = self
                button.action = #selector(optionPressed(_:))
                button.tag = offset
                button.isEnabled = pickable
                button.isChecked = checkable && ticked.contains(option.index)
                button.toolTip = DiffText.display(option.label)
                button.setAccessibilityLabel(checkable ? DiffText.display(option.label) : "Answer: \(DiffText.display(option.label))")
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

        if pressable, checkable {
            let submit = NSButton(title: policy.submitTitle, target: self, action: #selector(submitPressed))
            submit.bezelStyle = .rounded
            submit.controlSize = .small
            submit.setAccessibilityLabel(policy.submitTitle)
            add(submit)
            submitButton = submit
            updateSubmit()
        }

        if policy.optionsReadOnly, let text = policy.skipOnlyText {
            skipOnlyLabel = addNote(text, color: secondaryColor)
        }

        if policy.allowsWriteIn, !checkable {
            // Off alone, with the options and Skip still on, once the daemon refused a Write-in for
            // this question.
            let takesWriteIn = live && policy.canSendWriteIn
            let field = WriteInField()
            field.onChange = { [weak self] in self?.updateWriteInCount() }
            field.placeholderString = policy.writeInPlaceholder
            field.font = textFont
            field.controlSize = .small
            field.lineBreakMode = .byTruncatingTail
            field.cell?.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.delegate = self
            field.isEnabled = takesWriteIn
            if !policy.canSendWriteIn { field.toolTip = policy.writeInRefusedText }
            field.setAccessibilityLabel("Write-in answer")
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let send = NSButton(title: "Send", target: self, action: #selector(sendPressed))
            send.bezelStyle = .rounded
            send.controlSize = .small
            send.isEnabled = takesWriteIn
            send.setAccessibilityLabel("Send write-in answer")
            send.setContentHuggingPriority(.required, for: .horizontal)
            // The count sits in the row, between the field and Send: showing it moves nothing else.
            let count = NSTextField(labelWithString: "")
            count.font = .monospacedDigitSystemFont(ofSize: smallFont.pointSize, weight: .regular)
            count.textColor = secondaryColor
            count.isHidden = true
            count.setContentHuggingPriority(.required, for: .horizontal)
            count.setContentCompressionResistancePriority(.required, for: .horizontal)
            let row = NSStackView(views: [field, count, send])
            row.orientation = .horizontal
            row.spacing = 6
            add(row, fills: true)
            writeInField = field
            writeInCountLabel = count
            sendButton = send
        } else if pressable, let text = policy.writeInTerminalText {
            // A step that takes no Write-in from here: where to write one instead.
            writeInTerminalLabel = addNote(text, color: secondaryColor)
        }

        if policy.allowsSkip {
            let skip = NSButton(title: "Skip", target: self, action: #selector(skipPressed))
            skip.bezelStyle = .rounded
            skip.controlSize = .small
            skip.isEnabled = live && policy.canSkip
            skip.setAccessibilityLabel("Skip question")
            add(skip)
            skipButton = skip
        }

        if let text = policy.viewOnlyText {
            viewOnlyLabel = addNote(text, color: secondaryColor)
        }
        if let failure {
            failureLabel = addNote(policy.failureText(failure), color: Theme.caution)
        }
        if policy.allowsWriteIn, !checkable, !policy.canSendWriteIn, failure != .unsupported {
            // The refusal's own words are gone (another answer began since): the field still says why it is off.
            writeInRefusedLabel = addNote(policy.writeInRefusedText, color: secondaryColor)
        }
        // Without steps every view-only question offers the Pane, as in 1.0.31. With them, only where it is
        // answered in the terminal: not between the steps of an answer from here.
        let answeredThere = policy.stepIndex == nil ? !policy.canAnswer : policy.answersInTerminal || policy.optionsReadOnly
        if answeredThere || failure?.offersOpenPane == true {
            // Not an answer: it sends nothing, so it stays on whatever the answer controls do.
            let open = NSButton(title: style.openPaneTitle, target: self, action: #selector(openPanePressed))
            open.bezelStyle = .rounded
            open.controlSize = .small
            open.setAccessibilityLabel(style.openPaneTitle)
            add(open)
            openPaneButton = open
        }
    }

    /// Submit takes a press once an option is ticked, while answers are taken.
    private func updateSubmit() {
        guard let submit = submitButton else { return }
        submit.isEnabled = acceptsAnswers && policy?.canSubmit == true && !ticked.isEmpty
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

    /// Shows how much of the limit the Write-in has used, once it is near it; hidden before that.
    private func updateWriteInCount() {
        guard let label = writeInCountLabel, let field = writeInField else { return }
        let length = AgentAnswer.writeInLength(field.stringValue)
        let limit = AgentAnswer.writeInLimit
        let shows = length >= limit - Self.countShownWithin
        if shows {
            label.stringValue = "\(length)/\(limit)"
            label.textColor = length >= limit ? Theme.caution : secondaryColor
            label.toolTip = "A Write-in takes up to \(limit) characters."
            label.setAccessibilityLabel("\(length) of \(limit) characters")
        }
        if label.isHidden == shows { label.isHidden = !shows }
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
        guard acceptsAnswers, let target = policy?.answerTarget, options.indices.contains(sender.tag) else { return }
        let option = options[sender.tag]
        guard option.canPick else { return }
        if let box = sender as? AnswerOptionButton, box.isCheckable {
            // A tick sends nothing: Submit does.
            if ticked.contains(option.index) { ticked.remove(option.index) } else { ticked.insert(option.index) }
            box.isChecked = ticked.contains(option.index)
            updateSubmit()
            return
        }
        onAnswer?(target, .option(option.index))
    }

    /// Sends the ticked options of a multi-select step, in the picker's order.
    @objc private func submitPressed() {
        guard acceptsAnswers, let policy, policy.canSubmit, let target = policy.answerTarget, !ticked.isEmpty else { return }
        onAnswer?(target, .options(ticked.sorted()))
    }

    @objc private func sendPressed() {
        sendWriteIn()
    }

    /// Sends what the Write-in field holds, cleaned as the daemon cleans it (`AgentAnswer.cleanedWriteIn`:
    /// control characters become spaces, the ends are trimmed); nothing when that leaves nothing, or
    /// when it is over `AgentAnswer.writeInLimit` (the field stops there, but an input method's text,
    /// mid-word, can be over it: it isn't sent cut). What Send and Return both do, in every host.
    /// Returns whether it went to `onAnswer`.
    @discardableResult
    func sendWriteIn() -> Bool {
        guard acceptsAnswers, writeInField != nil, let policy, policy.canSendWriteIn, let target = policy.answerTarget else {
            return false
        }
        guard let text = AgentAnswer.cleanedWriteIn(writeInText),
              AgentAnswer.writeInLength(text) <= AgentAnswer.writeInLimit else { return false }
        onAnswer?(target, .text(text))
        return true
    }

    @objc private func skipPressed() {
        guard acceptsAnswers, let policy, policy.canSkip, let target = policy.answerTarget else { return }
        onAnswer?(target, .skip)
    }

    @objc private func openPanePressed() {
        onOpenPane?()
    }

    /// Return in the Write-in field sends it.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === writeInField else { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            sendWriteIn()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)), let onEscape {
            onEscape()
            return true
        }
        return false
    }
}
