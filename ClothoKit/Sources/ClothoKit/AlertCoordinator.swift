import Foundation

/// Canonical identifier for a pane across machines, used for notification IDs, summary holds, and
/// cross-device stale-notification reconciliation.
public struct AlertPaneKey: Hashable, Sendable, Comparable {
    public var machine: String
    public var pane: PaneID

    public init(machine: String, pane: PaneID) {
        self.machine = machine
        self.pane = pane
    }

    public var notificationIdentifier: String {
        AlertCoordinator.notificationIdentifier(machine: machine, pane: pane)
    }

    public static func < (lhs: AlertPaneKey, rhs: AlertPaneKey) -> Bool {
        (lhs.machine, lhs.pane) < (rhs.machine, rhs.pane)
    }
}

/// Canonical UNNotification category identifiers shared by macOS and iOS.
public enum AlertNotificationCategory: String, Sendable, CaseIterable {
    /// Permission request: Allow, Deny, Deny with Reason…, Mute.
    case permission = "agent.permission"
    /// Plan review request (`ExitPlanMode` / `EnterPlanMode`): Approve Plan, Request Changes…, Mute.
    case plan = "agent.plan"
    /// Tier-1 action without a permission request (question / waiting / error): Reply…, Snooze 15m, Mute.
    case question = "agent.question"
    /// Tier-2 review (finished turn): Resolve, Reply…, Mute.
    case review = "agent.review"
}

/// Shared notification & alert policy primitives for macOS, iOS, and `ClothoNotify`.
///
/// Centralizes:
/// - Effective `AlertTier` resolution (`pane` > `workspace` > `machine` overrides, snooze, `watch_once`, `min_turn_secs`)
/// - Tier-1-only badge counting (`action` / `needsYou` ONLY — never plain `review`/`done`)
/// - Canonical notification IDs (`agent.<machine>.<pane>`) and thread IDs (`<machine>/<workspaceID>`)
/// - Stale delivered-notification reconciliation
/// - Enriched `AgentNotice` creation (agent short name + compact git delta)
/// - Detected-agent throttle rules
public enum AlertCoordinator {
    /// How long to wait for the daemon's Haiku summary & final `needs_user` before posting anyway.
    public static let defaultSummaryHoldDelay: TimeInterval = 6
    /// Minimum gap between identical notifications from a detected (non-hook, non-OSC) agent.
    public static let detectedAlertThrottle: TimeInterval = 60

    /// Canonical notification identifier: `"agent.<machine>.<pane>"`.
    public static func notificationIdentifier(machine: String, pane: PaneID) -> String {
        "agent.\(machine).\(pane)"
    }

    /// Parses `"agent.<machine>.<pane>"` back into an `AlertPaneKey`, tolerating dots inside `machine`.
    public static func parseNotificationIdentifier(_ identifier: String) -> AlertPaneKey? {
        let prefix = "agent."
        guard identifier.hasPrefix(prefix) else { return nil }
        let rest = identifier.dropFirst(prefix.count)
        guard let dot = rest.lastIndex(of: ".") else { return nil }
        let machine = String(rest[..<dot])
        guard !machine.isEmpty, let pane = PaneID(rest[rest.index(after: dot)...]) else { return nil }
        return AlertPaneKey(machine: machine, pane: pane)
    }

    /// Canonical notification thread identifier grouping alerts by machine and workspace.
    public static func threadIdentifier(machine: String, workspaceID: WorkspaceID?) -> String {
        workspaceID.map { "\(machine)/\($0)" } ?? machine
    }

    /// Resolves the effective notification mode: pane override > workspace override > machine default > `.smart`.
    public static func effectiveMode(pane: Pane? = nil, workspace: Workspace? = nil,
                                     machine: DaemonSettings? = nil) -> NotifyMode {
        pane?.notifyMode ?? workspace?.notifyMode ?? machine?.notifyMode ?? .smart
    }

    /// Whether notifications are currently snoozed at any enclosing scope.
    public static func isSnoozed(pane: Pane? = nil, workspace: Workspace? = nil,
                                 machine: DaemonSettings? = nil, now: Date = Date()) -> Bool {
        if pane?.isSnoozed(at: now) == true { return true }
        if workspace?.isSnoozed(at: now) == true { return true }
        if let until = machine?.snoozeUntil, until > now.timeIntervalSince1970 { return true }
        return false
    }

    /// Whether one-shot "Watch until done" is armed at any enclosing scope.
    public static func isWatchOnce(pane: Pane? = nil, workspace: Workspace? = nil,
                                   machine: DaemonSettings? = nil) -> Bool {
        pane?.isWatchOnce == true || workspace?.isWatchOnce == true || machine?.watchOnce == true
    }

