import ClothoKit
import SwiftUI
import UIKit

/// The question an Antigravity agent's picker shows, with what can be pressed to answer it
/// (`agent.answer`, clothod 0.1.40). The same panel on every surface that answers the question: the
/// Pane's bar, the Briefing's bar and the triage deck. The Agents rows (the iPad's sidebar too) only show
/// the question, as their summary, and open the Pane.
///
/// It draws from `connection.answers.policy(for:pane:)` and nothing else: a button or the field only
/// where the policy allows it, the options as plain text otherwise.
///
/// With `agent.answer.steps` (clothod 0.1.41) it draws the step the picker shows, a step at a time:
/// "Question 2 of 3" above it, a single-select step as buttons, a multi-select step as boxes to tick and
/// a Submit button ("Submit All Answers" on the last of several), and a step to finish in the terminal as
/// plain text with Skip (where it may) and Open Pane. A tick sends nothing; Submit sends the ticked options
/// together. Ticks and a Write-in draft belong to one step (the question's id and `stepIndex`): they go
/// when it changes, and survive the moment between two steps.
///
/// One press is one `connection.answers.answer(pane:target:_:)`, for the step the controls were drawn
/// from; nothing here sends twice or retries. The only second send is the center's own, once, after the
/// daemon said `busy`. A newly shown step takes no press for the settle delay (`DecisionGuard`, keyed by
/// the target's `settleID`, so each step settles on its own), so a press meant for what was there before
/// can't answer it.
///
/// What a press comes to never moves what can be pressed: see `body`.
struct AgentAnswerPanel: View {
    /// Where the panel sits. Only spacing and fonts differ, and the bar scrolls its question.
    enum Style {
        /// The Pane's bar and the Briefing's bar: tight, at most `barMaxHeight` tall (more where the Pane
        /// has the room, less where the height is short), with Submit, Skip and the status line always
        /// pinned under the question as it scrolls.
        case bar
        /// The triage deck's card.
        case deck
    }

    let info: AgentInfo
    let pane: PaneID
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var answers: AgentAnswerCenter
    @ObservedObject private var store: ModelStore
    /// "<machine>/<pane>": another Pane's question starts its own settle.
    let scopeKey: String
    let style: Style
    /// Opens the Pane; nil where the panel already sits in it.
    let onOpenPane: (() -> Void)?

    @StateObject private var guardModel = DecisionGuardModel()
    @State private var writeIn = ""
    /// The options ticked on a multi-select step, by their `index`. Nothing is sent until Submit.
    @State private var ticked: Set<Int> = []
    /// The step the Write-in's text and the ticks are for (`draftKey`).
    @State private var writeInQuestion: String?
    /// Whether the Write-in field has the keyboard.
    @State private var writeInFocused = false
    /// The step as it was last drawn while it took an answer (`drawn`).
    @State private var lastAnswerable: AgentAnswerPolicy?
    /// Counts the steps shown: a new one starts the bar's question at its top.
    @State private var stepsShown = 0
    @State private var contentHeight: CGFloat = 0
    /// Where the bottom of the bar's question is, from the top of what shows of it: at most the scrolling
    /// part's height once it is scrolled to its end.
    @State private var contentBottom: CGFloat = 0
    /// How tall what sits under the question is (`actions`).
    @State private var actionsHeight: CGFloat = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    /// How tall the bar's panel grows before its question scrolls (as the structured question's bar), at
    /// the usual text size: the scrolling part's least (`barMinScroll`) and what sits under it fit. At a
    /// large text size the scrolling part keeps its least and the panel grows past this.
    static let barMaxHeight: CGFloat = 280
    /// The same where the Pane has the room (a regular width and height).
    static let barMaxHeightRoomy: CGFloat = 400
    /// The same where the height is short (a compact height, as an iPhone held sideways): the bar stays under
    /// the navigation bar, with a few of the terminal's lines above it. A hard limit there, at every text
    /// size: the bar's text stops growing at `barLargestType`.
    static let barMaxHeightShort: CGFloat = 220
    /// The least the question scrolls in, however much sits under it: enough to show an option and
    /// part of the next.
    static let barMinScroll: CGFloat = 170
    /// The same where the height is short: one option. What sits under the question takes its room from
    /// the question, so all of it stays in view within `barMaxHeightShort`.
    static let barMinScrollShort: CGFloat = 44
    /// The largest text size the bar draws at (Accessibility L): at it, the question's first option,
    /// Submit and Skip, and a status line of three lines still fit in `barMaxHeightShort`. Larger sizes
    /// (Accessibility XL to XXXL) draw the bar at this one. The deck's card scrolls, and takes every size.
    static let barLargestType = DynamicTypeSize.accessibility2
    /// The status line's least number of lines, and its most: it is as tall as the longest refusal's words
    /// (`AgentAnswerFailure.notShowing`) take at its width, within these.
    static let noteLeastLines = 2
    static let noteMostLines = 3
    /// The Write-in's count shows once this few characters are left.
    static let countShownWithin = 50

