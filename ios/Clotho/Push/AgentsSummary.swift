import Foundation
import Security

/// What the "Needs you" widget shows (docs/ios-redesign.md, phase 6): agents that need the user, with no
/// terminal text and no agent messages. The app writes it when its agent list changes, the notification
/// extension reconciles each alert's agent and `ny` snapshot, and the widget reads it. It lives in the Keychain
/// group the app and its extensions already share, so the widget needs no App Group.
struct AgentsSummary: Codable, Equatable, Sendable {
    struct Agent: Codable, Equatable, Sendable, Identifiable {
        var machine: UUID
        var machineName: String
        var pane: UInt64
        var workspace: String?
        var kind: String
        var state: String
        /// When it started needing the user (unix seconds).
        var since: Double
        /// The agent's `needs_user`. Optional, so a summary stored by an older app or extension still decodes;
        /// nil reads by the state, as before.
        var needsUser: Bool?
        /// Optional sanitized 1-line headline / ask for privacy-sensitive widget display (Phase 2).
        var headline: String? = nil
        /// Optional tab title for widget rows & fleet board (Phase 2).
        var tabTitle: String? = nil
        /// Optional compact git delta ("+128 −32 · 6f") for widget rows & fleet board (Phase 2).
        var changes: String? = nil
        var id: String { "\(machine.uuidString)/\(pane)" }
        /// False only for a turn that just finished with nothing for the user to do: it lists after the others
        /// and isn't counted.
        var needsYou: Bool { !(state == "done" && needsUser == false) }
    }

    var updated: Double
    var agents: [Agent]
    /// Optional authoritative Tier-1 (`needsYou`) count per machine UUID string from `ny` snapshots or live
    /// connections. Nil on summaries written by older builds.
    var machineCounts: [String: Int]? = nil

    static let empty = AgentsSummary(updated: 0, agents: [])
    /// The widget shows at most this many; more only make the item bigger.
    static let maxAgents = 12

    /// How many need the user: what the widget counts. Plain Done agents are listed but not counted.
    var needingYou: Int { agents.filter(\.needsYou).count }

    /// Total Tier-1 (`needsYou`) badge count across all machines, using authoritative `machineCounts` (from
    /// `ny` or live connections) when present and falling back to listed `agents` per machine otherwise.
    var totalBadgeCount: Int {
        var countsByMachine: [String: Int] = [:]
        for agent in agents where agent.needsYou {
            countsByMachine[agent.machine.uuidString, default: 0] += 1
        }
        if let machineCounts {
            for (machineID, count) in machineCounts {
                countsByMachine[machineID] = max(0, count)
            }
        }
        return countsByMachine.values.reduce(0, +)
    }

    /// Those that need the user first, then newest first; at most `maxAgents`.
    func normalized() -> AgentsSummary {
        let sorted = agents.sorted { ($0.needsYou ? 0 : 1, -$0.since) < ($1.needsYou ? 0 : 1, -$1.since) }
        return AgentsSummary(updated: updated, agents: Array(sorted.prefix(Self.maxAgents)), machineCounts: machineCounts)
    }

    /// An alert's agent added (or replacing the same pane's), for v1 alerts without `ny`.
    func adding(_ agent: Agent, now: Double) -> AgentsSummary {
        var agents = self.agents.filter { $0.id != agent.id }
        agents.append(agent)
        var counts = machineCounts
        counts?.removeValue(forKey: agent.machine.uuidString)
        return AgentsSummary(updated: now, agents: agents, machineCounts: counts?.isEmpty == true ? nil : counts).normalized()
    }

    /// Reconciles one machine against an encrypted v2 alert's `ny` (authoritative active Tier-1 pane IDs) and
    /// optionally adds/replaces the arriving alert's agent. Prunes stale Tier-1 entries for `machine` not in `ny`
    /// while preserving unread Tier-2 `review` (plain `done`) entries.
    func reconciling(machine: UUID, needsYouPanes: [UInt64]?, adding agent: Agent?, now: Double) -> AgentsSummary {
        var list = self.agents
        var counts = machineCounts ?? [:]
        if let ny = needsYouPanes {
            let active = Set(ny)
            list.removeAll { existing in
                existing.machine == machine && existing.needsYou && !active.contains(existing.pane)
            }
            counts[machine.uuidString] = active.count
        } else {
            counts.removeValue(forKey: machine.uuidString)
        }
        if let agent {
            list.removeAll { $0.id == agent.id }
            list.append(agent)
        }
        return AgentsSummary(updated: now, agents: list, machineCounts: counts.isEmpty ? nil : counts).normalized()
    }

