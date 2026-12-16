import ClothoKit
import SwiftUI
import UIKit

/// Structured Briefing Mode for an agent Pane: renders `ClothoKit.AgentBriefingStore` turn cards (`agent.turns`
/// + live `agent.turn`), live `PeekLines` activity tail while working, inline expandable changed-file diffs
/// with Diff-to-Agent commenting, and a sticky bottom bar (`DecisionGuard`-protected Allow/Deny when blocked,
/// or `PromptComposerBar` when ready).
struct PaneBriefingView: View {
    @ObservedObject var connection: MachineConnection
    @ObservedObject private var store: ModelStore
    @ObservedObject private var peeks: PeekStore
    let paneID: PaneID
    var onOpenChanges: (() -> Void)? = nil
    var onSwitchToTerminal: (() -> Void)? = nil
    var onPastePhoto: (() -> Void)? = nil
    var onReplySheet: (() -> Void)? = nil

    @State private var briefing = AgentBriefingStore()
    @State private var loadingTurns = false
    @State private var turnsError: String?
    @StateObject private var inlineChanges = ChangesStore()
    @State private var expandedDiffPath: String?
    @State private var commentTarget: DiffCommentTarget?
    @State private var copiedTurnID: UInt64?
    @State private var toast: String?
    /// The height the cards share with the bar under them (`AnswerBarRoom`).
    @State private var sharedHeight: CGFloat = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(
        connection: MachineConnection,
        paneID: PaneID,
        onOpenChanges: (() -> Void)? = nil,
        onSwitchToTerminal: (() -> Void)? = nil,
        onPastePhoto: (() -> Void)? = nil,
        onReplySheet: (() -> Void)? = nil
    ) {
        self.connection = connection
        self.store = connection.store
        self.peeks = connection.peeks
        self.paneID = paneID
        self.onOpenChanges = onOpenChanges
        self.onSwitchToTerminal = onSwitchToTerminal
        self.onPastePhoto = onPastePhoto
        self.onReplySheet = onReplySheet
        _briefing = State(initialValue: AgentBriefingStore(pane: paneID))
    }

    /// Compound key re-triggering `agent.turns` whenever the pane switches OR the connection / `.agentTurns`
    /// feature transitions into live (e.g. opened while connecting or after background reconnect).
    private var turnsLoadKey: String {
        "\(paneID)|\(store.isConnected)|\(store.isSaved)|\(store.hello?.instance ?? "")|\(store.features.contains(.agentTurns))"
    }

    private var pane: Pane? { store.state.pane(paneID) }
    /// The Pane's agent as the Pane screen shows it (`shownAgent`: the debug answer scenarios reach it too).
    private var agent: AgentInfo? { pane.flatMap { connection.shownAgent($0) } }

    private var changesTarget: ChangesStore.Target {
        ChangesStore.Target(
            machine: connection.id.uuidString,
            machineName: connection.machine.displayName,
            pane: paneID,
            git: pane?.git,
            featureOn: store.features.contains(.gitChanges),
            connected: store.isConnected && !store.isSaved,
            tokenOn: store.features.contains(.gitChangesToken)
        )
    }

    private var displayCards: [BriefingTurnCard] { Self.displayCards(briefing: briefing, agent: agent) }