    init(info: AgentInfo, pane: PaneID, connection: MachineConnection, scopeKey: String, style: Style,
         onOpenPane: (() -> Void)? = nil) {
        self.info = info
        self.pane = pane
        self.connection = connection
        self.answers = connection.answers
        self.store = connection.store
        self.scopeKey = scopeKey
        self.style = style
        self.onOpenPane = onOpenPane
    }

    private var policy: AgentAnswerPolicy? { answers.policy(for: info, pane: pane) }

    /// "n/512" once a Write-in is within `countShownWithin` of the limit; nil before that.
    static func writeInCountText(_ text: String) -> String? {
        let length = AgentAnswer.writeInLength(text)
        guard length >= AgentAnswer.writeInLimit - countShownWithin else { return nil }
        return "\(length)/\(AgentAnswer.writeInLimit)"
    }

    /// Whether the Pane is where this question is answered (Open Pane): every view-only reason but an
    /// answer of ours that is on its way or went and a page that is changing, and a step that takes only
    /// Skip from here.
    static func answersInTerminal(_ policy: AgentAnswerPolicy) -> Bool {
        policy.answersInTerminal || policy.optionsReadOnly
    }

    /// What the settle guard is keyed by: the step drawn (`AgentAnswerTarget.settleID`), so each new step
    /// settles on its own, and so does the question again once a step that was there goes.
    private static func guardID(_ policy: AgentAnswerPolicy) -> String? { policy.answerTarget?.settleID }

    /// The step a Write-in draft and the ticks belong to: the question's id and the step drawn (or the
    /// last shown, between two steps). Nil without a question.
    static func draftKey(_ policy: AgentAnswerPolicy) -> String? {
        policy.questionID.map { id in policy.stepIndex.map { "\(id)#\($0)" } ?? id }
    }

    /// What the question and its controls are drawn from: `policy`, or, while the step it shows takes no
    /// answer (one is on its way or went, the page is changing, the daemon took the question back), that
    /// step as it was last drawn while it took one, with every control off. So an answer going, coming back
    /// refused or going through leaves every option, box, the Write-in, Submit and Skip where they were,
    /// and they come and go only with another step. A step that never took an answer here is drawn as it is.
    static func drawn(_ policy: AgentAnswerPolicy, lastAnswerable: AgentAnswerPolicy?) -> AgentAnswerPolicy {
        guard !policy.canAnswer, let kept = lastAnswerable, let key = draftKey(kept),
              (draftKey(policy) ?? key) == key else { return policy }
        return kept
    }

    private var settleDelay: TimeInterval { FakeAgents.answerSettle ?? DecisionGuard.defaultSettleDelay }

    private var spacing: CGFloat { style == .deck ? 10 : 6 }
    private var controlHeight: CGFloat { style == .bar ? 40 : 44 }

