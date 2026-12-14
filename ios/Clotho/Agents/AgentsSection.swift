import ClothoKit
import SwiftUI
import UIKit

/// Reusable `@MainActor` ObservableObject wrapper around `ClothoKit.DecisionGuard` enforcing the 0.5s
/// accidental-tap settle window and single-flight / retry-delay locking on both Triage Cards and the In-Pane
/// Agent Action Bar.
@MainActor
final class DecisionGuardModel: ObservableObject {
    @Published private(set) var state = DecisionGuard()
    @Published private(set) var now = Date()
    private var lastScopeKey: String?
    private var timerTask: Task<Void, Never>?

    var isSettling: Bool { state.isSettling(at: now) }

    func canDecide(requestID: String?) -> Bool {
        state.canDecide(requestID: requestID, at: now)
    }

    func sync(requestID: String?, scopeKey: String? = nil, settleDelay: TimeInterval = DecisionGuard.defaultSettleDelay) {
        let currentNow = Date()
        let scopeChanged = scopeKey != nil && scopeKey != lastScopeKey
        if let scopeKey { lastScopeKey = scopeKey }
        if scopeChanged {
            state.reset()
        }
        let prev = state.requestID
        state.show(requestID: requestID, now: currentNow, settleDelay: settleDelay)
        now = currentNow
        if (prev != requestID || scopeChanged), state.isSettling(at: currentNow) {
            scheduleRefresh(after: state.remainingSettle(at: currentNow) + 0.03)
        }
    }

    func becameActive(settleDelay: TimeInterval = DecisionGuard.defaultSettleDelay) {
        let currentNow = Date()
        state.becameActive(now: currentNow, settleDelay: settleDelay)
        now = currentNow
        if state.isSettling(at: currentNow) {
            scheduleRefresh(after: state.remainingSettle(at: currentNow) + 0.03)
        }
    }

    @discardableResult
    func begin(requestID: String, decision: PermissionDecision) -> Bool {
        let currentNow = Date()
        now = currentNow
        return state.beginDecision(requestID: requestID, decision: decision, now: currentNow)
    }

    func finish(requestID: String, error: Error?, retryDelay: TimeInterval = DecisionGuard.defaultRetryDelay) {
        let currentNow = Date()
        now = currentNow
        state.finishDecision(requestID: requestID, error: error, now: currentNow, retryDelay: retryDelay)
        if case .failed = state.phase {
            scheduleRefresh(after: retryDelay + 0.05) { [weak self] in
                guard let self else { return }
                let later = Date()
                self.state.clearExpiredFailure(at: later)
                self.now = later
            }
        }
    }

    private func scheduleRefresh(after delay: TimeInterval, action: (@MainActor () -> Void)? = nil) {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            if let action {
                action()
            } else {
                self.now = Date()
            }
        }
    }
}

/// The agents on every connected machine, in three groups (`ClothoKit.AgentStatusGroup` / `AgentDirectory`):
/// - `Needs you` (longest wait first, `nil` `since` last): scannable 44pt+ triage cards with Allow/Deny/Reason/Reply/Resolve
/// - `Done` (newest first): 44pt+ triage cards with Reply (for coding agents) and Resolve
/// - `Working` (folded until opened): compact rows with live 2-line peek activity tails (`peek.subscribe` + `PeekLines.pick`)
struct AgentsSection: View {
    let rows: [AgentRow]
    let connections: Connections
    let open: (AgentRow) -> Void
    /// The quick reply and history sheets, presented by the list that holds the section (`agentSheets`).
    @Binding var replying: AgentRow?
    @Binding var history: AgentRow?
    @ObservedObject private var pins = AgentPins.shared
    /// Whether the Working group shows its rows. Kept on this device; folded until the user opens it.
    @AppStorage(AgentsSection.workingExpandedKey) private var workingExpanded = false

    static let workingExpandedKey = "agentsWorkingExpanded"

