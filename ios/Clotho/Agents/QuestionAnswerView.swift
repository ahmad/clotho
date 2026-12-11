import ClothoKit
import SwiftUI
import UIKit

/// Pure, unit-testable draft state for answering structured `AskUserQuestion` prompts across all iOS
/// decision surfaces (`AgentsSection`, `InPaneAgentBar`, `PaneBriefingView`, `AgentTriageDeck`, and
/// `QuestionAnswerSheet`).
///
/// Keyed by `requestKey` (`"<machine>/<pane>/<requestID>"`) so switching panes or requests ALWAYS resets
/// draft state cleanly, while live model refreshes for the SAME request NEVER wipe user selections or typing.
struct QuestionDraftState: Equatable {
    private(set) var requestKey: String
    var currentStep: Int = 0
    var singleSelections: [Int: String] = [:]
    var multiSelections: [Int: Set<String>] = [:]
    var otherTexts: [Int: String] = [:]
    var otherSelected: [Int: Bool] = [:]

    init(requestKey: String = "") {
        self.requestKey = requestKey
    }

    /// Resets draft state ONLY when `newKey` differs from the active `requestKey`.
    @discardableResult
    mutating func sync(requestKey newKey: String) -> Bool {
        guard newKey != requestKey else { return false }
        requestKey = newKey
        currentStep = 0
        singleSelections.removeAll()
        multiSelections.removeAll()
        otherTexts.removeAll()
        otherSelected.removeAll()
        return true
    }

    mutating func clampStep(questionCount: Int) {
        guard questionCount > 0 else { currentStep = 0; return }
        if currentStep >= questionCount { currentStep = questionCount - 1 }
        if currentStep < 0 { currentStep = 0 }
    }

    mutating func selectSingleOption(_ label: String, at step: Int) {
        singleSelections[step] = label
        otherSelected[step] = false
    }

    mutating func toggleMultiOption(_ label: String, at step: Int) {
        var set = multiSelections[step] ?? []
        if set.contains(label) {
            set.remove(label)
        } else {
            set.insert(label)
        }
        multiSelections[step] = set
    }

    mutating func setOtherText(_ text: String, at step: Int) {
        otherTexts[step] = text
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        otherSelected[step] = hasText
        if hasText {
            singleSelections.removeValue(forKey: step)
        }
    }

    func isMultiSelected(_ label: String, at step: Int) -> Bool {
        multiSelections[step]?.contains(label) == true
    }

    func isSingleSelected(_ label: String, at step: Int) -> Bool {
        otherSelected[step] != true && singleSelections[step] == label
    }

    func otherText(at step: Int) -> String {
        otherTexts[step] ?? ""
    }

    /// Computes the exact verbatim answer string for one question, preserving exact option labels
    /// (never sanitized/truncated display copies).
    func answer(for question: AskQuestion, at step: Int) -> String? {
        let trimmedOther = (otherTexts[step] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if question.multiSelect {
            let selectedSet = multiSelections[step] ?? []
            var ordered = question.options.map(\.label).filter { selectedSet.contains($0) }
            if !trimmedOther.isEmpty {
                ordered.append(trimmedOther)
            }
            return ordered.isEmpty ? nil : ordered.joined(separator: ", ")
        }
        if otherSelected[step] == true, !trimmedOther.isEmpty {
            return trimmedOther
        }
        if let selected = singleSelections[step], !selected.isEmpty {
            return selected
        }
        return trimmedOther.isEmpty ? nil : trimmedOther
    }

    func isStepAnswered(_ question: AskQuestion, at step: Int) -> Bool {
        answer(for: question, at: step) != nil
    }

    func answeredCount(for questions: [AskQuestion]) -> Int {
        questions.indices.reduce(0) { $0 + (isStepAnswered(questions[$1], at: $1) ? 1 : 0) }
    }

    func isComplete(for questions: [AskQuestion]) -> Bool {
        !questions.isEmpty && questions.indices.allSatisfy { isStepAnswered(questions[$0], at: $0) }
    }

    /// Builds the `{question: answer}` dictionary submitted via `agent.decide(decision: .allow, answers:)`.
    func answers(for questions: [AskQuestion]) -> [String: String] {
        var result: [String: String] = [:]
        for (idx, question) in questions.enumerated() {
            if let value = answer(for: question, at: idx) {
                result[question.question] = value
            }
        }
        return result
    }
}

/// Reusable structured `AskUserQuestion` picker supporting single-select, multi-select checkmarks,
/// multi-question `1 of N` stepper, inline `"Other…"` field, `DiffText.display` sanitization on every
/// untrusted string, and `DecisionGuardModel` 0.5s settle protection.
struct StructuredQuestionView: View {
    let requestKey: String
    let requestID: String
    let questions: [AskQuestion]
    @ObservedObject var guardModel: DecisionGuardModel
    var compact: Bool = false
    var allowImmediateSubmit: Bool = true
    var onSubmit: ([String: String]) -> Void
    var onExpand: (() -> Void)? = nil