    /// The pane's turn cards, newest first, and when there is none to show, one made from the agent's own
    /// message (`fallbackCards`).
    ///
    /// What is drawn as typed, card by card:
    /// - A finished turn's reply comes from the agent's hooks and is Markdown, unless the agent is osc-sourced.
    /// - The turn in progress has no reply of its own yet: the daemon fills its `summary` with the agent's
    ///   current summary, which is exactly what `plain_text` covers. So that card is as typed when the agent
    ///   is flagged (a wait on what its program printed), as its row and Copy Text show the same words.
    /// - The fallback card draws the agent's message or summary: as typed when flagged.
    ///
    /// The fallback shows when the store has no turns at all (a daemon older than `0.1.35`, which has no
    /// `agent.turns`, or nothing loaded yet), and when every turn was left out as empty while the agent waits
    /// with a message (a wait that starts no turn: without the card nothing would say what it waits for). It
    /// does not come back for an agent that is idle, done or at work beside empty turns: that would be a
    /// made-up "Turn 0" card.
    static func displayCards(briefing: AgentBriefingStore, agent: AgentInfo?) -> [BriefingTurnCard] {
        let fallback = { fallbackCards(for: agent, plainTextOnly: agent?.drawsPlainText == true) }
        guard !briefing.turns.isEmpty || briefing.activeTurn != nil else { return fallback() }
        var cards = briefing.turns.map { BriefingTurnCard(turn: $0, isActive: false, plainTextOnly: agent?.isOscSourced == true) }
        if let active = briefing.activeTurn {
            cards.append(BriefingTurnCard(turn: active, isActive: true, plainTextOnly: agent?.drawsPlainText == true))
        }
        let shown = cardsWithContent(cards.reversed())
        if shown.isEmpty, let agent, agent.state == .waiting, !agent.isIdle, (agent.message ?? agent.summary)?.isEmpty == false {
            return fallback()
        }
        return shown
    }

    /// The cards that have something to show. A finished turn with no prompt, no reply or summary, no tools and
    /// no changes (a wait that ended in idle is one: nothing was asked of the agent and it said nothing) would be
    /// a card with only "Turn 1" and a duration: it is left out. The turn in progress always shows.
    static func cardsWithContent(_ cards: [BriefingTurnCard]) -> [BriefingTurnCard] {
        cards.filter { card in
            card.isActive || card.promptText != nil || !card.replyBlocks.isEmpty || !card.toolPills.isEmpty
                || card.diffBadge != nil
        }
    }

    static func fallbackCards(for agent: AgentInfo?, plainTextOnly: Bool) -> [BriefingTurnCard] {
        guard let agent else { return [] }
        let body = agent.message ?? agent.summary
        guard body != nil || agent.prompt != nil || agent.tool != nil else { return [] }
        let toolList: [AgentTurnTool] = agent.tool.map { [AgentTurnTool(name: $0, ok: agent.state != .error)] } ?? []
        let started = agent.turnStarted ?? agent.since ?? Date().timeIntervalSince1970
        let ended: Double? = (agent.state == .done || agent.state == .error) ? agent.since : nil
        let synthetic = AgentTurn(
            turnId: 0,
            prompt: agent.prompt,
            startedAt: started,
            endedAt: ended,
            state: agent.state.rawValue,
            summary: agent.summary,
            fullReply: agent.message,
            tools: toolList
        )
        return [BriefingTurnCard(turn: synthetic, isActive: agent.state == .running || agent.state == .starting, plainTextOnly: plainTextOnly)]
    }

    private var isBlockedOnPermission: Bool {
        guard let agent, agent.needsAttention, !store.isSaved else { return false }
        return (connection.canDecide && agent.pendingRequests.first != nil) || connection.answered[paneID] != nil
    }