    var body: some View {
        if !rows.isEmpty {
            let pinned = pins.split(rows)
            let groups = AgentRow.groups(pinned.rest)
            if !pinned.pinned.isEmpty {
                Section {
                    ForEach(pinned.pinned) { row in
                        groupRow(row)
                            .listRowBackground(Color.accentColor.opacity(0.09))
                    }
                } header: {
                    SectionCount(title: "Pinned", count: pinned.pinned.count)
                }
            }
            if !groups.needsYou.isEmpty {
                Section {
                    ForEach(groups.needsYou) { row in
                        attentionRow(row, openID: "needsYouAgent")
                    }
                } header: {
                    SectionCount(title: AgentStatusGroup.needsYou.title, count: groups.needsYou.count)
                }
            }
            if !groups.done.isEmpty {
                Section {
                    ForEach(groups.done) { row in
                        attentionRow(row, openID: "doneAgent")
                    }
                } header: {
                    SectionCount(title: AgentStatusGroup.done.title, count: groups.done.count)
                }
            }
            if !groups.working.isEmpty {
                Section {
                    if workingExpanded {
                        ForEach(groups.working) { row in
                            quietRow(row)
                        }
                    }
                } header: {
                    WorkingHeader(count: groups.working.count, expanded: $workingExpanded)
                }
            }
        }
    }

    static let insets = EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)

    static func workingLabel(count: Int) -> String {
        "\(AgentStatusGroup.working.title), \(count) \(count == 1 ? "agent" : "agents")"
    }

    @ViewBuilder private func groupRow(_ row: AgentRow) -> some View {
        switch row.group {
        case .needsYou: attentionRow(row, openID: "needsYouAgent")
        case .done: attentionRow(row, openID: "doneAgent")
        case .working: quietRow(row)
        }
    }

    private func quietRow(_ row: AgentRow) -> some View {
        let connection = connections.existing(row.machineID)
        return VStack(alignment: .leading, spacing: 6) {
            AgentRowView(row: row, pinned: pins.isPinned(row), open: { open(row) }, openID: "quietAgent")
            if let connection, row.info.state == .running || row.info.state == .starting {
                WorkingPeekTail(peeks: connection.peeks, pane: row.pane)
            }
        }
        .listRowInsets(Self.insets)
        .swipeActions(edge: .trailing) { muteButton(row) }
        .swipeActions(edge: .leading) { pinButton(row) }
        .contextMenu {
            pinButton(row)
            muteButton(row)
            panePolicyMenu(row)
            historyButton(row)
        }
    }

    /// Actionable 44pt+ triage card for Needs you and Done rows.
    private func attentionRow(_ row: AgentRow, openID: String) -> some View {
        let connection = connections.existing(row.machineID)
        return TriageCardRow(
            row: row,
            pinned: pins.isPinned(row),
            openID: openID,
            connection: connection,
            onOpen: { open(row) },
            onReply: { replying = row },
            onResolve: { resolve(row) },
            onPin: { pins.toggle(row) },
            onHistory: { history = row }
        )
        .listRowInsets(Self.insets)
        .swipeActions(edge: .trailing) {
            Button { resolve(row) } label: { Label("Resolve", systemImage: "checkmark") }
                .tint(.green)
            muteButton(row)
        }
        .swipeActions(edge: .leading) {
            pinButton(row)
            if row.acceptsReply, let connection {
                if connection.canReply {
                    Button { replying = row } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                        .tint(.accentColor)
                } else {
                    Button {} label: { Label("Update clothod to reply", systemImage: "arrow.up.circle") }
                        .tint(.gray)
                }
            }
        }
        .contextMenu {
            Button { resolve(row) } label: { Label("Resolve", systemImage: "checkmark") }
            if row.acceptsReply, let connection {
                if connection.canReply {
                    Button { replying = row } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                } else {
                    Text("Update clothod on \(row.machineName) to reply")
                }
            }
            pinButton(row)
            muteButton(row)
            panePolicyMenu(row)
            historyButton(row)
        }
    }

    private func pinButton(_ row: AgentRow) -> some View {
        let pinned = pins.isPinned(row)
        return Button { pins.toggle(row) } label: {
            Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin")
        }
        .tint(.orange)
    }

    @ViewBuilder private func historyButton(_ row: AgentRow) -> some View {
        if let connection = connections.existing(row.machineID), connection.store.hello?.features.contains(.agentHistory) == true {
            Button { history = row } label: { Label("History", systemImage: "clock.arrow.circlepath") }
        }
    }

    @ViewBuilder private func muteButton(_ row: AgentRow) -> some View {
        if let connection = connections.existing(row.machineID), connection.canMute {
            if row.isMuted {
                Button { connection.muteAgent(row.pane, false) } label: { Label("Unmute", systemImage: "bell") }
                    .tint(.indigo)
            } else {
                Button { connection.muteAgent(row.pane, true) } label: { Label("Mute", systemImage: "bell.slash") }
                    .tint(.indigo)
            }
        }
    }

    @ViewBuilder private func panePolicyMenu(_ row: AgentRow) -> some View {
        if let connection = connections.existing(row.machineID), connection.store.features.contains(.alertsV2) {
            PanePolicyMenu(connection: connection, pane: row.pane, notifyMode: row.notifyMode,
                           watchOnce: row.watchOnce, snoozeUntil: row.snoozeUntil)
        }
    }

    private func resolve(_ row: AgentRow) {
        connections.existing(row.machineID)?.ackAgent(row.pane)
    }
}

