import ClothoKit
import SwiftUI
import UIKit

/// Pure ordering & skip-cycle helper for `AgentTriageDeck`, testable without UI.
enum TriageDeckOrder {
    /// Extracts `Needs you` rows (longest wait first) and moves skipped IDs to the back in skip order.
    static func queue(from rows: [AgentRow], skippedIDs: [String]) -> [AgentRow] {
        let needsYou = AgentRow.groups(rows).needsYou
        guard !skippedIDs.isEmpty else { return needsYou }
        let skipRank = Dictionary(uniqueKeysWithValues: skippedIDs.enumerated().map { ($0.element, $0.offset) })
        let unskipped = needsYou.filter { skipRank[$0.id] == nil }
        let skipped = needsYou
            .filter { skipRank[$0.id] != nil }
            .sorted { (skipRank[$0.id] ?? Int.max) < (skipRank[$1.id] ?? Int.max) }
        return unskipped + skipped
    }
}

/// Full-screen one-thumb "Triage Deck" for rapid triage when 2+ agents need attention:
/// shows the exact sanitized ask (`DiffText.display`), live 6-line `PeekLines` preview, git delta pill,
/// and ergonomic bottom-zone Allow / Deny / Deny with Reason… / Reply / Resolve / Skip actions
/// protected by `DecisionGuardModel` (0.5s settle guard).
struct AgentTriageDeckSheet: View {
    @ObservedObject var connections: Connections
    let onOpenPane: (AgentRow) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var skippedIDs: [String] = []
    @State private var replyingRow: AgentRow?
    @State private var cardDragOffset: CGFloat = 0

    private var queue: [AgentRow] {
        TriageDeckOrder.queue(from: connections.agentRows, skippedIDs: skippedIDs)
    }