    // THE RULE, on every surface (the Pane's bar, the Briefing's bar, the deck's card), at every size and
    // text size: between a press and the next step, nothing that can be pressed moves. Sending, a refusal
    // (whatever its words), the center's retry and "answer sent" change only the status line's words and
    // which controls take a press. So:
    // - The question and its controls are drawn from the step as it last took an answer (`drawn`), off.
    // - Under them there is always the same thing: Submit and Skip side by side where the step has them,
    //   then the status line (`AgentAnswerStatusLine`; the deck's card pins it under the card, so it is in
    //   view however the card is scrolled). The status line is always there, as tall as the longest refusal's
    //   words at its width (two to three lines) whether it says anything or not; longer words are cut and
    //   shown whole with a tap. Open Pane has its place at its end wherever the panel offers it, shown or not.
    // - So the panel is as tall before a press as after it: the bar, pinned to the bottom of the screen,
    //   keeps its top, and the question's scrolling part keeps its height and where it is scrolled to.
    // - The Write-in keeps the keyboard while an answer is on its way and after it (taking no typing while
    //   the controls are off), so the keyboard doesn't move the bar either; it goes back to the terminal
    //   with the next step.
    // - Outside the panel, the bar's Resolve sits above it (`InPaneAgentBar`), where its coming and going
    //   moves nothing of the panel.
    var body: some View {
        if let policy = policy {
            let drawn = Self.drawn(policy, lastAnswerable: lastAnswerable)
            Group {
                if style == .bar {
                    // Only the question and its options scroll. Submit, Skip and the status line sit under them,
                    // always in view, and take their room from the question.
                    VStack(alignment: .leading, spacing: spacing) {
                        ScrollViewReader { scroll in
                            ScrollView {
                                VStack(alignment: .leading, spacing: spacing) {
                                    question(policy, drawn: drawn)
                                    fakeLog
                                }
                                .id(Self.topID)
                                .background(GeometryReader { proxy in
                                    Color.clear
                                        .preference(key: AnswerPanelHeightKey.self, value: proxy.size.height)
                                        .preference(key: AnswerPanelBottomKey.self,
                                                    value: proxy.frame(in: .named(Self.scrollSpace)).maxY)
                                })
                            }
                            .coordinateSpace(.named(Self.scrollSpace))
                            .scrollBounceBehavior(.basedOnSize)
                            .scrollIndicatorsFlash(onAppear: true)
                            .scrollIndicatorsFlash(trigger: stepsShown)
                            .frame(height: scrollHeight)
                            // Words cut at the fold fade out, so the bar reads as one that scrolls.
                            .mask { AnswerPanelFold(fades: fades) }
                            .accessibilityIdentifier("answerPanelScroll")
                            .onChange(of: stepsShown) { _, _ in
                                // Another step starts at its top: its position and its question first.
                                scroll.scrollTo(Self.topID, anchor: .top)
                            }
                        }
                        actions(policy, drawn: drawn)
                            .background(GeometryReader { proxy in
                                Color.clear.preference(key: AnswerActionsHeightKey.self, value: proxy.size.height)
                            })
                    }
                    .onPreferenceChange(AnswerPanelHeightKey.self) { contentHeight = $0 }
                    .onPreferenceChange(AnswerPanelBottomKey.self) { contentBottom = $0 }
                    .onPreferenceChange(AnswerActionsHeightKey.self) { actionsHeight = $0 }
                } else {
                    VStack(alignment: .leading, spacing: spacing) {
                        question(policy, drawn: drawn)
                        actions(policy, drawn: drawn)
                        fakeLog
                    }
                }
            }
            .dynamicTypeSize(style == .bar ? ...Self.barLargestType : ...DynamicTypeSize.accessibility5)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(policy.positionText.map { "Agent question, \($0)" } ?? "Agent question")
            .accessibilityIdentifier("agentAnswerPanel")
            .onAppear {
                writeInQuestion = Self.draftKey(policy)
                if policy.canAnswer { lastAnswerable = policy }
                syncGuard(policy)
            }
            .onChange(of: self.policy) { _, now in
                if let now, now.canAnswer { lastAnswerable = now }
            }
            .onChange(of: "\(scopeKey)|\(Self.guardID(policy) ?? "")|\(Self.draftKey(policy) ?? "")") { _, _ in
                // Another question, or another step of it: what was typed or ticked for the last one isn't
                // an answer to this one, and the keyboard the Write-in kept goes back to the terminal. The
                // moment between two steps (no step, the same `stepIndex`) keeps all of it.
                if let key = Self.draftKey(policy), key != writeInQuestion {
                    writeInQuestion = key
                    writeIn = ""
                    ticked = []
                    stepsShown += 1
                    if writeInFocused { leaveWriteIn() }
                }
                // Each step settles on its own: id#1, then id between the steps, then id#2 each re-arm.
                syncGuard(policy)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { guardModel.becameActive(settleDelay: settleDelay) }
            }
        }
    }

    private static let topID = "answerTop"
    /// The bar's scrolling question, as a coordinate space: where its content's bottom is says whether it
    /// is scrolled to its end, on every iOS the app runs on.
    private static let scrollSpace = "answerPanelScrollSpace"

    /// How tall the bar's whole panel grows before its question scrolls: more where the Pane has the room
    /// (a regular width and height, as the iPad's), less where the height is short.
    private var barLimit: CGFloat {
        if verticalSizeClass == .compact { return Self.barMaxHeightShort }
        return horizontalSizeClass == .regular && verticalSizeClass == .regular ? Self.barMaxHeightRoomy : Self.barMaxHeight
    }

    /// The least the question scrolls in: less where the height is short, so the panel stays within its
    /// limit there.
    private var minScroll: CGFloat { verticalSizeClass == .compact ? Self.barMinScrollShort : Self.barMinScroll }

    /// The scrolling part's height in the bar: all of the question while it fits, else what the limit
    /// leaves beside what sits under it (always pinned there), and never under `minScroll`. Neither the
    /// question drawn nor what sits under it changes height between a press and the next step, so neither
    /// does this.
    private var scrollHeight: CGFloat {
        min(max(contentHeight, 44), max(barLimit - actionsHeight - spacing, minScroll))
    }

    /// Whether the fold fades: the question runs past it, and it isn't scrolled to its end (its bottom,
    /// measured in the scrolling part's own coordinate space, lies below what shows).
    private var fades: Bool {
        contentHeight > scrollHeight + 1 && contentBottom > scrollHeight + 2
    }

    private func syncGuard(_ policy: AgentAnswerPolicy) {
        guardModel.sync(requestID: Self.guardID(policy), scopeKey: scopeKey, settleDelay: settleDelay)
    }