    @State private var draft = QuestionDraftState()

    private var safeStep: Int {
        guard !questions.isEmpty else { return 0 }
        return min(max(0, draft.currentStep), questions.count - 1)
    }

    private var currentQuestion: AskQuestion? {
        guard questions.indices.contains(safeStep) else { return nil }
        return questions[safeStep]
    }

    private var isSingleDirectTap: Bool {
        questions.count == 1 && currentQuestion?.multiSelect == false
    }

    private var canSubmit: Bool {
        allowImmediateSubmit && guardModel.canDecide(requestID: requestID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            if let q = currentQuestion {
                questionHeader(q)
                optionsList(q, step: safeStep)
                otherFieldRow(q, step: safeStep)
                if !isSingleDirectTap {
                    stepperFooter(q, step: safeStep)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("structuredQuestionView")
        .onAppear {
            draft.sync(requestKey: requestKey)
            draft.clampStep(questionCount: questions.count)
        }
        .onChange(of: requestKey) { _, newKey in
            draft.sync(requestKey: newKey)
            draft.clampStep(questionCount: questions.count)
        }
        .onChange(of: questions.count) { _, count in
            draft.clampStep(questionCount: count)
        }
    }

    @ViewBuilder
    private func questionHeader(_ q: AskQuestion) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let header = q.header, !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(DiffText.display(header))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .lineLimit(1)
            }
            if questions.count > 1 {
                Text("\(safeStep + 1) of \(questions.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("questionStepIndicator")
            }
            if q.multiSelect {
                Text("Select all that apply")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let onExpand {
                Button(action: onExpand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, minHeight: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand question")
                .accessibilityIdentifier("expandQuestionSheet")
            }
        }

        Text(DiffText.display(q.question))
            .font(compact ? .subheadline.weight(.semibold) : .body.weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("questionPromptText")
    }

    private func optionsList(_ q: AskQuestion, step: Int) -> some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            ForEach(Array(q.options.enumerated()), id: \.offset) { idx, option in
                let selected = q.multiSelect
                    ? draft.isMultiSelected(option.label, at: step)
                    : draft.isSingleSelected(option.label, at: step)
                Button {
                    handleOptionTap(option, question: q, step: step)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: optionIcon(multiSelect: q.multiSelect, selected: selected))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(DiffText.display(option.label))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            if let desc = option.description,
                               !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(DiffText.display(desc))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, compact ? 8 : 10)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(
                        selected ? Color.accentColor.opacity(0.15) : Color(.tertiarySystemFill),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(selected ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isSingleDirectTap && !canSubmit)
                .opacity(isSingleDirectTap && guardModel.isSettling ? 0.65 : 1)
                .accessibilityIdentifier("questionOption-\(step)-\(idx)")
            }
        }
    }

    private func otherFieldRow(_ q: AskQuestion, step: Int) -> some View {
        let binding = Binding<String>(
            get: { draft.otherText(at: step) },
            set: { draft.setOtherText($0, at: step) }
        )
        let trimmed = draft.otherText(at: step).trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 8) {
            TextField("Other…", text: binding)
                .font(.subheadline)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(minHeight: 40)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                .submitLabel(isSingleDirectTap ? .send : .done)
                .onSubmit {
                    if isSingleDirectTap && !trimmed.isEmpty && canSubmit {
                        onSubmit([q.question: trimmed])
                    }
                }
                .accessibilityIdentifier("questionOtherField-\(step)")

            if isSingleDirectTap {
                Button {
                    guard !trimmed.isEmpty, canSubmit else { return }
                    onSubmit([q.question: trimmed])
                } label: {
                    Text("Send")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 40)
                }
                .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor, text: .white))
                .disabled(trimmed.isEmpty || !canSubmit)
                .opacity(guardModel.isSettling ? 0.65 : 1)
                .accessibilityIdentifier("questionOtherSend")
            }
        }
    }

    private func stepperFooter(_ q: AskQuestion, step: Int) -> some View {
        let complete = draft.isComplete(for: questions)
        let answered = draft.answeredCount(for: questions)
        return HStack(spacing: 8) {
            if questions.count > 1 && step > 0 {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        draft.currentStep = max(0, step - 1)
                    }
                } label: {
                    Label("Back", systemImage: "chevron.left")
                        .frame(minHeight: 44)
                        .padding(.horizontal, 10)
                }
                .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
                .accessibilityIdentifier("questionBack")
            }

            if questions.count > 1 && step + 1 < questions.count {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        draft.currentStep = min(questions.count - 1, step + 1)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("Next")
                        Image(systemName: "chevron.right")
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor.opacity(0.16), text: .accentColor))
                .disabled(!draft.isStepAnswered(q, at: step))
                .accessibilityIdentifier("questionNext")
            }

            if questions.count == 1 || step == questions.count - 1 || complete {
                let submitTitle = (questions.count > 1 && !complete)
                    ? "Submit (\(answered)/\(questions.count))"
                    : "Submit Answers"
                Button {
                    let payload = draft.answers(for: questions)
                    guard !payload.isEmpty, canSubmit else { return }
                    onSubmit(payload)
                } label: {
                    Label(submitTitle, systemImage: "checkmark")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TriageActionButtonStyle(fill: .green, text: .white))
                .disabled(!complete || !canSubmit)
                .opacity(guardModel.isSettling ? 0.65 : 1)
                .accessibilityIdentifier("questionSubmit")
            }
        }
    }

    private func handleOptionTap(_ option: AskQuestionOption, question: AskQuestion, step: Int) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if question.multiSelect {
            draft.toggleMultiOption(option.label, at: step)
            return
        }
        if isSingleDirectTap {
            guard canSubmit else { return }
            onSubmit([question.question: option.label])
            return
        }
        draft.selectSingleOption(option.label, at: step)
        if step + 1 < questions.count {
            withAnimation(.easeInOut(duration: 0.15)) {
                draft.currentStep = step + 1
            }
        }
    }

    private func optionIcon(multiSelect: Bool, selected: Bool) -> String {
        if multiSelect {
            return selected ? "checkmark.square.fill" : "square"
        }
        return selected ? "checkmark.circle.fill" : "circle"
    }
}