/// Reusable per-pane notification policy submenu (`notify.set` modes, Watch Until Done, Snooze 15m/1h).
struct PanePolicyMenu: View {
    let connection: MachineConnection
    let pane: PaneID
    let notifyMode: NotifyMode?
    let watchOnce: Bool
    let snoozeUntil: Double?

    private var isSnoozed: Bool {
        snoozeUntil.map { $0 > Date().timeIntervalSince1970 } ?? false
    }

    var body: some View {
        Menu {
            Button {
                connection.setNotifyPolicy(scope: .pane, id: pane, mode: .some(nil))
            } label: {
                Label("Inherit Workspace", systemImage: notifyMode == nil ? "checkmark" : "arrow.uturn.up")
            }
            ForEach(NotifyMode.allCases, id: \.self) { mode in
                Button {
                    connection.setNotifyPolicy(scope: .pane, id: pane, mode: .some(mode))
                } label: {
                    Label(mode.shortTitle, systemImage: notifyMode == mode ? "checkmark" : "bell")
                }
            }
            Divider()
            Button {
                connection.setNotifyPolicy(scope: .pane, id: pane, watchOnce: !watchOnce)
            } label: {
                Label(watchOnce ? "Stop Watching" : "Watch Until Done", systemImage: watchOnce ? "eye.slash" : "eye")
            }
            if isSnoozed {
                Button {
                    connection.setNotifyPolicy(scope: .pane, id: pane, snoozeUntil: .some(nil))
                } label: { Label("Cancel Snooze", systemImage: "bell") }
            } else {
                Button {
                    let until = Date().timeIntervalSince1970 + 15 * 60
                    connection.setNotifyPolicy(scope: .pane, id: pane, snoozeUntil: .some(until))
                } label: { Label("Snooze 15m", systemImage: "moon.zzz") }
                Button {
                    let until = Date().timeIntervalSince1970 + 60 * 60
                    connection.setNotifyPolicy(scope: .pane, id: pane, snoozeUntil: .some(until))
                } label: { Label("Snooze 1h", systemImage: "moon.zzz") }
            }
        } label: {
            Label("Notifications", systemImage: "bell.badge")
        }
    }
}

/// Live 2-line activity tail for visible `Working` rows (`peek.subscribe` + `PeekLines.pick`).
private struct WorkingPeekTail: View {
    @ObservedObject var peeks: PeekStore
    let pane: PaneID