    /// Whether the panel's controls take a press at all: not without a question to answer, not while it
    /// takes no answer (`drawn` may still show its controls), not after `stale` (the question is over), not
    /// while an answer is on its way, and not inside the settle. Each control has its own rule on top.
    private func controlsOn(_ policy: AgentAnswerPolicy) -> Bool {
        policy.canAnswer && policy.answerTarget != nil
            && answers.failure(for: pane)?.locksQuestion != true && !answers.isSending(pane)
            && guardModel.canDecide(requestID: Self.guardID(policy))
    }

    /// Whether the step's options are boxes to tick and Submit (a multi-select step, with
    /// `agent.answer.steps`).
    private static func checkable(_ policy: AgentAnswerPolicy) -> Bool {
        policy.isMultiSelect && policy.target != nil
    }

    /// Whether the options take a press (a send, or a tick): a step that takes only Skip, and a
    /// multi-select step with no way to submit, show them as text.
    private static func pressable(_ policy: AgentAnswerPolicy) -> Bool {
        policy.canAnswer && !policy.optionsReadOnly && (!checkable(policy) || policy.allowsSubmit)
    }

    /// Whether the step takes Submit: a multi-select step whose boxes can be ticked.
    private static func submits(_ policy: AgentAnswerPolicy) -> Bool { pressable(policy) && checkable(policy) }

    /// The ticked options that the step still lets be picked.
    private func ticks(_ policy: AgentAnswerPolicy) -> Set<Int> {
        ticked.filter { index in policy.options.contains { $0.index == index && $0.canPick } }
    }