/// Reusable `ExitPlanMode` / `EnterPlanMode` decision UI: **Approve Plan** and **Request Changes…**
/// with an inline feedback text field on deny, protected by `DecisionGuardModel` 0.5s settle guard.
struct PlanDecisionView: View {
    let requestKey: String
    let requestID: String
    @ObservedObject var guardModel: DecisionGuardModel
    var compact: Bool = false
    var allowImmediateSubmit: Bool = true
    var onApprove: () -> Void
    var onRequestChanges: (String?) -> Void

    @State private var trackedKey: String = ""
    @State private var showingFeedback = false
    @State private var feedbackText = ""

    private var canDecide: Bool {
        allowImmediateSubmit && guardModel.canDecide(requestID: requestID)
    }

    private var buttonHeight: CGFloat { compact ? 40 : 44 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onApprove) {
                    Label("Approve Plan", systemImage: "checkmark")
                        .frame(maxWidth: .infinity, minHeight: buttonHeight)
                }
                .buttonStyle(TriageActionButtonStyle(fill: .green, text: .white))
                .disabled(!canDecide)
                .opacity(guardModel.isSettling ? 0.65 : 1)
                .accessibilityIdentifier("approvePlanButton")

                Button(role: .destructive) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showingFeedback.toggle()
                    }
                } label: {
                    Label("Request Changes…", systemImage: "pencil.line")
                        .frame(maxWidth: .infinity, minHeight: buttonHeight)
                }
                .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .red))
                .disabled(!canDecide && !showingFeedback)
                .opacity(guardModel.isSettling ? 0.65 : 1)
                .accessibilityIdentifier("requestChangesButton")
            }

            if showingFeedback {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Describe requested changes…", text: $feedbackText, axis: .vertical)
                        .font(.subheadline)
                        .lineLimit(1...4)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityIdentifier("planFeedbackField")

                    HStack(spacing: 8) {
                        Button("Cancel") {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showingFeedback = false
                            }
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .secondary))
                        .frame(minHeight: 40)

                        Button(role: .destructive) {
                            let trimmed = feedbackText.trimmingCharacters(in: .whitespacesAndNewlines)
                            showingFeedback = false
                            feedbackText = ""
                            onRequestChanges(trimmed.isEmpty ? nil : trimmed)
                        } label: {
                            Label("Send Changes", systemImage: "paperplane.fill")
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: .red, text: .white))
                        .disabled(!canDecide)
                        .opacity(guardModel.isSettling ? 0.65 : 1)
                        .accessibilityIdentifier("sendPlanChangesButton")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("planDecisionView")
        .onAppear { syncKey(requestKey) }
        .onChange(of: requestKey) { _, newKey in syncKey(newKey) }
    }

    private func syncKey(_ newKey: String) {
        guard newKey != trackedKey else { return }
        trackedKey = newKey
        showingFeedback = false
        feedbackText = ""
    }
}