    /// Computes the effective `AlertTier` for `agent` after applying mute, settle, snooze, and
    /// `pane` > `workspace` > `machine` notification policy.
    public static func effectiveTier(for agent: AgentInfo, pane: Pane? = nil, workspace: Workspace? = nil,
                                     machine: DaemonSettings? = nil, now: Date = Date()) -> AlertTier {
        guard agent.needsAttention else { return .passive }
        if isSnoozed(pane: pane, workspace: workspace, machine: machine, now: now) { return .passive }
        let base = agent.effectiveTier
        guard base != .passive else { return .passive }
        switch effectiveMode(pane: pane, workspace: workspace, machine: machine) {
        case .muted:
            return .passive
        case .actionOnly:
            return base == .action ? .action : .passive
        case .notifyDone:
            return base
        case .smart:
            if base == .action { return .action }
            // When clothod 0.1.34+ (`alerts.v2`) computed `agent.tier`, it has already evaluated
            // `min_turn_secs`, `git_delta`, and `watch_once` (and auto-disarmed `watch_once` on rise).
            // Trust its authoritative `.review` tier rather than re-gating short turns client-side.
            if agent.tier != nil { return base }
            if isWatchOnce(pane: pane, workspace: workspace, machine: machine) { return .review }
            if let minSecs = machine?.minTurnSecs, minSecs > 0,
               let duration = agent.turnDuration, duration < TimeInterval(minSecs) {
                return .passive
            }
            return .review
        }
    }

    /// Returns the alert tier to deliver when transitioning from `before` to `after`, or `nil` if no
    /// notification should be raised.
    public static func alertTierForRise(from before: AgentInfo?, to after: AgentInfo?, pane: Pane? = nil,
                                        workspace: Workspace? = nil, machine: DaemonSettings? = nil,
                                        now: Date = Date()) -> AlertTier? {
        guard let after, after.notifiesRise(from: before) else { return nil }
        let tier = effectiveTier(for: after, pane: pane, workspace: workspace, machine: machine, now: now)
        return tier == .passive ? nil : tier
    }

    /// Whether `agent` should count toward the app/Dock badge: Tier-1 `action` (`needsYou`) ONLY.
    /// Plain `review` / `done` items NEVER increment the badge.
    public static func countsForBadge(_ agent: AgentInfo) -> Bool {
        guard agent.needsAttention else { return false }
        if let tier = agent.tier { return tier == .action }
        return agent.attentionGroup == .needsYou
    }

    /// Total Tier-1 badge count across a sequence of agents.
    public static func badgeCount<S: Sequence>(of agents: S) -> Int where S.Element == AgentInfo {
        agents.reduce(0) { $0 + (countsForBadge($1) ? 1 : 0) }
    }

    /// Total Tier-1 badge count across a sequence of panes.
    public static func badgeCount<S: Sequence>(of panes: S) -> Int where S.Element == Pane {
        panes.reduce(0) { total, pane in
            guard let agent = pane.agent else { return total }
            return total + (countsForBadge(agent) ? 1 : 0)
        }
    }

    /// Returns delivered notification identifiers belonging to Clotho agents (`agent.<machine>.<pane>`)
    /// whose pane is no longer in `activeAttentionKeys` (and optionally scoped to `machines` when only
    /// reconciling connected machines).
    public static func staleNotificationIdentifiers(
        delivered: [String],
        activeAttentionKeys: Set<AlertPaneKey>,
        forMachines machines: Set<String>? = nil
    ) -> [String] {
        delivered.filter { id in
            guard let key = parseNotificationIdentifier(id) else { return false }
            if let machines, !machines.contains(key.machine) { return false }
            return !activeAttentionKeys.contains(key)
        }
    }

    /// Chooses the notification category for an agent alert.
    ///
    /// - Pending permission request -> `.permission` (Allow, Deny, Deny with Reason…, Mute)
    /// - Coding agent when reply is supported:
    ///   - Tier-1 `action` -> `.question` (Reply…, Snooze 15m, Mute)
    ///   - Tier-2 `review` -> `.review` (Resolve, Reply…, Mute)
    /// - OSC notifications, non-coding scripts, or panes that don't accept replies -> `nil`.
    /// - An agent that `holdsPickerQuestion` (Antigravity asking with its picker) -> `nil`: a typed reply
    ///   can't go to it, and a banner can neither wait out the settle time before an answer nor show a
    ///   refusal where the user acted. It is answered in the app.
    public static func notificationCategory(for agent: AgentInfo, canReply: Bool,
                                            hasRequest: Bool) -> AlertNotificationCategory? {
        if agent.holdsPickerQuestion { return nil }
        if hasRequest {
            switch agent.pendingRequests.first?.reqKind ?? .permission {
            case .plan: return .plan
            case .question: return .question
            case .permission: return .permission
            }
        }
        guard canReply, !agent.isOscSourced, AgentKind.of(agent.kind).isCodingAgent else { return nil }
        return agent.effectiveTier == .review ? .review : .question
    }