    /// The agent asks with its picker: the bottom bar is the answer panel, never the composer.
    private var holdsPickerQuestion: Bool {
        agent?.holdsPickerQuestion == true && !store.isSaved
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let agent {
                        agentStatusHeader(agent: agent)
                    }

                    if let agent, agent.state == .running || agent.state == .starting {
                        liveActivityCard(agent: agent)
                    }

                    if case let .loaded(changes) = inlineChanges.list, !inlineChanges.files.isEmpty {
                        inlineChangedFilesCard(changes: changes)
                    }

                    if loadingTurns && displayCards.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading turns…").font(.footnote).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                    } else if displayCards.isEmpty {
                        ContentUnavailableView {
                            Label("No Turns Yet", systemImage: "text.bubble")
                        } description: {
                            Text(turnsError ?? "Send a prompt below or switch to Live Terminal to interact directly.")
                        } actions: {
                            if let onSwitchToTerminal {
                                Button("Open Live Terminal", action: onSwitchToTerminal)
                                    .buttonStyle(.bordered)
                            }
                        }
                        .padding(.top, 12)
                    } else {
                        ForEach(displayCards) { card in
                            BriefingTurnCardView(
                                card: card,
                                copied: copiedTurnID == card.id,
                                onCopySummary: { copySummary(card) }
                            )
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .refreshable { await loadTurns() }

            // Sticky bottom bar: DecisionGuard-protected Allow/Deny when blocked, the answer panel when the agent
            // asks with its picker (a typed message would be refused with `question_pending`), else PromptComposerBar.
            if let pane, let agent, isBlockedOnPermission || holdsPickerQuestion {
                InPaneAgentBar(
                    pane: pane,
                    agent: agent,
                    connection: connection,
                    onReply: { onReplySheet?() },
                    onOpenPane: onSwitchToTerminal
                )
                // The cards keep a line's room (upright, a third of the height as a rule) whatever the bar holds. One bar
                // per Pane: another Pane's starts with nothing of this one's.
                .environment(\.answerBarRoom, sharedHeight > 0
                    ? AnswerBarRoom(shared: sharedHeight, least: 44, compactHeight: verticalSizeClass == .compact)
                    : nil)
                .id(pane.id)
            } else if !store.isSaved {
                PromptComposerBar(
                    paneID: paneID,
                    agent: agent,
                    connection: connection,
                    onPastePhoto: onPastePhoto,
                    onResolve: agent?.needsAttention == true ? { connection.ackAgent(paneID) } : nil
                )
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sharedHeight = $0 }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .multilineTextAlignment(.center)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 18))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 76)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: $commentTarget) { target in
            DiffCommentSheet(target: target) { formatted in
                Task { @MainActor in
                    // Said only once the daemon took it: an agent asking with its picker refuses typed text.
                    let failure = await connection.sendReply(to: paneID, text: formatted, keys: ["enter"])
                    // A refusal is a sentence, not two words: it stays up long enough to read.
                    showToast(failure?.message ?? "Comment sent to agent", for: failure == nil ? 2.0 : 4.0)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("paneBriefingView")
        .onAppear {
            configureInlineChanges()
            inlineChanges.setFocused(changesTarget)
            inlineChanges.isVisible = true
            peeks.retain(pane: paneID)
        }
        .onDisappear {
            inlineChanges.isVisible = false
            peeks.release(pane: paneID)
        }
        .onChange(of: paneID) { _, newPaneID in
            briefing = AgentBriefingStore(pane: newPaneID)
            briefing.updateGitChanges(pane?.git?.changes)
        }
        .task(id: turnsLoadKey) {
            if briefing.pane != paneID {
                briefing = AgentBriefingStore(pane: paneID)
            }
            briefing.updateGitChanges(pane?.git?.changes)
            await loadTurns()
        }
        .onChange(of: changesTarget) { _, target in
            inlineChanges.setFocused(target)
            briefing.updateGitChanges(target.git?.changes)
        }
        .onReceive(connection.agentTurnEvents) { event in
            guard event.pane == paneID else { return }
            briefing.apply(liveTurn: event.turn, pane: event.pane)
            if event.turn.needsFullReplyFetch {
                Task { await loadTurns(sinceTurn: event.turn.turnId > 0 ? event.turn.turnId - 1 : nil) }
            }
        }
    }

    // MARK: Subviews

    private func agentStatusHeader(agent: AgentInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: agent.kindSymbolName)
                .font(.title3)
                .foregroundStyle(agent.stateColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(agent.kindName)
                        .font(.subheadline.weight(.semibold))
                    Text(agent.stateLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(agent.stateColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(agent.stateColor)
                }
                if let since = agent.sinceDate {
                    TimelineView(.everyMinute) { ctx in
                        Text("\(connection.machine.displayName) · \(AgentRowView.age(since, now: ctx.date))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            if let compact = ChangeCountText.compact(pane?.git?.changes), let onOpenChanges {
                Button(action: onOpenChanges) {
                    Text(compact)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("briefingChangesPill")
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func liveActivityCard(agent: AgentInfo) -> some View {
        let lines = peeks.detailLines(for: paneID, count: 6)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(agent.tool.map { "Running \(DiffText.display($0))" } ?? "Working…")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if let detail = agent.toolInput, !detail.isEmpty {
                    Text(DiffText.display(detail))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(DiffText.display(line))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.tertiarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("briefingLivePeek")
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func inlineChangedFilesCard(changes: GitChanges) -> some View {
        let items = Array(inlineChanges.files.prefix(8))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Changed Files (\(inlineChanges.files.count))", systemImage: "doc.text.magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let onOpenChanges {
                    Button("All Changes", action: onOpenChanges)
                        .font(.caption.weight(.semibold))
                }
            }

            ForEach(items, id: \.file.path) { entry in
                let isExpanded = expandedDiffPath == entry.file.path
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            if isExpanded {
                                expandedDiffPath = nil
                            } else {
                                expandedDiffPath = entry.file.path
                                inlineChanges.select(entry.file, group: entry.group)
                            }
                        }
                    } label: {
                        GitChangedFileRow(file: entry.file)
                    }
                    .buttonStyle(.plain)

                    if isExpanded {
                        switch inlineChanges.diff {
                        case .loading:
                            ProgressView().padding(.vertical, 8)
                        case .loaded(let diff) where diff.path == entry.file.path:
                            GitDiffContentView(
                                diff: diff,
                                preferSideBySide: false,
                                canComment: connection.canReply,
                                onComment: { commentTarget = $0 }
                            )
                            .frame(maxHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        case .failed(let message):
                            Text(message).font(.caption).foregroundStyle(.secondary)
                        case .undiffable:
                            Text("Diff unavailable for this file path.").font(.caption).foregroundStyle(.secondary)
                        default:
                            EmptyView()
                        }
                    }
                }
                if entry.file.path != items.last?.file.path {
                    Divider()
                }
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("briefingChangedFiles")
    }

    // MARK: Actions

    private func configureInlineChanges() {
        inlineChanges.backend = { [weak connection] _ in connection?.store.backend }
        inlineChanges.paneGit = { [weak connection] _, id in
            guard let store = connection?.store else { return (false, nil) }
            let found = store.state.pane(id)
            return (found != nil, found?.git)
        }
        inlineChanges.isAppActive = { UIApplication.shared.applicationState == .active }
    }

    private func loadTurns(sinceTurn: UInt64? = nil) async {
        guard store.isConnected, !store.isSaved, store.features.contains(.agentTurns) else { return }
        loadingTurns = true
        turnsError = nil
        do {
            let result = try await store.agentTurns(paneID, limit: 25, sinceTurn: sinceTurn)
            briefing.merge(result)
        } catch {
            turnsError = error.localizedDescription
        }
        loadingTurns = false
    }

    private func copySummary(_ card: BriefingTurnCard) {
        let text = AgentBriefingStore.copyableSummary(for: card.turn)
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        copiedTurnID = card.id
        showToast("Summary copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedTurnID == card.id { copiedTurnID = nil }
        }
    }

    private func showToast(_ message: String, for seconds: Double = 2.0) {
        withAnimation { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            withAnimation { if toast == message { toast = nil } }
        }
    }
}

// MARK: - Turn Card & Safe Markdown Renderer

private struct BriefingTurnCardView: View {
    let card: BriefingTurnCard
    let copied: Bool
    let onCopySummary: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Turn header: prompt + metadata badges + Copy Summary
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    if let prompt = card.promptText {
                        Text(prompt)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                    } else {
                        Text(card.isActive ? "Active Turn" : "Turn \(card.turn.turnId)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    HStack(spacing: 8) {
                        if card.isActive {
                            Label("In progress", systemImage: "circle.dashed")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.blue)
                        } else if let duration = card.durationText {
                            Label(duration, systemImage: "clock")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if let diffBadge = card.diffBadge {
                            Text(diffBadge)
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                    }
                }
                Spacer(minLength: 4)
                Button(action: onCopySummary) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(copied ? .green : .secondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy Summary")
            }

            // Grouped tool pills
            if !card.toolPills.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(card.toolPills, id: \.name) { pill in
                            Text(pill.label)
                                .font(.caption2.monospaced().weight(.medium))
                                .foregroundStyle(pill.failures > 0 ? .red : .secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    (pill.failures > 0 ? Color.red.opacity(0.14) : Color(.tertiarySystemFill)),
                                    in: Capsule()
                                )
                        }
                    }
                }
            }

            // Summary callout if distinct from full reply
            if let summary = card.summaryText,
               let fullReply = card.turn.fullReply,
               !fullReply.isEmpty,
               summary != fullReply.trimmingCharacters(in: .whitespacesAndNewlines) {
                Text(summary)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            // Sanitized SafeMarkdown reply body
            if !card.replyBlocks.isEmpty {
                SafeMarkdownView(blocks: card.replyBlocks)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("briefingTurnCard-\(card.id)")
    }
}

/// Renders sanitized `SafeMarkdown.Block` elements natively in SwiftUI with copyable syntax-tinted code blocks
/// and strict `http`/`https`-only links.
struct SafeMarkdownView: View {
    let blocks: [SafeMarkdown.Block]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: SafeMarkdown.Block) -> some View {
        switch block {
        case let .heading(level, inlines):
            inlineText(inlines)
                .font(headingFont(level))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        case let .paragraph(inlines):
            inlineText(inlines)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        case let .quote(inlines):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.6))
                    .frame(width: 3)
                inlineText(inlines)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        case let .bulletList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, inlines in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        inlineText(inlines)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case let .orderedList(items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(item.number).")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                        inlineText(item.inlines)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case let .codeBlock(language, code):
            SafeMarkdownCodeBlock(language: language, code: code)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .headline
        case 2: return .subheadline.weight(.semibold)
        default: return .callout.weight(.semibold)
        }
    }

    private func inlineText(_ inlines: [SafeMarkdown.Inline]) -> Text {
        Text(Self.attributedInlines(inlines))
    }

    /// Converts sanitized `SafeMarkdown.Inline` tokens into an `AttributedString`; only `http`/`https` URLs
    /// (already validated by `SafeMarkdown`) become clickable links.
    static func attributedInlines(_ inlines: [SafeMarkdown.Inline]) -> AttributedString {
        var result = AttributedString()
        for inline in inlines {
            switch inline {
            case let .text(str):
                result.append(AttributedString(str))
            case let .bold(str):
                var part = AttributedString(str)
                part.inlinePresentationIntent = .stronglyEmphasized
                result.append(part)
            case let .italic(str):
                var part = AttributedString(str)
                part.inlinePresentationIntent = .emphasized
                result.append(part)
            case let .code(str):
                var part = AttributedString(str)
                part.font = .system(.callout, design: .monospaced)
                part.backgroundColor = Color(.tertiarySystemFill)
                result.append(part)
            case let .link(label, url):
                var part = AttributedString(label)
                if let url, ["http", "https"].contains(url.scheme?.lowercased()) {
                    part.link = url
                    part.foregroundColor = .accentColor
                }
                result.append(part)
            }
        }
        return result
    }
}

private struct SafeMarkdownCodeBlock: View {
    let language: String?
    let code: String
    @State private var copied = false

    private var syntheticPath: String? {
        guard let language, !language.isEmpty else { return nil }
        return "snippet.\(language)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.map { DiffText.display($0) } ?? "code")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill))

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(code.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                        Text(DiffLineFormatter.attributed(line: String(line), path: syntheticPath))
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(.tertiarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}
