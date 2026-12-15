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
struct AgentAnswerPanel: View {
    /// Where the panel sits. Only spacing and fonts differ, and the bar scrolls its question.
    enum Style {
        /// The Pane's bar and the Briefing's bar: tight, at most `barMaxHeight` tall (more where the Pane
        /// has the room, less where the height is short), with Submit, Skip, the note and Open Pane always
        /// pinned under the question as it scrolls (side by side where the height is short).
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
    @State private var contentHeight: CGFloat = 0
    /// Where the bottom of the bar's question is, from the top of what shows of it: at most the scrolling
    /// part's height once it is scrolled to its end.
    @State private var contentBottom: CGFloat = 0
    /// How tall what sits under the question is (`actions`).
    @State private var actionsHeight: CGFloat = 0
    /// The scroll id of the control in the bar's scrolling question that was last pressed (an option, the
    /// Write-in): kept in view when what comes of the press makes the scrolling part shorter.
    @State private var pressedID: String?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    /// How tall the bar's panel grows before its question scrolls (as the structured question's bar).
    static let barMaxHeight: CGFloat = 260
    /// The same where the Pane has the room (a regular width and height).
    static let barMaxHeightRoomy: CGFloat = 400
    /// The same where the height is short (a compact height, as an iPhone held sideways): the bar stays under
    /// the navigation bar, with a few of the terminal's lines above it.
    static let barMaxHeightShort: CGFloat = 220
    /// The least the question scrolls in, however much sits under it: enough to show an option and
    /// part of the next.
    static let barMinScroll: CGFloat = 170
    /// The same where the height is short: one option. What sits under the question (Submit, Skip, a
    /// refusal's note, Open Pane) takes its room from the question, so all of it stays in view within
    /// `barMaxHeightShort`, a large text size included.
    static let barMinScrollShort: CGFloat = 44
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

    private var settleDelay: TimeInterval { FakeAgents.answerSettle ?? DecisionGuard.defaultSettleDelay }

    private var spacing: CGFloat { style == .deck ? 10 : 6 }
    private var controlHeight: CGFloat { style == .bar ? 40 : 44 }