/// Offline-queued question answer bound strictly to the `requestID` the user actually reviewed, so
/// reconnecting never submits stale answers against a newly arrived question or fires a redundant RPC.
struct PendingQuestionSubmission: Equatable, Sendable {
    let requestID: String
    let answers: [String: String]

    enum ReconcileOutcome: Equatable, Sendable {
        case wait
        case submit(requestID: String, answers: [String: String])
        case clearedRemotely
        case superseded(message: String)
    }

    static let supersededMessage = "The previous question already moved on. Review the new question below."

    func reconcile(isLiveConnected: Bool, hasSyncedModel: Bool, liveRequestID: String?) -> ReconcileOutcome {
        guard isLiveConnected, hasSyncedModel else { return .wait }
        guard let liveRequestID else { return .clearedRemotely }
        if liveRequestID == requestID {
            return .submit(requestID: requestID, answers: answers)
        }
        return .superseded(message: Self.supersededMessage)
    }
}

/// Instant answer sheet presented immediately when tapping a question notification (populated from
/// decrypted `PushPayload` v2 `qs` before SSH even finishes reconnecting!) or when expanding a question
/// from `InPaneAgentBar`.
struct QuestionAnswerSheet: View {
    let target: DeepLinkTarget
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    let onOpenPane: (TabID) -> Void
    @Environment(\.dismiss) private var dismiss

    @StateObject private var guardModel = DecisionGuardModel()
    @State private var pendingSubmission: PendingQuestionSubmission?
    @State private var sending = false
    @State private var statusMessage: String?
    @State private var answeredDone = false

    init(target: DeepLinkTarget, connection: MachineConnection, onOpenPane: @escaping (TabID) -> Void) {
        self.target = target
        self.connection = connection
        self.store = connection.store
        self.onOpenPane = onOpenPane
    }

    private var livePane: Pane? {
        guard store.isConnected, !store.isSaved else { return nil }
        return store.state.pane(target.pane)
    }

    private var liveTab: TabID? {
        guard store.isConnected, !store.isSaved else { return nil }
        return store.state.location(of: target.pane)?.tab.id
    }

    private var liveRequest: PermissionRequest? {
        guard let requests = livePane?.agent?.pendingRequests else { return nil }
        if let reqID = target.preview?.requestID,
           let exact = requests.first(where: { $0.id == reqID }) {
            return exact
        }
        return requests.first { $0.reqKind == .question && !$0.questions.isEmpty }
    }

    private var activeRequestID: String? {
        liveRequest?.id ?? target.preview?.requestID
    }

    private var activeQuestions: [AskQuestion] {
        if let live = liveRequest, !live.questions.isEmpty { return live.questions }
        return target.preview?.questions ?? []
    }

    private var isLiveConnected: Bool {
        store.isConnected && !store.isSaved
    }