    var body: some View {
        Group {
            if let lines = peeks.tails[pane], !lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(DiffText.display(line))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.tertiarySystemFill).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("workingPeekTail")
            }
        }
        .onAppear { peeks.retain(pane: pane) }
        .onDisappear { peeks.release(pane: pane) }
    }
}

/// Scannable 44pt+ triage card for `Needs you` and `Done` rows: expandable command/summary (up to 6 lines),
/// compact git-delta pill, `DecisionGuard`-protected Allow / Deny / Deny with Reason…, Reply (waiting + done),
/// Resolve, and quick Snooze/Mute overflow menu. An agent that `holdsPickerQuestion` gets its
/// `AgentAnswerPanel` above Resolve.
private struct TriageCardRow: View {
    let row: AgentRow
    let pinned: Bool
    let openID: String
    let connection: MachineConnection?
    let onOpen: () -> Void
    let onReply: () -> Void
    let onResolve: () -> Void
    let onPin: () -> Void
    let onHistory: () -> Void
    @State private var expanded = false

    private var hasPermissionRequest: Bool {
        connection?.canDecide == true && row.wantsAttention && row.info.pendingRequests.first != nil
    }

    private var isLongSummary: Bool {
        (row.summary?.count ?? 0) > 76 || (row.summary?.contains("\n") == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AgentRowView(
                row: row,
                pinned: pinned,
                expanded: expanded,
                showCompactGitPill: true,
                open: onOpen,
                openID: openID
            )

            // Not above the answer panel: it has the question and every option in full.
            if isLongSummary, !showsAnswerPanel {
                Button(expanded ? "Show less" : "Show more") {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
                .accessibilityIdentifier("toggleSummaryExpand")
            }

            if let connection {
                if hasPermissionRequest || connection.answered[row.pane] != nil {
                    PermissionButtons(row: row, connection: connection)
                } else {
                    if showsAnswerPanel {
                        // Antigravity asking with its picker: the question and what may be sent for it, from
                        // the policy alone. Resolve and the menu below stay as they are; Reply is already
                        // gone (`acceptsReplies` is false while the picker is up).
                        AgentAnswerPanel(info: row.info, pane: row.pane, connection: connection,
                                         scopeKey: scopeKey, style: .card, onOpenPane: onOpen)
                    }
                    triageActionsBar(connection: connection)
                }
            }
        }
    }

    private var scopeKey: String {
        "\(row.machineID.uuidString)/\(row.pane)"
    }

    /// The card holds the answer panel: the agent asks with its picker and no permission request (or its
    /// just-given answer) takes the slot first.
    private var showsAnswerPanel: Bool {
        guard let connection, row.info.holdsPickerQuestion else { return false }
        return !(hasPermissionRequest || connection.answered[row.pane] != nil)
    }

    private func triageActionsBar(connection: MachineConnection) -> some View {
        HStack(spacing: 8) {
            if row.acceptsReply, connection.canReply {
                Button(action: onReply) {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                        .frame(minHeight: 44)
                }
                .buttonStyle(TriageActionButtonStyle(fill: Color.accentColor.opacity(0.14), text: .accentColor))
                .accessibilityIdentifier("replyAgent")
            }

            Button(action: onResolve) {
                Label("Resolve", systemImage: "checkmark")
                    .frame(minHeight: 44)
            }
            .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .primary))
            .accessibilityIdentifier("resolveAgent")

            Spacer(minLength: 4)

            Menu {
                if connection.store.features.contains(.alertsV2) {
                    Button {
                        let until = Date().timeIntervalSince1970 + 15 * 60
                        connection.setNotifyPolicy(scope: .pane, id: row.pane, snoozeUntil: .some(until))
                    } label: { Label("Snooze 15m", systemImage: "moon.zzz") }
                    Button {
                        let until = Date().timeIntervalSince1970 + 60 * 60
                        connection.setNotifyPolicy(scope: .pane, id: row.pane, snoozeUntil: .some(until))
                    } label: { Label("Snooze 1h", systemImage: "moon.zzz") }
                    Button {
                        connection.setNotifyPolicy(scope: .pane, id: row.pane, watchOnce: !row.watchOnce)
                    } label: {
                        Label(row.watchOnce ? "Stop Watching" : "Watch Until Done", systemImage: row.watchOnce ? "eye.slash" : "eye")
                    }
                    Divider()
                }
                if connection.canMute {
                    Button { connection.muteAgent(row.pane, !row.isMuted) } label: {
                        Label(row.isMuted ? "Unmute" : "Mute", systemImage: row.isMuted ? "bell" : "bell.slash")
                    }
                }
                Button(action: onPin) {
                    Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin")
                }
                if connection.store.hello?.features.contains(.agentHistory) == true {
                    Button(action: onHistory) { Label("History", systemImage: "clock.arrow.circlepath") }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityLabel("More actions")
            .accessibilityIdentifier("agentMoreActions")
        }
    }
}

/// One agent row header: where it is, expandable command/summary (monospace for permission asks), compact git-delta
/// pill, and machine/kind/age caption.
struct AgentRowView: View {
    let row: AgentRow
    var pinned = false
    var expanded = false
    var showCompactGitPill = false
    var open: (() -> Void)? = nil
    var openID: String? = nil