    private var currentRow: AgentRow? { queue.first }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let row = currentRow, let connection = connections.existing(row.machineID) {
                    progressHeader(total: queue.count)
                    TriageDeckCardView(
                        row: row,
                        connection: connection,
                        peeks: connection.peeks,
                        dragOffset: $cardDragOffset,
                        onOpenPane: {
                            dismiss()
                            onOpenPane(row)
                        },
                        onReply: { replyingRow = row },
                        onResolve: {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            connection.ackAgent(row.pane)
                        },
                        onSnooze15m: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            let until = Date().timeIntervalSince1970 + 15 * 60
                            connection.setNotifyPolicy(scope: .pane, id: row.pane, snoozeUntil: .some(until))
                            skip(row)
                        },
                        onSkip: { skip(row) }
                    )
                    .id(row.id)
                } else {
                    allCaughtUpView
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Triage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("triageDeckDone")
                }
                if let row = currentRow {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Open Pane") {
                            dismiss()
                            onOpenPane(row)
                        }
                        .accessibilityIdentifier("triageDeckOpenPane")
                    }
                }
            }
            .sheet(item: $replyingRow) { row in
                if let connection = connections.existing(row.machineID) {
                    QuickReplySheet(row: row, connection: connection)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("agentTriageDeck")
        }
    }

    private func progressHeader(total: Int) -> some View {
        HStack {
            Label("\(total) needing you", systemImage: "hand.raised.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.orange)
            Spacer()
            if total > 1 {
                Text("Swipe left or tap Skip for next")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var allCaughtUpView: some View {
        ContentUnavailableView {
            Label("All Caught Up", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } description: {
            Text("No agents currently need your attention.")
        } actions: {
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("triageDeckEmpty")
    }

    private func skip(_ row: AgentRow) {
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(.easeInOut(duration: 0.18)) {
            skippedIDs.removeAll { $0 == row.id }
            skippedIDs.append(row.id)
            cardDragOffset = 0
        }
    }
}

private struct TriageDeckCardView: View {
    let row: AgentRow
    @ObservedObject var connection: MachineConnection
    @ObservedObject var peeks: PeekStore
    @Binding var dragOffset: CGFloat
    let onOpenPane: () -> Void
    let onReply: () -> Void
    let onResolve: () -> Void
    let onSnooze15m: () -> Void
    let onSkip: () -> Void

    @StateObject private var guardModel = DecisionGuardModel()
    @State private var denyingWithReason: PermissionRequest?
    @State private var denyReasonText = ""
    @State private var note: String?

    private var activeRequest: PermissionRequest? {
        connection.canDecide && row.wantsAttention ? row.info.pendingRequests.first : nil
    }

    private var activeQuestions: [AskQuestion] {
        guard let request = activeRequest, request.reqKind == .question else { return [] }
        return !request.questions.isEmpty ? request.questions : row.info.pendingQuestions
    }

    private var isStructuredQuestion: Bool {
        activeRequest?.reqKind == .question && !activeQuestions.isEmpty
    }

    private var scopeKey: String {
        "\(row.machineID.uuidString)/\(row.pane)"
    }

    /// The agent asks with its picker and no request is waiting to be decided: the card shows the
    /// `AgentAnswerPanel` where the ask goes.
    private var holdsPickerQuestion: Bool {
        activeRequest == nil && row.info.holdsPickerQuestion
    }

    private var requestSectionTitle: String {
        guard let req = activeRequest else { return row.info.stateLabel }
        switch req.reqKind {
        case .question: return "Question"
        case .plan: return "Plan Review"
        case .permission: return "Permission Request"
        }
    }

    private var sanitizedAsk: String {
        if let req = activeRequest {
            return DiffText.display(req.question)
        }
        if let summary = row.summary, !summary.isEmpty {
            return DiffText.display(summary)
        }
        return "\(row.info.shortKindName) \(row.info.state.alertVerb(needsUser: row.info.needsUser))"
    }

    private var peekLines: [String] {
        peeks.detailLines(for: row.pane, count: 6)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Location + agent badge + wait age + git delta
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: row.info.kindSymbolName)
                            .font(.title3)
                            .foregroundStyle(row.statusColor)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(DiffText.display(row.workspace)) › \(DiffText.display(row.title))")
                                .font(.headline)
                                .lineLimit(2)
                            TimelineView(.everyMinute) { ctx in
                                Text(AgentRowView.caption(row, now: ctx.date))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 4)
                        if let compact = ChangeCountText.compact(row.changes) {
                            Text(compact)
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                    }

                    Divider()

                    // Exact sanitized ask (or structured multiple-choice Question UI)
                    if let req = activeRequest, isStructuredQuestion {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(requestSectionTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            StructuredQuestionView(
                                requestKey: "\(scopeKey)/\(req.id)",
                                requestID: req.id,
                                questions: activeQuestions,
                                guardModel: guardModel,
                                compact: false,
                                onSubmit: { answers in
                                    answer(req, .allow, answers: answers)
                                }
                            )
                        }
                    } else if holdsPickerQuestion {
                        // Antigravity asking with its picker: the panel carries the question, its options,
                        // the Write-in and "Skip Question". The dock below keeps Resolve, Snooze and the
                        // deck's own Skip (next card), and no Reply. No "Quick Choices" here: a typed label
                        // would pick whichever line the picker has selected.
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Question")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            AgentAnswerPanel(info: row.info, pane: row.pane, connection: connection,
                                             scopeKey: scopeKey, style: .deck, onOpenPane: onOpenPane)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(requestSectionTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(row.info.state == .error ? .red : .orange)
                            Text(sanitizedAsk)
                                .font(activeRequest?.reqKind == .permission ? .body.monospaced() : .body)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("triageDeckAsk")
                        }

                        // Legacy flat AskUserQuestion choices fallback (older daemons without structured questions)
                        if !row.info.pendingChoices.isEmpty && connection.canReply {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Quick Choices")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(Array(row.info.pendingChoices.prefix(6).enumerated()), id: \.offset) { _, choice in
                                            Button(DiffText.display(choice)) {
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                connection.reply(to: row.pane, text: choice, keys: ["enter"])
                                            }
                                            .font(.subheadline.weight(.medium))
                                            .padding(.horizontal, 14)
                                            .frame(minHeight: 44)
                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Live 6-line PeekLines preview
                    if !peekLines.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Recent Output")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(peekLines.enumerated()), id: \.offset) { _, line in
                                    Text(DiffText.display(line))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.tertiarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityIdentifier("triageDeckPeek")
                        }
                    }

                    if let note {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .offset(x: dragOffset)
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            // Only left swipe to skip — never swipe-to-allow (accidental approval hazard).
                            if value.translation.width < 0 {
                                dragOffset = max(value.translation.width, -120)
                            }
                        }
                        .onEnded { value in
                            if value.translation.width < -72 {
                                onSkip()
                            } else {
                                withAnimation(.spring(response: 0.25)) { dragOffset = 0 }
                            }
                        }
                )
            }

            // The answer panel's status line, pinned under the card: what a press came to, and Open Pane, are
            // always in view, however far the card is scrolled, and as tall whatever they say.
            if holdsPickerQuestion {
                AgentAnswerStatusLine(info: row.info, pane: row.pane, connection: connection, style: .deck,
                                      onOpenPane: onOpenPane)
                    // As the bar's: past Accessibility L it would take most of the card's room.
                    .dynamicTypeSize(...AgentAnswerPanel.barLargestType)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 4)
            }

            // Thumb-zone action dock
            thumbDock
        }
        .onAppear {
            peeks.retain(pane: row.pane)
            guardModel.sync(requestID: activeRequest?.id, scopeKey: scopeKey)
        }
        .onDisappear {
            peeks.release(pane: row.pane)
        }
        .onChange(of: "\(scopeKey)|\(activeRequest?.id ?? "")") { _, _ in
            guardModel.sync(requestID: activeRequest?.id, scopeKey: scopeKey)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guardModel.becameActive()
        }
        .alert("Deny with Reason", isPresented: Binding(
            get: { denyingWithReason != nil },
            set: { if !$0 { denyingWithReason = nil } }
        )) {
            TextField("Tell the agent why", text: $denyReasonText)
            Button("Deny", role: .destructive) {
                if let req = denyingWithReason {
                    let trimmed = denyReasonText.trimmingCharacters(in: .whitespacesAndNewlines)
                    denyingWithReason = nil
                    answer(req, .deny, reason: trimmed.isEmpty ? nil : trimmed)
                }
            }
            Button("Cancel", role: .cancel) { denyingWithReason = nil }
        } message: {
            if let req = denyingWithReason { Text(DiffText.display(req.question)) }
        }
    }

    private var thumbDock: some View {
        VStack(spacing: 10) {
            if let answered = connection.answered[row.pane] {
                Label(
                    answered == .allow ? "Allowed" : "Denied",
                    systemImage: answered == .allow ? "checkmark.circle.fill" : "xmark.circle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(answered == .allow ? .green : .red)
                .frame(maxWidth: .infinity, minHeight: 48)
            } else if let request = activeRequest {
                if isStructuredQuestion {
                    // Question options & Submit live inside the card; dock keeps Snooze & Skip cleanly.
                    EmptyView()
                } else if request.reqKind == .plan {
                    PlanDecisionView(
                        requestKey: "\(scopeKey)/\(request.id)",
                        requestID: request.id,
                        guardModel: guardModel,
                        compact: false,
                        onApprove: { answer(request, .allow) },
                        onRequestChanges: { reason in answer(request, .deny, reason: reason) }
                    )
                } else {
                    let enabled = guardModel.canDecide(requestID: request.id)
                    HStack(spacing: 10) {
                        Button(role: .destructive) { answer(request, .deny) } label: {
                            Label("Deny", systemImage: "xmark")
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .red))
                        .accessibilityIdentifier("triageDeckDeny")

                        Button {
                            denyReasonText = ""
                            denyingWithReason = request
                        } label: {
                            Image(systemName: "text.bubble")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.red)
                                .frame(minWidth: 50, minHeight: 50)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Deny with Reason…")
                        .accessibilityIdentifier("triageDeckDenyReason")

                        Button { answer(request, .allow) } label: {
                            Label("Allow", systemImage: "checkmark")
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: .green, text: .white))
                        .accessibilityIdentifier("triageDeckAllow")
                    }
                    .disabled(!enabled)
                    .opacity(guardModel.isSettling ? 0.65 : 1)
                }
            } else {
                HStack(spacing: 10) {
                    if row.acceptsReply && connection.canReply {
                        Button(action: onReply) {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor.opacity(0.16), text: .accentColor))
                        .accessibilityIdentifier("triageDeckReply")
                    }
                    Button(action: onResolve) {
                        Label("Resolve", systemImage: "checkmark")
                            .frame(maxWidth: .infinity, minHeight: 50)
                    }
                    .buttonStyle(TriageActionButtonStyle(fill: .green, text: .white))
                    .accessibilityIdentifier("triageDeckResolve")
                }
            }

            HStack(spacing: 10) {
                if connection.store.features.contains(.alertsV2) {
                    Button(action: onSnooze15m) {
                        Label("Snooze 15m", systemImage: "moon.zzz")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .secondary))
                    .accessibilityIdentifier("triageDeckSnooze")
                }
                Button(action: onSkip) {
                    Label("Skip", systemImage: "forward.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
                .accessibilityIdentifier("triageDeckSkip")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func answer(_ request: PermissionRequest, _ decision: PermissionDecision, reason: String? = nil,
                        answers: [String: String]? = nil) {
        guard guardModel.begin(requestID: request.id, decision: decision) else { return }
        note = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            switch await connection.decide(row.pane, request: request.id, decision: decision,
                                           message: reason, answers: answers) {
            case .done:
                guardModel.finish(requestID: request.id, error: nil)
            case .alreadyAnswered:
                note = "Already answered."
                guardModel.finish(requestID: request.id, error: BackendError(code: "stale", message: "Already answered"))
            case .failed(let message):
                note = "Couldn't answer: \(message)"
                guardModel.finish(requestID: request.id, error: BackendError(code: "failed", message: message))
            }
        }
    }
}