    /// Reconciles one machine after a `/v1/clear` background push: drops all `cleared` panes and any Tier-1
    /// pane for `machine` not in `needsYouPanes`, and records the authoritative Tier-1 count for `machine`.
    func reconcilingClear(machine: UUID, cleared: [UInt64], needsYouPanes: [UInt64], now: Double) -> AgentsSummary {
        let clearedSet = Set(cleared)
        let active = Set(needsYouPanes)
        let filtered = agents.filter { agent in
            guard agent.machine == machine else { return true }
            if clearedSet.contains(agent.pane) { return false }
            if agent.needsYou { return active.contains(agent.pane) }
            return true
        }
        var counts = machineCounts ?? [:]
        counts[machine.uuidString] = active.count
        return AgentsSummary(updated: now, agents: filtered, machineCounts: counts).normalized()
    }

    /// Immediately removes one pane after a user action (Allow, Deny, Resolve, Mute, Snooze, Reply) succeeds.
    func removing(machine: UUID, pane: UInt64, now: Double) -> AgentsSummary {
        let removed = agents.first { $0.machine == machine && $0.pane == pane }
        let remaining = agents.filter { !($0.machine == machine && $0.pane == pane) }
        var counts = machineCounts
        if var map = counts, let prev = map[machine.uuidString] {
            if removed?.needsYou ?? true {
                map[machine.uuidString] = max(0, prev - 1)
            }
            counts = map
        }
        return AgentsSummary(updated: now, agents: remaining, machineCounts: counts).normalized()
    }

    // MARK: Keychain

    private static let service = "nyc.amin.clotho.agents-summary"
    private static let account = "summary"

    static func load() -> AgentsSummary {
        for group in [PushKey.accessGroup, nil] as [String?] {
            var query = baseQuery(group: group)
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
               let summary = try? JSONDecoder().decode(AgentsSummary.self, from: data) {
                return summary
            }
        }
        return .empty
    }

    /// Writes it if it changed; true if it did (so callers reload the widget only then).
    @discardableResult
    func save() -> Bool {
        guard let data = try? JSONEncoder().encode(self), self != Self.load() else { return false }
        for group in [PushKey.accessGroup, nil] as [String?] {
            let query = Self.baseQuery(group: group)
            let update = [kSecValueData as String: data] as [String: Any]
            if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecSuccess { return true }
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrSynchronizable as String] = false
            if SecItemAdd(item as CFDictionary, nil) == errSecSuccess { return true }
        }
        return false
    }

    private static func baseQuery(group: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }
}

/// Keychain-backed queue (zero `UserDefaults`) for inline `Resolve` actions triggered from `NeedsYouWidget`.
/// The widget appends `(machine, pane)` and opens the app; `RootView` drains and executes `agent.ack`.
enum PendingWidgetResolve {
    struct Entry: Codable, Equatable, Sendable {
        var machine: UUID
        var pane: UInt64
    }

    private static let service = "nyc.amin.clotho.pending-resolve"
    private static let account = "queue"

    static func enqueue(machine: UUID, pane: UInt64) {
        var items = load()
        let entry = Entry(machine: machine, pane: pane)
        if !items.contains(entry) {
            items.append(entry)
            save(items)
        }
    }

    static func takeAll() -> [Entry] {
        let items = load()
        if !items.isEmpty { save([]) }
        return items
    }

    static func load() -> [Entry] {
        for group in [PushKey.accessGroup, nil] as [String?] {
            var q = baseQuery(group: group)
            q[kSecReturnData as String] = true
            var result: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
               let data = result as? Data,
               let items = try? JSONDecoder().decode([Entry].self, from: data) {
                return items
            }
        }
        return []
    }

    private static func save(_ items: [Entry]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        for group in [PushKey.accessGroup, nil] as [String?] {
            let query = baseQuery(group: group)
            if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess {
                return
            }
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrSynchronizable as String] = false
            if SecItemAdd(item as CFDictionary, nil) == errSecSuccess { return }
        }
    }

    private static func baseQuery(group: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }
}
