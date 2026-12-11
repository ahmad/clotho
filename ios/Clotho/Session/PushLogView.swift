import ClothoKit
import SwiftUI

/// Privacy-safe formatting helpers for `push.log` (`alerts.v2`, clothod 0.1.34), aligned with macOS's `PushLog`.
enum PushLogFormat {
    static func decision(_ entry: PushDecisionEntry) -> String {
        switch entry.decision {
        case "sent": return entry.silent == true ? "Sent (silent)" : "Sent"
        case "cleared", "clear_sent": return "Cleared"
        case "suppressed", "dropped": return "Suppressed"
        case "deferred", "held": return "Deferred"
        case "batched": return "Batched"
        default: return entry.decision.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func decisionColor(_ decision: String) -> Color {
        switch decision {
        case "sent": return .green
        case "cleared", "clear_sent": return .accentColor
        case "suppressed", "dropped": return .secondary
        case "deferred", "held", "batched": return .orange
        default: return .primary
        }
    }

    /// Resolves live panes locally to `Workspace › Tab`, falling back to `Pane <id>`, plus agent/state metadata.
    /// Never reads or exposes message contents (the daemon's ring buffer never stores them).
    @MainActor
    static func target(_ entry: PushDecisionEntry, in store: ModelStore?) -> String {
        let place: String
        if let store, let loc = store.state.location(of: entry.pane) {
            place = "\(loc.workspace.name) › \(store.displayTitle(of: loc.tab))"
        } else {
            place = "Pane \(entry.pane)"
        }
        if entry.agent == "-" || entry.agent.isEmpty {
            return entry.state == "clear" || entry.state.isEmpty ? place : "\(place) · \(entry.state)"
        }
        let agentName = AgentInfo.shortName(ofKind: entry.agent)
        let showLabel = !entry.label.isEmpty && entry.label != "unknown" && entry.label != entry.state
        let status = showLabel ? "\(entry.state), \(entry.label)" : entry.state
        return "\(place) · \(agentName) (\(status))"
    }

    static func reason(_ entry: PushDecisionEntry) -> String {
        var parts: [String] = []
        if let reason = entry.reason, !reason.isEmpty { parts.append(reason) }
        if let devices = entry.devices, devices > 0 {
            parts.append(devices == 1 ? "1 device" : "\(devices) devices")
        }
        return parts.joined(separator: " · ")
    }

    static func tier(_ entry: PushDecisionEntry) -> String? {
        guard !entry.tier.isEmpty, entry.tier != "unknown" else { return nil }
        return entry.tier
    }
}

/// Privacy-safe "Why didn't it alert?" decision log viewer (`push.log`, clothod 0.1.34).
struct PushLogView: View {
    let availableConnections: [MachineConnection]
    @State private var selectedMachineID: UUID?
    @State private var entries: [PushDecisionEntry] = []
    @State private var loading = false
    @State private var error: String?

    init(connection: MachineConnection) {
        self.availableConnections = [connection]
        _selectedMachineID = State(initialValue: connection.id)
    }

    init(connections: Connections, machines: [Machine]) {
        let list = machines.map { connections.connection(for: $0) }
        self.availableConnections = list
        let initial = list.first(where: { $0.store.isConnected && $0.store.features.contains(.alertsV2) })?.id
            ?? list.first(where: { $0.store.isConnected })?.id
            ?? list.first?.id
        _selectedMachineID = State(initialValue: initial)
    }

    private var activeConnection: MachineConnection? {
        availableConnections.first { $0.id == selectedMachineID } ?? availableConnections.first
    }

    var body: some View {
        List {
            if availableConnections.count > 1 {
                Section {
                    Picker("Machine", selection: Binding(
                        get: { activeConnection?.id ?? UUID() },
                        set: { selectedMachineID = $0 }
                    )) {
                        ForEach(availableConnections, id: \.id) { conn in
                            Text(conn.machine.displayName).tag(conn.id)
                        }
                    }
                    .accessibilityIdentifier("pushLogMachinePicker")
                }
            }

            if let conn = activeConnection {
                if !conn.store.isConnected {
                    Section {
                        Text("Connect to \(conn.machine.displayName) to inspect its alert decisions.")
                            .foregroundStyle(.secondary)
                    }
                } else if !conn.store.features.contains(.alertsV2) {
                    Section {
                        Text("Update clothod on \(conn.machine.displayName) to see why alerts fired, were held, or were suppressed.")
                            .foregroundStyle(.secondary)
                    }
                } else if let error {
                    Section {
                        Text(error).foregroundStyle(.orange)
                    }
                } else if loading && entries.isEmpty {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading recent decisions…").foregroundStyle(.secondary)
                        }
                    }
                } else if entries.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "No decisions yet",
                            systemImage: "bell.badge",
                            description: Text("Recent alert and push decisions on \(conn.machine.displayName) will appear here.")
                        )
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                            PushDecisionRow(entry: entry, store: conn.store)
                        }
                    } header: {
                        Text("\(entries.count) recent decisions (newest first)")
                    } footer: {
                        Text("Privacy-safe metadata only: clothod never logs prompts, replies, commands, or workspace names in the decision log.")
                    }
                }
            } else {
                Section {
                    Text("Add and connect a machine to inspect alert decisions.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Why Didn't It Alert?")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(loading || activeConnection?.store.isConnected != true)
            }
        }
        .refreshable { await load() }
        .task(id: selectedMachineID) { await load() }
    }

    private func load() async {
        guard let conn = activeConnection, conn.store.isConnected, conn.store.features.contains(.alertsV2) else {
            entries = []
            error = nil
            return
        }
        loading = true
        error = nil
        do {
            let result = try await conn.store.pushLog(limit: 200)
            entries = result.entries.reversed()
        } catch {
            entries = []
            self.error = (error as? BackendError)?.message ?? error.localizedDescription
        }
        loading = false
    }
}

private struct PushDecisionRow: View {
    let entry: PushDecisionEntry
    let store: ModelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(PushLogFormat.decision(entry))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PushLogFormat.decisionColor(entry.decision))
                if let tier = PushLogFormat.tier(entry) {
                    Text(tier)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(PushLogFormat.target(entry, in: store))
                .font(.footnote)
                .foregroundStyle(.primary)
            let detail = PushLogFormat.reason(entry)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