    private func caption(_ text: String, id: String, weight: Font.Weight = .regular) -> some View {
        Text(text)
            .font(.caption.weight(weight))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    /// The step's question and its options, and what is said about them: what scrolls in the bar. Drawn
    /// from `drawn`; whether a control takes a press, from `policy`.
    @ViewBuilder
    private func question(_ policy: AgentAnswerPolicy, drawn: AgentAnswerPolicy) -> some View {
        let on = controlsOn(policy)
        let checkable = Self.checkable(drawn)
        let pressable = Self.pressable(drawn)
        let checked = ticks(drawn)
        VStack(alignment: .leading, spacing: spacing) {
            if let position = drawn.positionText {
                caption(position, id: "answerPosition", weight: .semibold)
            }

            // Empty for a step past the questions listed: its position is all there is to say.
            if !drawn.prompt.isEmpty {
                Text(DiffText.display(drawn.prompt))
                    .font(style == .deck ? .body.weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("answerPrompt")
            }

            if drawn.canAnswer, drawn.submitsAll, let text = drawn.submitsAllText {
                caption(text, id: "answerSubmitsAll")
            }

            if pressable {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(drawn.options) { option in
                        if checkable {
                            checkRow(option, ticked: checked.contains(option.index), on: on)
                        } else {
                            optionButton(option, on: on)
                        }
                    }
                }
                if let more = drawn.moreOptionsText {
                    caption(more, id: "answerMoreOptions")
                }
            } else {
                AgentAnswerOptionsList(policy: drawn)
            }

            if drawn.optionsReadOnly, let text = drawn.skipOnlyText {
                caption(text, id: "answerSkipOnly")
            }

            if drawn.allowsWriteIn, !checkable {
                writeInRow(drawn, on: on && policy.canSendWriteIn)
            } else if pressable, let text = drawn.writeInTerminalText {
                // A step that takes no Write-in from here: where to write one instead.
                caption(text, id: "answerWriteInTerminal")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What sits under the question, the same on every surface and at every size: Submit and Skip Question
    /// side by side where the step has them, then the status line (`AgentAnswerStatusLine`), always there and
    /// always as tall. In the bar all of it is pinned under the question as that scrolls; the deck's card pins
    /// the status line under the card.
    private func actions(_ policy: AgentAnswerPolicy, drawn: AgentAnswerPolicy) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            if Self.submits(drawn) || drawn.allowsSkip {
                // As tall as the tallest one's words, where a large text size wraps them.
                HStack(alignment: .top, spacing: 8) { actionButtons(policy, drawn: drawn) }
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The deck's card pins it under the card, where it is always in view (`TriageDeckCardView`).
            if style == .bar { statusLine }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusLine: some View {
        AgentAnswerStatusLine(info: info, pane: pane, connection: connection, style: style, onOpenPane: onOpenPane)
    }

    /// Submit and Skip Question, where the step drawn has them.
    @ViewBuilder
    private func actionButtons(_ policy: AgentAnswerPolicy, drawn: AgentAnswerPolicy) -> some View {
        let on = controlsOn(policy)
        if Self.submits(drawn) {
            Button {
                submit()
            } label: {
                actionLabel(Text(drawn.submitTitle))
            }
            .buttonStyle(TriageActionButtonStyle(fill: .accentColor, text: .white))
            .disabled(!(on && policy.canSubmit && !ticks(policy).isEmpty))
            .accessibilityIdentifier("answerSubmit")
        }

        if drawn.allowsSkip {
            Button {
                press(.skip)
            } label: {
                actionLabel(Text("Skip Question"))
            }
            .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
            .disabled(!(on && policy.canSkip))
            .accessibilityIdentifier("answerSkip")
        }
    }

    /// A button's words, as wide as it is offered and at least a control tall. Words a large text size
    /// wraps stay centered, and both buttons are as tall as the row.
    private func actionLabel(_ label: some View) -> some View {
        label
            .multilineTextAlignment(.center)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: controlHeight, maxHeight: .infinity)
    }

    /// What the made-up sender was told (`fakeAnswerLog`, DEBUG and `-FakeAgentAnswer` only), for the UI
    /// tests to read: at the end of the bar's scrolling question, so it takes no room from what is pinned
    /// under it. One line, there before the first send too, so a send moves nothing.
    @ViewBuilder
    private var fakeLog: some View {
        #if DEBUG
        if FakeAgents.answerScenario != nil {
            if let sent = connection.fakeAnswerLog {
                Text(sent)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .accessibilityIdentifier("fakeAnswerLog")
            } else {
                Text(" ")
                    .font(.caption2.monospaced())
                    .accessibilityHidden(true)
            }
        }
        #endif
    }

    private func optionButton(_ option: AgentAnswerPolicy.Option, on: Bool) -> some View {
        let enabled = on && option.canPick
        return Button {
            press(.option(option.index))
        } label: {
            AgentAnswerOptionLabel(option: option)
                // As tall as its wrapped words, whatever its container offers.
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, style == .bar ? 8 : 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : (guardModel.isSettling ? 0.65 : 0.5))
        .accessibilityLabel(AgentAnswerOptionLabel.spoken(option))
        .accessibilityIdentifier("answerOption-\(option.index)")
    }

    /// One option of a multi-select step: a box before its words, as tall and filled as an option
    /// button. A tap ticks it or clears it; nothing is sent until Submit.
    private func checkRow(_ option: AgentAnswerPolicy.Option, ticked isTicked: Bool, on: Bool) -> some View {
        let enabled = on && option.canPick
        return Button {
            toggle(option)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: isTicked ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(isTicked ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                AgentAnswerOptionLabel(option: option)
            }
            // As tall as its wrapped words, whatever its container offers.
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, style == .bar ? 8 : 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : (guardModel.isSettling ? 0.65 : 0.5))
        .accessibilityLabel(AgentAnswerOptionLabel.spoken(option))
        .accessibilityValue(isTicked ? "checked" : "unchecked")
        .accessibilityAddTraits(isTicked ? .isSelected : [])
        .accessibilityIdentifier("answerOption-\(option.index)")
    }

    private func writeInRow(_ policy: AgentAnswerPolicy, on: Bool) -> some View {
        let trimmed = writeIn.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 8) {
            AnswerWriteInField(text: $writeIn, focused: $writeInFocused, placeholder: policy.writeInPlaceholder,
                               minHeight: controlHeight) {
                sendWriteIn()
            }
            .padding(.horizontal, 10)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            .opacity(on ? 1 : 0.5)

            if let count = Self.writeInCountText(writeIn) {
                Text(count)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(AgentAnswer.writeInLength(writeIn) >= AgentAnswer.writeInLimit ? Color.orange : Color.secondary)
                    .accessibilityLabel("\(AgentAnswer.writeInLength(writeIn)) of \(AgentAnswer.writeInLimit) characters")
                    .accessibilityIdentifier("answerWriteInCount")
            }

            Button {
                sendWriteIn()
            } label: {
                Text("Send")
                    .padding(.horizontal, 2)
                    .frame(minHeight: controlHeight)
            }
            .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor, text: .white))
            .disabled(trimmed.isEmpty)
            .accessibilityIdentifier("answerWriteInSend")
        }
        .disabled(!on)
    }

    /// One press: one `agent.answer`, for the step on screen now, when it can take it. Never sent again
    /// from here (the center retries once after `busy`, and nothing else does).
    private func press(_ answer: AgentAnswer) {
        guard let policy, let target = policy.answerTarget, controlsOn(policy) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task { await answers.answer(pane: pane, target: target, answer) }
    }

    /// A tap on a multi-select step's option: ticks it, or clears it. Sends nothing.
    private func toggle(_ option: AgentAnswerPolicy.Option) {
        guard let policy, option.canPick, controlsOn(policy) else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        if ticked.contains(option.index) { ticked.remove(option.index) } else { ticked.insert(option.index) }
    }

    /// Submit: the ticked options of a multi-select step, together and in the picker's order.
    private func submit() {
        guard let policy else { return }
        let checked = ticks(policy)
        guard Self.pressable(policy), Self.checkable(policy), policy.canSubmit, !checked.isEmpty else { return }
        press(.options(checked.sorted()))
    }

    /// Send, or Return in the field: the trimmed text as a Write-in. The text stays after a refusal and
    /// goes once the answer went. The field keeps the keyboard throughout (it takes no typing while the
    /// answer is on its way, nor after it went): the keyboard going, or going to the terminal with its key
    /// bar, would move the whole bar. It goes back to the terminal with the next step, or on Return in the
    /// empty field.
    private func sendWriteIn() {
        guard let policy else { return }
        // Cut once more on the way out: whatever the field did, nothing over the limit is sent.
        let trimmed = AgentAnswer.clampedWriteIn(writeIn.trimmingCharacters(in: .whitespacesAndNewlines)).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let target = policy.answerTarget, policy.canSendWriteIn, controlsOn(policy) else {
            if trimmed.isEmpty { leaveWriteIn() }
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            if await answers.answer(pane: pane, target: target, .text(trimmed)) == .sent { writeIn = "" }
        }
    }

    private func leaveWriteIn() {
        writeInFocused = false
        returnKeyboard()
    }

    /// In the Pane's bar the Write-in took the keyboard from the terminal: it goes back there.
    private func returnKeyboard() {
        guard style == .bar else { return }
        connection.returnKeyboard(to: pane)
    }
}

/// The answer panel's status line: why nothing can be pressed, how the last answer failed, or that one is on
/// its way; with Open Pane at its end where the panel offers it. Under Submit and Skip in the bar; pinned under the
/// card on the deck, so it is always in view there too. It is there and as tall whatever it says, so what it says
/// moves nothing (the rule in `AgentAnswerPanel.body`): the longest refusal's words at its width (two lines at
/// least, three at most), or Open Pane's height where that is taller. Open Pane keeps its place, unseen, while it
/// isn't offered, so the words are as wide either way: beside them, or under them where that leaves them under
/// `noteLeastWidth`.
struct AgentAnswerStatusLine: View {
    let info: AgentInfo
    let pane: PaneID
    @ObservedObject private var answers: AgentAnswerCenter
    let style: AgentAnswerPanel.Style
    let onOpenPane: (() -> Void)?
    /// Whether all of a note too long for the line is shown (a popover).
    @State private var showingFullNote = false