    private var isPermission: Bool {
        row.wantsAttention && row.info.pendingRequests.first != nil
    }

    var body: some View {
        if let open {
            Button(action: open) { content }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.accessibilityText(row, pinned: pinned))
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier(openID ?? "agentRow")
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.accessibilityText(row, pinned: pinned))
        }
    }

    private var content: some View {
        let group = row.group
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(row.workspace) › \(row.title)")
                    .font(.body.weight(Self.titleWeight(group)))
                    .foregroundStyle(group == .working ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if showCompactGitPill, let compact = ChangeCountText.compact(row.changes) {
                    Text(compact)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .lineLimit(1)
                        .layoutPriority(1)
                        .accessibilityIdentifier("agentGitDelta")
                }
            }
            if let summary = row.summary {
                Text(DiffText.display(summary))
                    .font(isPermission && row.info.pendingRequests.first?.reqKind == .permission ? .callout.monospaced() : .callout)
                    .foregroundStyle(group == .working ? .tertiary : .secondary)
                    .lineLimit(group == .working ? 1 : (expanded ? 6 : 2))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                TimelineView(.everyMinute) { context in
                    (Text(verbatim: "\(row.machineName) · ")
                        + Text(Image(systemName: row.info.kindSymbolName))
                        + Text(verbatim: " " + Self.captionTail(row, now: context.date, includeChanges: !showCompactGitPill))
                        + Text(row.info.state == .error ? " · Error" : "").foregroundStyle(.red).fontWeight(.medium))
                        .monospacedDigit()
                }
                if pinned {
                    Image(systemName: "pin.fill").imageScale(.small).foregroundStyle(Color.accentColor)
                }
                if row.isMuted {
                    Image(systemName: "bell.slash").imageScale(.small)
                }
                if row.isSnoozed() {
                    Image(systemName: "moon.zzz.fill").imageScale(.small).foregroundStyle(.indigo)
                }
                if row.watchOnce {
                    Image(systemName: "eye.fill").imageScale(.small).foregroundStyle(Color.accentColor)
                }
            }
            .font(.footnote)
            .foregroundStyle(.tertiary)
            .lineLimit(2)
            if let progress = row.progress {
                ProgressStrip(progress: progress).accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private static func titleWeight(_ group: AgentStatusGroup) -> Font.Weight {
        switch group {
        case .needsYou: return .semibold
        case .done: return .regular
        case .working: return .medium
        }
    }

    /// The row's last line: "devbox · Claude · 4m", and with the pane's change counts "devbox · Claude · 4m ·
    /// +128 −32 · 6 files".
    static func caption(_ row: AgentRow, now: Date = Date()) -> String {
        "\(row.machineName) · \(captionTail(row, now: now))"
    }

    static func captionTail(_ row: AgentRow, now: Date = Date(), includeChanges: Bool = true) -> String {
        var parts = [row.info.shortKindName]
        // An idle agent says so in words ("devbox · Antigravity · Idle · 4m"), not only to VoiceOver.
        if row.info.readsAsIdle { parts.append(AgentStatusGroup.idleTitle) }
        if let since = row.info.sinceDate { parts.append(age(since, now: now)) }
        if includeChanges, let changes = ChangeCountText.strip(row.changes) { parts.append(changes) }
        return parts.joined(separator: " · ")
    }

    static func accessibilityText(_ row: AgentRow, pinned: Bool = false) -> String {
        var parts = ["\(row.workspace) › \(row.title)"]
        if let summary = row.summary { parts.append(summary) }
        parts.append("\(row.machineName) · \(row.info.shortKindName) · \(row.status)")
        let error = AgentInfo.State.error.label
        if row.info.state == .error, row.status != error { parts.append(error) }
        if let changes = ChangeCountText.spoken(row.changes) { parts.append(changes) }
        if let progress = row.progress { parts.append(progress.spokenText) }
        if pinned { parts.append("Pinned") }
        if row.isMuted { parts.append("Muted") }
        return parts.joined(separator: ", ")
    }
}

/// "Needs you  6": a section's name and how many agents are in it.
private struct SectionCount: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.footnote.weight(.semibold))
        .textCase(nil)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }
}