    private var requestClearedRemotely: Bool {
        guard isLiveConnected, store.state != ModelState() else { return false }
        return liveRequest == nil && !answeredDone && !sending
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Connection & place header
                    HStack(spacing: 10) {
                        ConnectionDot(connection: connection)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(DiffText.display(target.preview?.title.isEmpty == false ? target.preview!.title : target.machineName))
                                .font(.headline)
                                .lineLimit(2)
                            Text(isLiveConnected ? target.machineName : "\(target.machineName) · \(connection.connectionLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if !isLiveConnected && !connection.cantReach {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))

                    if answeredDone {
                        VStack(spacing: 10) {
                            Label("Answer Sent", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundStyle(.green)
                            if let statusMessage {
                                Text(statusMessage)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(20)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("questionAnswerSent")
                    } else if requestClearedRemotely {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("This question was already answered or moved on.", systemImage: "checkmark.circle")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            if let tab = liveTab {
                                Button("Open Pane") {
                                    dismiss()
                                    onOpenPane(tab)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    } else if let reqID = activeRequestID, !activeQuestions.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            StructuredQuestionView(
                                requestKey: "\(target.machineID.uuidString)/\(target.pane)/\(reqID)",
                                requestID: reqID,
                                questions: activeQuestions,
                                guardModel: guardModel,
                                compact: false,
                                allowImmediateSubmit: !sending && pendingSubmission == nil,
                                onSubmit: { answers in
                                    submit(requestID: reqID, answers: answers)
                                }
                            )

                            if pendingSubmission != nil {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Connecting to \(target.machineName) to send your answer…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 4)
                                .accessibilityIdentifier("questionQueuedBanner")
                            } else if sending {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Sending answer…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 4)
                            }
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    }

                    if let statusMessage, !answeredDone {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("questionStatusMessage")
                    }

                    if connection.cantReach {
                        Button {
                            connection.reconnect("question-sheet-retry")
                        } label: {
                            Label("Reconnect to \(target.machineName)", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Question")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .accessibilityIdentifier("questionSheetClose")
                }
                if let tab = liveTab {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Open Pane") {
                            dismiss()
                            onOpenPane(tab)
                        }
                        .accessibilityIdentifier("questionSheetOpenPane")
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("questionAnswerSheet")
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            guardModel.sync(requestID: activeRequestID, scopeKey: "\(target.machineID.uuidString)/\(target.pane)")
            if !isLiveConnected { connection.connect() }
        }
        .onChange(of: activeRequestID) { _, newID in
            guardModel.sync(requestID: newID, scopeKey: "\(target.machineID.uuidString)/\(target.pane)")
        }
        .onChange(of: isLiveConnected) { _, _ in
            reconcilePendingSubmission()
        }
        .onChange(of: store.state) { _, _ in
            reconcilePendingSubmission()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guardModel.becameActive()
        }
    }

    private func reconcilePendingSubmission() {
        guard let queued = pendingSubmission else { return }
        switch queued.reconcile(
            isLiveConnected: isLiveConnected,
            hasSyncedModel: store.state != ModelState(),
            liveRequestID: liveRequest?.id
        ) {
        case .wait:
            return
        case .submit(let requestID, let answers):
            pendingSubmission = nil
            sendNow(requestID: requestID, answers: answers)
        case .clearedRemotely:
            pendingSubmission = nil
        case .superseded(let message):
            pendingSubmission = nil
            statusMessage = message
        }
    }

    private func submit(requestID: String, answers: [String: String]) {
        guard !answers.isEmpty else { return }
        if !isLiveConnected {
            guard guardModel.canDecide(requestID: requestID) else { return }
            pendingSubmission = PendingQuestionSubmission(requestID: requestID, answers: answers)
            statusMessage = nil
            connection.connect()
            if connection.cantReach { connection.reconnect("question-submit") }
            return
        }
        sendNow(requestID: requestID, answers: answers)
    }

    private func sendNow(requestID: String, answers: [String: String]) {
        guard guardModel.begin(requestID: requestID, decision: .allow) else { return }
        sending = true
        statusMessage = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            let result = await connection.decide(target.pane, request: requestID, decision: .allow, message: nil, answers: answers)
            sending = false
            switch result {
            case .done:
                guardModel.finish(requestID: requestID, error: nil)
                answeredDone = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { dismiss() }
            case .alreadyAnswered:
                guardModel.finish(requestID: requestID, error: BackendError(code: "stale", message: "Already answered"))
                statusMessage = "Already answered."
                answeredDone = true
            case .failed(let message):
                guardModel.finish(requestID: requestID, error: BackendError(code: "failed", message: message))
                statusMessage = "Couldn't send answer: \(message)"
            }
        }
    }
}