    init(info: AgentInfo, pane: PaneID, connection: MachineConnection, style: AgentAnswerPanel.Style,
         onOpenPane: (() -> Void)?) {
        self.info = info
        self.pane = pane
        self.answers = connection.answers
        self.style = style
        self.onOpenPane = onOpenPane
    }

    private var controlHeight: CGFloat { style == .bar ? 40 : 44 }

    /// The words of the status line: why nothing can be pressed, or how the last answer failed.
    private func noteText(_ policy: AgentAnswerPolicy) -> String? {
        policy.viewOnlyText ?? answers.failure(for: pane).map { policy.failureText($0) }
    }

    var body: some View {
        if let policy = answers.policy(for: info, pane: pane) {
            line(policy)
                .onChange(of: AgentAnswerPanel.draftKey(policy)) { _, _ in showingFullNote = false }
        }
    }

    /// The least width the words get beside Open Pane; narrower (a large text size), Open Pane goes under
    /// them. Which of the two depends only on the width and the text size, never on what is said.
    static let noteLeastWidth: CGFloat = 200

    @ViewBuilder
    private func line(_ policy: AgentAnswerPolicy) -> some View {
        if let onOpenPane {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    words(policy)
                        .frame(minWidth: Self.noteLeastWidth, idealWidth: Self.noteLeastWidth, maxWidth: .infinity,
                               alignment: .leading)
                    openPaneButton(policy, action: onOpenPane)
                }
                VStack(alignment: .leading, spacing: 4) {
                    words(policy)
                    openPaneButton(policy, action: onOpenPane)
                }
            }
        } else {
            words(policy)
        }
    }

    /// The words, in their room.
    private func words(_ policy: AgentAnswerPolicy) -> some View {
        noteRoom
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { fittedNote(policy) }
    }

    /// Open Pane, in its place whether offered or not: while it isn't, the place is kept by its words, hidden
    /// (as the button style sets them), which nothing can tap or find.
    @ViewBuilder
    private func openPaneButton(_ policy: AgentAnswerPolicy, action: @escaping () -> Void) -> some View {
        let label = Label("Open Pane", systemImage: "terminal")
            .frame(minHeight: controlHeight)
            .fixedSize()
        if opensPane(policy) {
            Button(action: action) { label }
                .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor.opacity(0.15), text: .accentColor))
                .accessibilityIdentifier("answerOpenPane")
        } else {
            label
                .font(TriageActionButtonStyle.font)
                .padding(.horizontal, TriageActionButtonStyle.horizontalPadding)
                .hidden()
                .accessibilityHidden(true)
        }
    }

    /// The status line's room for words, unseen: `noteLeastLines` lines, or what the longest refusal's words
    /// take at this width and text size, up to `noteMostLines`.
    private var noteRoom: some View {
        ZStack(alignment: .topLeading) {
            Text(Array(repeating: "A", count: AgentAnswerPanel.noteLeastLines).joined(separator: "\n"))
            Text(AgentAnswerFailure.notShowing.message)
                .lineLimit(AgentAnswerPanel.noteMostLines)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .hidden()
        .accessibilityHidden(true)
    }

    /// What the status line says, within its room: whole where it fits, else cut, with a tap showing all of
    /// it (VoiceOver reads all of it either way).
    @ViewBuilder
    private func fittedNote(_ policy: AgentAnswerPolicy) -> some View {
        if let text = noteText(policy) {
            let color: Color = policy.viewOnlyText == nil ? .orange : .secondary
            let progress = policy.viewOnly == .sending
            ViewThatFits(in: .vertical) {
                note(text, color: color, progress: progress, whole: true)
                Button {
                    showingFullNote = true
                } label: {
                    note(text, color: color, progress: progress, whole: false)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(text)
                .accessibilityHint("Shows all of it")
                .accessibilityIdentifier("answerNote")
                .popover(isPresented: $showingFullNote) {
                    Text(text)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding()
                        .frame(width: 300)
                        .presentationCompactAdaptation(.popover)
                        .accessibilityIdentifier("answerNoteWhole")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else if answers.isSending(pane) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Sending…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sending")
            .accessibilityIdentifier("answerSending")
        }
    }

    /// The status line's words: `whole`, as tall as they wrap (for when they fit); otherwise cut to the
    /// room, with a mark that a tap shows the rest.
    @ViewBuilder
    private func note(_ text: String, color: Color, progress: Bool, whole: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if progress { ProgressView().controlSize(.small) }
            if whole {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(color)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("answerNote")
            } else {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(color)
                    .multilineTextAlignment(.leading)
                Image(systemName: "ellipsis.circle")
                    .font(.caption)
                    .foregroundStyle(color)
            }
        }
    }

    /// Whether Open Pane is offered: where the panel isn't in the Pane, and the question is answered in the
    /// terminal or a refusal points there. Not an answer: it sends nothing, so it stays on whatever the
    /// answer controls do.
    private func opensPane(_ policy: AgentAnswerPolicy) -> Bool {
        onOpenPane != nil && (AgentAnswerPanel.answersInTerminal(policy) || answers.failure(for: pane)?.offersOpenPane == true)
    }

}

/// The Write-in's field. It never holds more than the daemon takes (`AgentAnswer.writeInLimit`): what is
/// typed or pasted past the limit is cut where it went in (`AgentAnswer.clampedWriteIn`), before the field
/// shows it. A UIKit field, because a SwiftUI `TextField` cut from `onChange` or from its binding keeps
/// showing, and now and then keeps holding, what was typed past the limit.
private struct AnswerWriteInField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let placeholder: String
    /// The row's control height: the field is this tall, so all of it takes the tap, or a line of its font
    /// where that is taller.
    let minHeight: CGFloat
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.edited(_:)), for: .editingChanged)
        // The text size is the panel's, which the bar caps (and `updateUIView` follows).
        let size = context.environment.dynamicTypeSize.contentSizeCategory
        context.coordinator.size = size
        field.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: size))
        field.adjustsFontForContentSizeCategory = false
        field.returnKeyType = .send
        field.enablesReturnKeyAutomatically = false
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.accessibilityIdentifier = "answerWriteInField"
        // As wide as the row gives it, whatever it holds.
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.traits = field.accessibilityTraits
        return field
    }

    /// As wide as offered, and `minHeight` or one line of its font tall, whatever height is offered: a UIKit
    /// field would otherwise take all the height its container has.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView field: UITextField, context: Context) -> CGSize? {
        let line = field.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)).height
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 120
        return CGSize(width: width, height: max(minHeight, ceil(line)))
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        let coordinator = context.coordinator
        field.placeholder = placeholder
        if field.text != text, field.markedTextRange == nil { field.text = text }
        coordinator.enabled = context.environment.isEnabled
        let size = context.environment.dynamicTypeSize.contentSizeCategory
        if coordinator.size != size {
            coordinator.size = size
            field.font = .preferredFont(forTextStyle: .subheadline,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: size))
        }
        // A field that holds the keyboard keeps it while the row is off (an answer on its way, refused, or
        // gone): it takes no typing then (`Coordinator.enabled`), and says so to VoiceOver and the tests,
        // but stays a UIKit field that is on, since one turned off gives the keyboard up, and the keyboard
        // going would move the whole bar. It gives the keyboard up only when asked (`focused` false), and
        // never inside a SwiftUI update: on the next turn of the main queue.
        if field.isFirstResponder {
            if !focused {
                DispatchQueue.main.async {
                    if !coordinator.parent.focused, field.isFirstResponder { field.resignFirstResponder() }
                    field.isEnabled = coordinator.enabled
                }
            }
        } else if field.isEnabled != coordinator.enabled {
            field.isEnabled = coordinator.enabled
        }
        field.accessibilityTraits = coordinator.enabled ? coordinator.traits : coordinator.traits.union(.notEnabled)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: AnswerWriteInField
        /// Whether the row lets the field take text now.
        var enabled = true
        /// The text size the field's font is for.
        var size: UIContentSizeCategory?
        /// The field's own accessibility traits, before "not enabled" is added while the row is off.
        var traits: UIAccessibilityTraits = []

        init(_ parent: AnswerWriteInField) { self.parent = parent }

        func textFieldShouldBeginEditing(_ field: UITextField) -> Bool { enabled }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            // Off, while it keeps the keyboard: nothing typed goes in.
            guard enabled else { return false }
            let current = (field.text ?? "") as NSString
            guard range.location != NSNotFound, NSMaxRange(range) <= current.length else { return true }
            let proposed = current.replacingCharacters(in: range, with: string)
            let kept = AgentAnswer.clampedWriteIn(proposed, caret: range.location + (string as NSString).length)
            guard kept.text != proposed else { return true }
            // Over the limit: the field takes what fits, with the caret where the typing ended.
            field.text = kept.text
            if let caret = field.position(from: field.beginningOfDocument, offset: kept.caret) {
                field.selectedTextRange = field.textRange(from: caret, to: caret)
            }
            publish(kept.text)
            return false
        }

        /// Every other way text gets in (dictation, autocorrection, a marked text that was committed).
        @objc func edited(_ field: UITextField) {
            guard field.markedTextRange == nil else { return }
            guard enabled else {
                // Off: whatever got in anyway goes back out.
                if field.text != parent.text { field.text = parent.text }
                return
            }
            let typed = field.text ?? ""
            let kept = AgentAnswer.clampedWriteIn(typed).text
            if kept != typed { field.text = kept }
            publish(kept)
        }

        private func publish(_ text: String) {
            if parent.text != text { parent.text = text }
        }

        func textFieldDidBeginEditing(_ field: UITextField) {
            if !parent.focused { parent.focused = true }
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            if parent.focused { parent.focused = false }
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            parent.onSubmit()
            return false
        }
    }
}