/// The Working group's header: its name and count like the others, and the whole line is a button that shows
/// or hides the group's rows.
private struct WorkingHeader: View {
    let count: Int
    @Binding var expanded: Bool

    var body: some View {
        Button {
            withAnimation { expanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                Text(AgentStatusGroup.working.title)
                Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.footnote.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AgentsSection.workingLabel(count: count))
        .accessibilityValue(expanded ? "expanded" : "collapsed")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("workingGroup")
    }
}

extension View {
    /// An agent's quick reply and history, for the list that shows an AgentsSection.
    func agentSheets(replying: Binding<AgentRow?>, history: Binding<AgentRow?>, connections: Connections) -> some View {
        sheet(item: history) { row in
            if let connection = connections.existing(row.machineID) {
                AgentHistoryView(connection: connection, pane: row.pane)
            }
        }
        .sheet(item: replying) { row in
            if let connection = connections.existing(row.machineID) {
                QuickReplySheet(row: row, connection: connection)
            }
        }
    }
}

extension AgentRow {
    var summary: String? {
        if wantsAttention, let request = info.pendingRequests.first { return request.question }
        return info.headline.flatMap { $0.isEmpty ? nil : $0 }
    }

    var status: String {
        switch group {
        case .needsYou, .done: return group.title
        case .working: return info.stateLabel
        }
    }

    var statusColor: Color {
        if info.readsAsIdle { return .secondary }
        switch info.state {
        case .waiting: return wantsAttention ? .orange : .secondary
        case .done: return .green
        case .error: return .red
        case .running: return .blue
        case .starting, .unknown: return .secondary
        }
    }
}

extension AgentInfo.State {
    var label: String {
        switch self {
        case .starting: return "Starting"
        case .running: return "Running"
        case .waiting: return "Waiting"
        case .done: return "Done"
        case .error: return "Error"
        case .unknown: return "Unknown"
        }
    }

