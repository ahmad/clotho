import Foundation

/// Cross-machine, deterministic grouping and sorting of agents into `Needs you`, `Done`, and `Working`.
///
/// Fixes sorting drift between Mac and iOS:
/// - Within `Needs you` and `Done`: oldest `since` first (longest-waiting at the top); `nil` `since`
///   ALWAYS sorts last (never `0` vs `.infinity` divergence).
/// - Within `Working`: most recently started (`since` descending) first, `nil` `since` last.
/// - Deterministic tie-breaking by `(machineID, paneID)` so list order never jitters on reconnects.
public struct AgentDirectory: Equatable, Sendable {
    /// Input snapshot for one machine.
    public struct MachineSnapshot: Equatable, Sendable {
        public var machineID: String
        public var machineName: String
        public var state: ModelState
        public var features: Set<Hello.Feature>
        public var settings: DaemonSettings?

        public init(machineID: String, machineName: String, state: ModelState,
                    features: Set<Hello.Feature> = [], settings: DaemonSettings? = nil) {
            self.machineID = machineID
            self.machineName = machineName
            self.state = state
            self.features = features
            self.settings = settings
        }
    }

    /// One agent entry placed in its workspace/tab across machines.
    public struct Entry: Equatable, Sendable, Identifiable {
        public var key: AlertPaneKey
        public var machineName: String
        public var workspace: Workspace
        public var tab: Tab
        public var pane: Pane
        public var info: AgentInfo
        public var tabTitle: String
        public var group: AgentStatusGroup
        public var tier: AlertTier
        public var canReply: Bool

        public var id: AlertPaneKey { key }
        public var machineID: String { key.machine }
        public var paneID: PaneID { key.pane }

        public init(key: AlertPaneKey, machineName: String, workspace: Workspace, tab: Tab, pane: Pane,
                    info: AgentInfo, tabTitle: String, group: AgentStatusGroup, tier: AlertTier, canReply: Bool) {
            self.key = key
            self.machineName = machineName
            self.workspace = workspace
            self.tab = tab
            self.pane = pane
            self.info = info
            self.tabTitle = tabTitle
            self.group = group
            self.tier = tier
            self.canReply = canReply
        }
    }

    /// All entries in canonical section order (`needsYou`, `done`, `working`).
    public var all: [Entry]
    public var needsYou: [Entry]
    public var done: [Entry]
    public var working: [Entry]

    public var isEmpty: Bool { all.isEmpty }
    /// Tier-1 action badge count (matches `AlertCoordinator.badgeCount`).
    public var badgeCount: Int {
        all.reduce(0) { $0 + (AlertCoordinator.countsForBadge($1.info) ? 1 : 0) }
    }

    public init(entries: [Entry]) {
        let grouped = Self.partitionAndSort(entries)
        self.needsYou = grouped.needsYou
        self.done = grouped.done
        self.working = grouped.working
        self.all = grouped.needsYou + grouped.done + grouped.working
    }

    /// Builds a directory from machine snapshots.
    /// - Parameter activeOnly: When `true` (Mac inbox & Overview), uses `AgentInfo.activeStatusGroup`
    ///   (hides idle/resolved/muted non-running agents). When `false` (iOS full list), uses
    ///   `AgentInfo.statusGroup` so every agent appears.
    public static func build(from snapshots: [MachineSnapshot], activeOnly: Bool = true,
                             now: Date = Date()) -> AgentDirectory {
        var entries: [Entry] = []
        for snapshot in snapshots {
            let canReplyMachine = snapshot.features.contains(.paneKeys)
            for pane in snapshot.state.panes {
                guard let info = pane.agent else { continue }
                guard let group = activeOnly ? info.activeStatusGroup : info.statusGroup else { continue }
                guard let location = snapshot.state.location(of: pane.id) else { continue }
                let tabTitle = displayTitle(of: location.tab, in: snapshot.state)
                let tier = AlertCoordinator.effectiveTier(for: info, pane: pane, workspace: location.workspace,
                                                          machine: snapshot.settings, now: now)
                entries.append(Entry(
                    key: AlertPaneKey(machine: snapshot.machineID, pane: pane.id),
                    machineName: snapshot.machineName,
                    workspace: location.workspace,
                    tab: location.tab,
                    pane: pane,
                    info: info,
                    tabTitle: tabTitle,
                    group: group,
                    tier: tier,
                    canReply: canReplyMachine
                ))
            }
        }
        return AgentDirectory(entries: entries)
    }

    /// Cycles cleanly through `needsYou` entries across all machines, returning the next target after
    /// `current` (or the first `needsYou` entry if `current` is nil, not in `needsYou`, or last).
    public func nextNeedsYou(after current: AlertPaneKey?) -> Entry? {
        guard !needsYou.isEmpty else { return nil }
        guard let current, let index = needsYou.firstIndex(where: { $0.key == current }) else {
            return needsYou.first
        }
        return needsYou[(index + 1) % needsYou.count]
    }

    /// Deterministic comparator for any two entries (used by both Mac and iOS).
    /// - Section order: `needsYou` < `done` < `working`.
    /// - Within `needsYou`: oldest `since` first (longest-waiting at the top); `nil` `since` ALWAYS last.
    /// - Within `done` and `working`: newest `since` first (most recent at the top); `nil` `since` ALWAYS last.
    /// - Tie-breaker: `(machineID, paneID)`.
    public static func comesBefore(_ a: Entry, _ b: Entry) -> Bool {
        if a.group != b.group { return a.group.rawValue < b.group.rawValue }
        return comesBeforeWithinGroup(group: a.group, aSince: a.info.since, aKey: a.key,
                                      bSince: b.info.since, bKey: b.key)
    }

    /// Lower-level comparator usable when sorting existing platform entry structs without wrapping.
    public static func comesBeforeWithinGroup(group: AgentStatusGroup,
                                              aSince: Double?, aKey: AlertPaneKey,
                                              bSince: Double?, bKey: AlertPaneKey) -> Bool {
        switch (aSince, bSince) {
        case let (a?, b?) where a != b:
            return group == .needsYou ? a < b : a > b
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return aKey < bKey
        }
    }

    private static func partitionAndSort(_ entries: [Entry]) -> (needsYou: [Entry], done: [Entry], working: [Entry]) {
        var needsYou: [Entry] = []
        var done: [Entry] = []
        var working: [Entry] = []
        for entry in entries {
            switch entry.group {
            case .needsYou: needsYou.append(entry)
            case .done: done.append(entry)
            case .working: working.append(entry)
            }
        }
        needsYou.sort(by: comesBefore)
        done.sort(by: comesBefore)
        working.sort(by: comesBefore)
        return (needsYou, done, working)
    }

    private static func displayTitle(of tab: Tab, in state: ModelState) -> String {
        if let title = tab.title, !title.isEmpty { return title }
        let pane = state.pane(tab.activePane)
        if let title = pane?.displayTitle { return title }
        if let cwd = pane?.cwd { return (cwd as NSString).lastPathComponent }
        return "Shell"
    }
}
