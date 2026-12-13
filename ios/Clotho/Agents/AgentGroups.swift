import ClothoKit
import Foundation

extension AgentRow {
    /// The row's group, by ClothoKit's rule, which the Mac shares (`AgentInfo.statusGroup`). Only an agent with
    /// the daemon's attention (never a muted or a settling one) is in Needs you or Done; a finished turn is Done
    /// unless the daemon says the user has to act. Everything else, idle and resolved agents too, is Working.
    var group: AgentStatusGroup { info.statusGroup }

    /// The Agents tab's badge: Tier-1 (`action` / Needs you) ONLY via `AlertCoordinator.countsForBadge`.
    /// Plain Done / review turns NEVER inflate the badge.
    static func needsYouCount(_ rows: [AgentRow]) -> Int {
        AlertCoordinator.badgeCount(of: rows.map(\.info))
    }

    /// The rows of each group, in canonical order shared with macOS (`ClothoKit.AgentDirectory`):
    /// - Needs you: oldest `since` first (`nil` `since` ALWAYS last), tie-broken deterministically by `(machineID, paneID)`
    /// - Done: newest `since` first (`nil` `since` ALWAYS last)
    /// - Working: agents at work before idle ones (`AgentInfo.readsAsIdle`), each newest `since` first (`nil`
    ///   `since` ALWAYS last)
    static func groups(_ rows: [AgentRow]) -> (needsYou: [AgentRow], done: [AgentRow], working: [AgentRow]) {
        let by = Dictionary(grouping: rows, by: \.group)
        return (
            (by[.needsYou] ?? []).sorted(by: groupOrder),
            (by[.done] ?? []).sorted(by: groupOrder),
            (by[.working] ?? []).sorted(by: groupOrder)
        )
    }

    /// Canonical ordering delegated to `ClothoKit.AgentDirectory.comesBeforeWithinGroup` (fixes Mac vs iOS
    /// `nil` `since` drift: `nil` `since` ALWAYS sorts last in every group). Within Working, an idle agent
    /// (`AgentInfo.readsAsIdle`) sorts after one that is at work, then the shared order.
    static func groupOrder(_ a: AgentRow, _ b: AgentRow) -> Bool {
        let (groupA, groupB) = (a.group, b.group)
        if groupA != groupB { return groupA.rawValue < groupB.rawValue }
        if groupA == .working, a.info.readsAsIdle != b.info.readsAsIdle { return b.info.readsAsIdle }
        return AgentDirectory.comesBeforeWithinGroup(
            group: groupA,
            aSince: a.info.since, aKey: a.alertKey,
            bSince: b.info.since, bKey: b.alertKey
        )
    }

    /// The pane's change counts for its agent's row, only from a daemon that counts them (feature `git.changes`).
    static func changes(of git: PaneGit?, features: Set<Hello.Feature>?) -> PaneGit.Changes? {
        features?.contains(.gitChanges) == true ? git?.changes : nil
    }

    /// The pane's progress for its agent's row: only from a daemon that reports it (feature `pane.progress`) and
    /// only while the machine is connected (`live`), so a saved model or a lost connection never leaves a bar
    /// standing.
    static func progress(of progress: PaneProgress?, features: Set<Hello.Feature>, live: Bool) -> PaneProgress? {
        live && features.contains(.paneProgress) ? progress : nil
    }
}