    /// Only detected agents (non-hook, non-OSC) flicker and need per-state throttling.
    public static func throttlesNotice(_ info: AgentInfo, last: (state: AgentInfo.State, date: Date)?,
                                       now: Date = Date(), interval: TimeInterval = detectedAlertThrottle) -> Bool {
        guard info.isDetected, let last else { return false }
        return last.state == info.state && now.timeIntervalSince(last.date) < interval
    }

    /// Builds an enriched `AgentNotice` including the agent's short name in the subtitle (when the
    /// title uses `placeTitle`, which leads with `"Needs you · Workspace › Tab"`) and compact git
    /// diff delta (`+128 −32 · 6f`) when present.
    public static func notice(info: AgentInfo, machine: String, workspace: String? = nil, cwd: String? = nil,
                              tab: String? = nil, gitChanges: PaneGit.Changes? = nil) -> AgentNotice {
        let usedPlaceTitle = tab != nil
            && AgentNotice.placeTitle(state: info.state.rawValue, needsUser: info.needsUser,
                                      workspace: workspace, tab: tab) != nil
        return AgentNotice(info: info, machine: machine, workspace: workspace, cwd: cwd, tab: tab,
                           gitChanges: gitChanges, includeAgentInSubtitle: usedPlaceTitle)
    }
}

/// Holds a pending notification for up to `wait` seconds (default 6 s) while the daemon's Haiku
/// summary & final `needs_user` arrive (`summary_pending == true`). Posts once when the summary lands
/// or the timer expires, and drops silently if attention clears or the agent moves on.
///
/// Shared by macOS and iOS so both platforms follow identical hold/release semantics.
@MainActor
public final class AlertSummaryHold {
    public var wait: TimeInterval = AlertCoordinator.defaultSummaryHoldDelay
    /// Called when a held alert is dropped (agent resolved, moved to another state, or disappeared).
    public var onDrop: ((AlertPaneKey) -> Void)?

    private let current: (AlertPaneKey) -> AgentInfo?
    private let post: (AlertPaneKey, AgentInfo) -> Void
    private var held: [AlertPaneKey: (state: AgentInfo.State, task: Task<Void, Never>)] = [:]

    public init(current: @escaping (AlertPaneKey) -> AgentInfo?,
                post: @escaping (AlertPaneKey, AgentInfo) -> Void) {
        self.current = current
        self.post = post
    }

    public var isHolding: Bool { !held.isEmpty }
    public func isHolding(_ key: AlertPaneKey) -> Bool { held[key] != nil }

    /// Starts (or replaces) the hold for `key` while waiting on a pending summary for `state`.
    public func hold(_ key: AlertPaneKey, state: AgentInfo.State) {
        cancel(key)
        let delay = max(0, wait)
        let task = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.release(key)
        }
        held[key] = (state, task)
    }

    /// Re-evaluates a held alert whenever the pane's agent updates.
    public func agentChanged(_ key: AlertPaneKey, to info: AgentInfo?) {
        guard let entry = held[key] else { return }
        guard let info, info.needsAttention, info.state == entry.state else {
            drop(key)
            return
        }
        if !info.isSummaryPending {
            release(key)
        }
    }

    /// Cancels and drops any held alert for `key` (for example on `agent.resolved`).
    public func resolve(_ key: AlertPaneKey) {
        guard held[key] != nil else { return }
        drop(key)
    }

    /// Releases `key` immediately if still held and valid, posting the latest `AgentInfo`.
    public func release(_ key: AlertPaneKey) {
        guard let entry = held.removeValue(forKey: key) else { return }
        entry.task.cancel()
        guard let info = current(key), info.needsAttention, info.state == entry.state else {
            onDrop?(key)
            return
        }
        post(key, info)
    }

    /// Cancels any hold for `key` without invoking `onDrop` or `post`.
    public func cancel(_ key: AlertPaneKey) {
        held.removeValue(forKey: key)?.task.cancel()
    }

    /// Cancels all held alerts.
    public func cancelAll() {
        for entry in held.values { entry.task.cancel() }
        held.removeAll()
    }

    private func drop(_ key: AlertPaneKey) {
        held.removeValue(forKey: key)?.task.cancel()
        onDrop?(key)
    }
}