/// One option's words, sanitized and in full: "Recommended" as a small capsule before the title, beside
/// it when both fit on one line and above it otherwise. Wraps; never cut.
struct AgentAnswerOptionLabel: View {
    let option: AgentAnswerPolicy.Option
    var dimmed = false

    /// What VoiceOver says for the option: "<title>, Recommended" when tagged.
    static func spoken(_ option: AgentAnswerPolicy.Option) -> String {
        let title = DiffText.display(option.title)
        return option.tag.map { "\(title), \($0)" } ?? title
    }

    var body: some View {
        if option.tag != nil {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    tag
                    title.lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 3) {
                    tag
                    title
                }
            }
        } else {
            title
        }
    }

    private var title: some View {
        Text(DiffText.display(option.title))
            .font(.subheadline.weight(dimmed ? .regular : .semibold))
            .foregroundStyle(dimmed ? .secondary : .primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var tag: some View {
        if let tag = option.tag {
            Text(tag)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
                .fixedSize()
        }
    }
}

/// The options of a picker question as plain text, in the picker's order, with "n more options in the
/// terminal" when the list was capped: for a question that can't be answered from here, and for the
/// notification's staging sheet. Nothing in it can be pressed.
struct AgentAnswerOptionsList: View {
    let policy: AgentAnswerPolicy

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(policy.options) { option in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(option.index).")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                    AgentAnswerOptionLabel(option: option, dimmed: true)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(AgentAnswerOptionLabel.spoken(option))
                .accessibilityIdentifier("answerOption-\(option.index)")
            }
            if let more = policy.moreOptionsText {
                Text(more)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("answerMoreOptions")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AnswerPanelHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct AnswerActionsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private extension DynamicTypeSize {
    /// The UIKit text size for this one, for the Write-in's UIKit field.
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }
}

/// The bottom of the bar's scrolling question in the scroll view's own coordinate space (`scrollSpace`).
private struct AnswerPanelBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The bar's scrolling question as a mask: opaque, with its last few points fading out while more of it
/// lies below.
private struct AnswerPanelFold: View {
    let fades: Bool

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
            LinearGradient(colors: [.black, .black.opacity(0.1)], startPoint: .top, endPoint: .bottom)
                .frame(height: fades ? 22 : 0)
        }
    }
}