    var symbol: String {
        switch self {
        case .starting: return "circle.dotted"
        case .running: return "circle.dashed"
        case .waiting: return "exclamationmark.bubble.fill"
        case .done: return "checkmark.circle.fill"
        case .error: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    var color: Color {
        switch self {
        case .starting, .unknown: return .secondary
        case .running: return .blue
        case .waiting: return .orange
        case .done: return .green
        case .error: return .red
        }
    }
}

extension AgentInfo {
    /// The state as the row, the pane header and the triage card word it: "Idle" for an agent that rests and asks
    /// nothing (`readsAsIdle`, the rule the Mac shares), so a resting agent never reads "Done" or "Waiting".
    var stateLabel: String { readsAsIdle ? AgentStatusGroup.idleTitle : state.label }

    /// The state's colour, neutral for an idle agent.
    var stateColor: Color { readsAsIdle ? .secondary : state.color }
}

extension AgentRowView {
    /// How long an agent has been in its state, compact: "now", "1m", "6m", "2h", "3d".
    static func age(_ since: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86400)d"
        }
    }
}

/// 44pt+ Allow, Deny, and Deny with Reason… for an agent's pending permission request (`agent.decide`),
/// protected by `ClothoKit.DecisionGuard`'s 0.5s accidental-tap settle window.
struct PermissionButtons: View {
    let row: AgentRow
    @ObservedObject var connection: MachineConnection
    @StateObject private var guardModel = DecisionGuardModel()
    @State private var note: String?
    @State private var denyingWithReason: PermissionRequest?
    @State private var denyReasonText = ""

    private var activeRequest: PermissionRequest? {
        row.wantsAttention && connection.canDecide ? row.info.pendingRequests.first : nil
    }

    private var activeQuestions: [AskQuestion] {
        guard let request = activeRequest, request.reqKind == .question else { return [] }
        return !request.questions.isEmpty ? request.questions : row.info.pendingQuestions
    }

    private var scopeKey: String {
        "\(row.machineID.uuidString)/\(row.pane)"
    }

    private func requestKey(for request: PermissionRequest) -> String {
        "\(scopeKey)/\(request.id)"
    }

    var body: some View {
        Group {
            if let answered = connection.answered[row.pane] {
                Label(answered == .allow ? "Allowed" : "Denied", systemImage: answered == .allow ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(answered == .allow ? .green : .red)
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("answered")
            } else if let request = activeRequest {
                if request.reqKind == .question, !activeQuestions.isEmpty {
                    StructuredQuestionView(
                        requestKey: requestKey(for: request),
                        requestID: request.id,
                        questions: activeQuestions,
                        guardModel: guardModel,
                        compact: true,
                        onSubmit: { answers in
                            answer(request, .allow, answers: answers)
                        }
                    )
                } else if request.reqKind == .plan {
                    PlanDecisionView(
                        requestKey: requestKey(for: request),
                        requestID: request.id,
                        guardModel: guardModel,
                        compact: false,
                        onApprove: { answer(request, .allow) },
                        onRequestChanges: { reason in answer(request, .deny, reason: reason) }
                    )
                } else {
                    let enabled = guardModel.canDecide(requestID: request.id)
                    HStack(spacing: 8) {
                        Button { answer(request, .allow) } label: {
                            Label("Allow", systemImage: "checkmark")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: .green, text: .white))
                        .accessibilityIdentifier("allowRequest")

                        Button(role: .destructive) { answer(request, .deny) } label: {
                            Label("Deny", systemImage: "xmark")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(TriageActionButtonStyle(fill: Color(.tertiarySystemFill), text: .red))
                        .accessibilityIdentifier("denyRequest")

                        Button {
                            denyReasonText = ""
                            denyingWithReason = request
                        } label: {
                            Image(systemName: "text.bubble")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.red)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Deny with Reason…")
                        .accessibilityIdentifier("denyWithReason")

                        if row.info.pendingRequests.count > 1 {
                            Text("+\(row.info.pendingRequests.count - 1)")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .accessibilityLabel("\(row.info.pendingRequests.count - 1) more waiting after this one")
                        }
                    }
                    .disabled(!enabled)
                    .opacity(guardModel.isSettling ? 0.65 : 1)
                }
            }
            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("decideNote")
            }
        }
        .onAppear { guardModel.sync(requestID: activeRequest?.id, scopeKey: scopeKey) }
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
            if let req = denyingWithReason {
                Text(DiffText.display(req.question))
            }
        }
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

/// HIG-compliant >=44pt rounded action button style for Triage Cards and In-Pane Agent Action Bar.
struct TriageActionButtonStyle: ButtonStyle {
    let fill: Color
    let text: Color
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 12)
            .background(fill, in: RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed || !enabled ? 0.6 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