    var body: some View {
        if let policy = policy {
            Group {
                if style == .bar {
                    // Only the question and its options scroll. What sends (Submit, Skip), what an answer came to
                    // and Open Pane sit under them, always in view, whatever the screen size and whatever came of
                    // a press: a refusal's note and Open Pane take their room from the options, so the control
                    // pressed stays in view (where the height is short, where it was) with the note saying why.
                    VStack(alignment: .leading, spacing: spacing) {
                        ScrollViewReader { scroll in
                            ScrollView {
                                VStack(alignment: .leading, spacing: spacing) {
                                    question(policy)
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
                            .scrollIndicatorsFlash(trigger: Self.draftKey(policy) ?? "")
                            .frame(height: scrollHeight(policy))
                            // Words cut at the fold fade out, so the bar reads as one that scrolls.
                            .mask { AnswerPanelFold(fades: fades(policy)) }
                            .accessibilityIdentifier("answerPanelScroll")
                            .onChange(of: Self.draftKey(policy)) { _, _ in
                                // Another step starts at its top: its position and its question first.
                                scroll.scrollTo(Self.topID, anchor: .top)
                            }
                            .onChange(of: "\(noteText(policy) ?? "")|\(actionsHeight)") { _, _ in
                                // A note under the question (a refusal, an answer on its way) leaves the options
                                // less room: the option or Write-in just pressed stays in view.
                                guard let pressedID else { return }
                                withAnimation(.easeOut(duration: 0.2)) { scroll.scrollTo(pressedID) }
                            }
                        }
                        if hasActions(policy) { measuredActions(policy) }
                    }
                    .onPreferenceChange(AnswerPanelHeightKey.self) { contentHeight = $0 }
                    .onPreferenceChange(AnswerPanelBottomKey.self) { contentBottom = $0 }
                    .onPreferenceChange(AnswerActionsHeightKey.self) { actionsHeight = $0 }
                } else {
                    VStack(alignment: .leading, spacing: spacing) {
                        question(policy)
                        if hasActions(policy) { actions(policy) }
                        fakeLog
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(policy.positionText.map { "Agent question, \($0)" } ?? "Agent question")
            .accessibilityIdentifier("agentAnswerPanel")
            .onAppear {
                writeInQuestion = Self.draftKey(policy)
                syncGuard(policy)
            }
            .onChange(of: "\(scopeKey)|\(Self.guardID(policy) ?? "")|\(Self.draftKey(policy) ?? "")") { _, _ in
                // Another question, or another step of it: what was typed or ticked for the last one isn't
                // an answer to this one. The moment between two steps (no step, the same `stepIndex`)
                // keeps both.
                if let key = Self.draftKey(policy), key != writeInQuestion {
                    writeInQuestion = key
                    writeIn = ""
                    ticked = []
                    pressedID = nil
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
    private static let writeInID = "answerWriteIn"

    private static func optionID(_ index: Int) -> String { "answerOption-\(index)" }

    /// How tall the bar's whole panel grows before its question scrolls: more where the Pane has the room
    /// (a regular width and height, as the iPad's), less where the height is short.
    private var barLimit: CGFloat {
        if verticalSizeClass == .compact { return Self.barMaxHeightShort }
        return horizontalSizeClass == .regular && verticalSizeClass == .regular ? Self.barMaxHeightRoomy : Self.barMaxHeight
    }

    /// The least the question scrolls in: less where the height is short, so the panel stays within its
    /// limit there.
    private var minScroll: CGFloat { verticalSizeClass == .compact ? Self.barMinScrollShort : Self.barMinScroll }

    /// Whether the bar's Submit and Skip sit side by side, under a line with the note and Open Pane: where
    /// the height is short (an iPhone held sideways), so a refusal's note and Open Pane fit with them within
    /// the limit. A refusal adds to the line above and leaves Submit and Skip where they were.
    private var actionsInRow: Bool { style == .bar && verticalSizeClass == .compact }

    /// The scrolling part's height in the bar: all of the question while it fits, else what the limit
    /// leaves beside the actions (always pinned under it), and never under `minScroll`.
    private func scrollHeight(_ policy: AgentAnswerPolicy) -> CGFloat {
        let actions = hasActions(policy) ? actionsHeight + spacing : 0
        return min(max(contentHeight, 44), max(barLimit - actions, minScroll))
    }

    /// `actions`, with its height measured for `scrollHeight`.
    private func measuredActions(_ policy: AgentAnswerPolicy) -> some View {
        actions(policy)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: AnswerActionsHeightKey.self, value: proxy.size.height)
            })
    }

    /// Whether the fold fades: the question runs past it, and it isn't scrolled to its end (its bottom,
    /// measured in the scrolling part's own coordinate space, lies below what shows).
    private func fades(_ policy: AgentAnswerPolicy) -> Bool {
        let shown = scrollHeight(policy)
        return contentHeight > shown + 1 && contentBottom > shown + 2
    }

    /// Whether anything goes under the question: Submit, Skip, a note, Open Pane.
    private func hasActions(_ policy: AgentAnswerPolicy) -> Bool {
        Self.submits(policy) || policy.allowsSkip || hasNote(policy) || opensPane(policy)
    }

    /// The words under the controls: why nothing can be pressed, or how the last answer failed.
    private func noteText(_ policy: AgentAnswerPolicy) -> String? {
        policy.viewOnlyText ?? answers.failure(for: pane).map { policy.failureText($0) }
    }

    private func syncGuard(_ policy: AgentAnswerPolicy) {
        guardModel.sync(requestID: Self.guardID(policy), scopeKey: scopeKey, settleDelay: settleDelay)
    }

    /// Whether the panel's controls take a press at all: not without a question to answer, not after
    /// `stale` (the question is over), not while an answer is on its way, and not inside the settle. Each
    /// control has its own rule on top.
    private func controlsOn(_ policy: AgentAnswerPolicy) -> Bool {
        policy.answerTarget != nil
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

    /// The step's question and its options, and what is said about them: what scrolls in the bar.
    @ViewBuilder
    private func question(_ policy: AgentAnswerPolicy) -> some View {
        let on = controlsOn(policy)
        let checkable = Self.checkable(policy)
        let pressable = Self.pressable(policy)
        let checked = ticks(policy)
        VStack(alignment: .leading, spacing: spacing) {
            if let position = policy.positionText {
                caption(position, id: "answerPosition", weight: .semibold)
            }

            // Empty for a step past the questions listed: its position is all there is to say.
            if !policy.prompt.isEmpty {
                Text(DiffText.display(policy.prompt))
                    .font(style == .deck ? .body.weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("answerPrompt")
            }

            if policy.canAnswer, policy.submitsAll, let text = policy.submitsAllText {
                caption(text, id: "answerSubmitsAll")
            }

            if pressable {
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(policy.options) { option in
                        if checkable {
                            checkRow(option, ticked: checked.contains(option.index), policy: policy, on: on)
                        } else {
                            optionButton(option, policy: policy, on: on)
                        }
                    }
                }
                if let more = policy.moreOptionsText {
                    caption(more, id: "answerMoreOptions")
                }
            } else {
                AgentAnswerOptionsList(policy: policy)
            }

            if policy.optionsReadOnly, let text = policy.skipOnlyText {
                caption(text, id: "answerSkipOnly")
            }

            if policy.allowsWriteIn, !checkable {
                writeInRow(policy, on: on && policy.canSendWriteIn)
            } else if pressable, let text = policy.writeInTerminalText {
                // A step that takes no Write-in from here: where to write one instead.
                caption(text, id: "answerWriteInTerminal")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What answers the step or says how it went: Submit, Skip Question, the note, Open Pane. Under the
    /// question, and in the bar always in view (`hasActions` says whether there is any). Where the height is
    /// short (`actionsInRow`) the note and Open Pane come first, on one line, and Submit and Skip sit side by
    /// side under them.
    @ViewBuilder
    private func actions(_ policy: AgentAnswerPolicy) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            if actionsInRow {
                // What a press came to, with Open Pane beside it where offered: a line of its own above the
                // buttons, so a refusal adds to it and leaves Submit and Skip as they were.
                if hasNote(policy) || opensPane(policy) {
                    HStack(alignment: .center, spacing: 8) {
                        actionNote(policy)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        openPaneButton(policy)
                    }
                }
                if Self.submits(policy) || policy.allowsSkip {
                    // As tall as the tallest one's words, where a large text size wraps them.
                    HStack(alignment: .top, spacing: 8) { actionButtons(policy, openPane: false) }
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                // Submit and Skip, the note, Open Pane: the remedy under the words that offer it.
                actionButtons(policy, openPane: false)
                actionNote(policy)
                openPaneButton(policy)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Submit and Skip Question, where the step takes them, and with `openPane` Open Pane where it is offered.
    @ViewBuilder
    private func actionButtons(_ policy: AgentAnswerPolicy, openPane: Bool = true) -> some View {
        let on = controlsOn(policy)
        if Self.submits(policy) {
            Button {
                submit(policy)
            } label: {
                actionLabel(Text(policy.submitTitle))
            }
            .buttonStyle(TriageActionButtonStyle(fill: .accentColor, text: .white))
            .disabled(!(on && policy.canSubmit && !ticks(policy).isEmpty))
            .accessibilityIdentifier("answerSubmit")
        }

        if policy.allowsSkip {
            Button {
                press(.skip, policy: policy)
            } label: {
                actionLabel(Text("Skip Question"))
            }
            .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
            .disabled(!(on && policy.canSkip))
            .accessibilityIdentifier("answerSkip")
        }

        if openPane { openPaneButton(policy) }
    }

    /// Open Pane, where the question is answered in the terminal or a refusal offers it. Not an answer: it
    /// sends nothing, so it stays on whatever the answer controls do.
    /// In the row (`actionsInRow`) it is as wide as its words, beside the note.
    @ViewBuilder
    private func openPaneButton(_ policy: AgentAnswerPolicy) -> some View {
        if let onOpenPane, opensPane(policy) {
            Button(action: onOpenPane) {
                if actionsInRow {
                    Label("Open Pane", systemImage: "terminal")
                        .frame(minHeight: controlHeight)
                        .fixedSize()
                } else {
                    actionLabel(Label("Open Pane", systemImage: "terminal"))
                }
            }
            .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor.opacity(0.15), text: .accentColor))
            .accessibilityIdentifier("answerOpenPane")
        }
    }

    /// Whether Open Pane is offered: where the panel isn't in the Pane, and the question is answered in the
    /// terminal or a refusal points there.
    private func opensPane(_ policy: AgentAnswerPolicy) -> Bool {
        onOpenPane != nil && (Self.answersInTerminal(policy) || answers.failure(for: pane)?.offersOpenPane == true)
    }

    /// Whether `actionNote` has anything to show.
    private func hasNote(_ policy: AgentAnswerPolicy) -> Bool {
        noteText(policy) != nil || answers.isSending(pane)
    }

    /// Whether the step takes Submit: a multi-select step whose boxes can be ticked.
    private static func submits(_ policy: AgentAnswerPolicy) -> Bool { pressable(policy) && checkable(policy) }

    /// A button's words, as wide as it is offered and at least a control tall. In a row, words a large
    /// text size wraps stay centered, and every button is as tall as the row.
    private func actionLabel(_ label: some View) -> some View {
        label
            .multilineTextAlignment(.center)
            .padding(.vertical, actionsInRow ? 4 : 0)
            .frame(maxWidth: .infinity, minHeight: controlHeight, maxHeight: actionsInRow ? .infinity : nil)
    }

    /// Why nothing can be pressed, how the last answer failed, or that one is on its way.
    @ViewBuilder
    private func actionNote(_ policy: AgentAnswerPolicy) -> some View {
        if let text = policy.viewOnlyText {
            note(text, color: .secondary, progress: policy.viewOnly == .sending)
        } else if let failure = answers.failure(for: pane) {
            note(policy.failureText(failure), color: .orange, progress: false)
        } else if answers.isSending(pane) {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Sending")
        }
    }

    /// What the made-up sender was told (`fakeAnswerLog`, DEBUG and `-FakeAgentAnswer` only), for the UI
    /// tests to read: at the end of the bar's scrolling question, so it takes no room from what is pinned
    /// under it.
    @ViewBuilder
    private var fakeLog: some View {
        #if DEBUG
        if FakeAgents.answerScenario != nil, let sent = connection.fakeAnswerLog {
            Text(sent)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("fakeAnswerLog")
        }
        #endif
    }

    private func optionButton(_ option: AgentAnswerPolicy.Option, policy: AgentAnswerPolicy, on: Bool) -> some View {
        let enabled = on && option.canPick
        return Button {
            press(.option(option.index), policy: policy)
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
        .id(Self.optionID(option.index))
    }

    /// One option of a multi-select step: a box before its words, as tall and filled as an option
    /// button. A tap ticks it or clears it; nothing is sent until Submit.
    private func checkRow(_ option: AgentAnswerPolicy.Option, ticked isTicked: Bool, policy: AgentAnswerPolicy,
                          on: Bool) -> some View {
        let enabled = on && option.canPick
        return Button {
            toggle(option, policy: policy)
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
                sendWriteIn(policy)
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
                sendWriteIn(policy)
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
        .id(Self.writeInID)
    }

    private func note(_ text: String, color: Color, progress: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if progress { ProgressView().controlSize(.small) }
            Text(text)
                .font(.caption)
                .foregroundStyle(color)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("answerNote")
        }
    }

    /// One press: one `agent.answer`, for the step the controls were drawn from, when it can take it.
    /// Never sent again from here (the center retries once after `busy`, and nothing else does).
    private func press(_ answer: AgentAnswer, policy: AgentAnswerPolicy) {
        guard let target = policy.answerTarget, controlsOn(policy) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        // Submit and Skip are pinned under the question; an option scrolls with it.
        if case .option(let index) = answer { pressedID = Self.optionID(index) } else { pressedID = nil }
        Task { await answers.answer(pane: pane, target: target, answer) }
    }

    /// A tap on a multi-select step's option: ticks it, or clears it. Sends nothing.
    private func toggle(_ option: AgentAnswerPolicy.Option, policy: AgentAnswerPolicy) {
        guard option.canPick, controlsOn(policy) else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        if ticked.contains(option.index) { ticked.remove(option.index) } else { ticked.insert(option.index) }
    }

    /// Submit: the ticked options of a multi-select step, together and in the picker's order.
    private func submit(_ policy: AgentAnswerPolicy) {
        let checked = ticks(policy)
        guard Self.pressable(policy), Self.checkable(policy), policy.canSubmit, !checked.isEmpty else { return }
        press(.options(checked.sorted()), policy: policy)
    }

    /// Send, or Return in the field: the trimmed text as a Write-in. The text stays after a refusal and
    /// goes once the answer went. Return on an empty field only gives the keyboard back.
    private func sendWriteIn(_ policy: AgentAnswerPolicy) {
        // Cut once more on the way out: whatever the field did, nothing over the limit is sent.
        let trimmed = AgentAnswer.clampedWriteIn(writeIn.trimmingCharacters(in: .whitespacesAndNewlines)).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let target = policy.answerTarget, policy.canSendWriteIn, controlsOn(policy) else {
            if trimmed.isEmpty { leaveWriteIn() }
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        pressedID = Self.writeInID
        Task {
            let outcome = await answers.answer(pane: pane, target: target, .text(trimmed))
            if outcome == .sent {
                writeIn = ""
                leaveWriteIn()
            } else if !writeInFocused {
                returnKeyboard()
            }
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
        field.font = .preferredFont(forTextStyle: .subheadline)
        field.adjustsFontForContentSizeCategory = true
        field.returnKeyType = .send
        field.enablesReturnKeyAutomatically = false
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.accessibilityIdentifier = "answerWriteInField"
        // As wide as the row gives it, whatever it holds.
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        // The keyboard is never given up inside a SwiftUI update: a field that holds it is turned off (which
        // makes it resign), or asked to resign (the answer went), on the next turn of the main queue.
        if field.isFirstResponder, !coordinator.enabled || !focused {
            DispatchQueue.main.async {
                if !coordinator.parent.focused, field.isFirstResponder { field.resignFirstResponder() }
                field.isEnabled = coordinator.enabled
            }
        } else if field.isEnabled != coordinator.enabled {
            field.isEnabled = coordinator.enabled
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: AnswerWriteInField
        /// Whether the row lets the field take text now.
        var enabled = true

        init(_ parent: AnswerWriteInField) { self.parent = parent }

        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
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
