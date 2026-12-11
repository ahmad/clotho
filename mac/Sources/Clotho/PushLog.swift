import AppKit
import ClothoKit

// "Why didn't it alert?" — privacy-safe push & alert decision log (`push.log`, clothod 0.1.34).
// Shows only non-sensitive decision metadata (time, decision, tier, agent/state, target label, reason)
// so users can immediately see why a banner or phone push fired, was deferred, batched, or suppressed.

@MainActor
final class PushLogWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    weak var app: AppDelegate?
    private let machinePicker = NSPopUpButton()
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private var machineKeys: [MachineKey] = []
    private(set) var entries: [PushDecisionEntry] = []
    private var loading = false

    init(app: AppDelegate) {
        self.app = app
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 420),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable],
                            backing: .buffered, defer: false)
        panel.title = "Alert & Push Decision Log"
        panel.minSize = NSSize(width: 520, height: 260)
        panel.isFloatingPanel = false
        super.init(window: panel)
        panel.delegate = self

        machinePicker.controlSize = .small
        machinePicker.target = self
        machinePicker.action = #selector(machineChanged)
        machinePicker.setAccessibilityLabel("Machine")

        refreshButton.bezelStyle = .rounded
        refreshButton.controlSize = .small
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)

        summary.font = .systemFont(ofSize: 11)
        summary.textColor = .secondaryLabelColor

        for (id, title, width) in [
            ("time", "Time", 86.0),
            ("decision", "Decision", 96.0),
            ("tier", "Tier", 68.0),
            ("target", "Agent / Target", 180.0),
            ("reason", "Reason", 220.0),
        ] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = width
            col.resizingMask = id == "reason" ? .autoresizingMask : .userResizingMask
            table.addTableColumn(col)
        }
        table.usesAutomaticRowHeights = true
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let bar = NSStackView(views: [machinePicker, NSView(), refreshButton])
        bar.orientation = .horizontal
        bar.alignment = .centerY

        let content = NSView()
        for view in [bar, summary, scroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            summary.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 6),
            summary.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            summary.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        panel.contentView = content
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        rebuildMachines()
        if window?.isVisible != true { window?.center() }
        window?.makeKeyAndOrderFront(nil)
        refresh()
    }

    private func rebuildMachines() {
        guard let app else { return }
        let selectedKey = selectedMachineKey
        machinePicker.removeAllItems()
        let ordered = [AppDelegate.localKey] + app.connections.keys.filter { $0 != AppDelegate.localKey }.sorted()
        machineKeys = ordered.filter { app.connections[$0] != nil }
        for key in machineKeys {
            machinePicker.addItem(withTitle: app.connections[key]?.title ?? key)
        }
        if let selectedKey, let idx = machineKeys.firstIndex(of: selectedKey) {
            machinePicker.selectItem(at: idx)
        } else if let idx = machineKeys.firstIndex(of: app.focusedMachine) {
            machinePicker.selectItem(at: idx)
        }
    }

    private var selectedMachineKey: MachineKey? {
        let idx = machinePicker.indexOfSelectedItem
        return machineKeys.indices.contains(idx) ? machineKeys[idx] : nil
    }

    @objc private func machineChanged() { refresh() }
    @objc private func refreshClicked() { refresh() }

    func refresh() {
        guard !loading, let app, let key = selectedMachineKey, let session = app.connections[key] else { return }
        guard session.store.features.contains(.alertsV2) else {
            entries = []
            summary.stringValue = "\(session.title) runs an older clothod without the alert decision log."
            table.reloadData()
            return
        }
        loading = true
        refreshButton.isEnabled = false
        Task { @MainActor [weak self] in
            defer {
                self?.loading = false
                self?.refreshButton.isEnabled = true
            }
            do {
                let logResult = try await session.store.pushLog(limit: 200)
                guard let self else { return }
                self.entries = logResult.entries.reversed()
                self.summary.stringValue = self.entries.isEmpty
                    ? "No alert or push decisions recorded on \(session.title) yet."
                    : "\(self.entries.count) recent decisions on \(session.title) (newest first; metadata only, no message contents)."
                self.table.reloadData()
            } catch {
                self?.entries = []
                self?.summary.stringValue = "Couldn't load alert log: \((error as? BackendError)?.message ?? error.localizedDescription)"
                self?.table.reloadData()
            }
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        switch tableColumn?.identifier.rawValue {
        case "time":
            let field = NSTextField(labelWithString: AgentHistoryWindowController.time(entry.date))
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            field.textColor = .secondaryLabelColor
            return field
        case "decision":
            let field = NSTextField(labelWithString: Self.formatDecision(entry))
            field.font = .systemFont(ofSize: 11.5, weight: .medium)
            field.textColor = Self.decisionColor(entry.decision)
            return field
        case "tier":
            let tierText = (entry.tier.isEmpty || entry.tier == "unknown") ? "—" : entry.tier
            let field = NSTextField(labelWithString: tierText)
            field.font = .systemFont(ofSize: 11)
            field.textColor = .secondaryLabelColor
            return field
        case "target":
            let store = selectedMachineKey.flatMap { app?.connections[$0]?.store }
            let text = Self.formatTarget(entry, in: store)
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: 11.5)
            field.lineBreakMode = .byTruncatingTail
            field.isSelectable = true
            return field
        default:
            let detail = Self.formatReason(entry)
            let field = NSTextField(wrappingLabelWithString: detail)
            field.font = .systemFont(ofSize: 11.5)
            field.textColor = .secondaryLabelColor
            field.isSelectable = true
            return field
        }
    }

    static func formatDecision(_ entry: PushDecisionEntry) -> String {
        switch entry.decision {
        case "sent": return entry.silent == true ? "Sent (silent)" : "Sent"
        case "cleared", "clear_sent": return "Cleared"
        case "suppressed", "dropped": return "Suppressed"
        case "deferred", "held": return "Deferred"
        case "batched": return "Batched"
        default: return entry.decision.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Formats the target column using local Workspace › Tab resolution when the pane still exists
    /// in `store`, falling back to `Pane <id>`, plus agent/state/label classification metadata.
    static func formatTarget(_ entry: PushDecisionEntry, in store: ModelStore?) -> String {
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

    static func formatReason(_ entry: PushDecisionEntry) -> String {
        var parts: [String] = []
        if let reason = entry.reason, !reason.isEmpty { parts.append(reason) }
        if let devices = entry.devices, devices > 0 {
            parts.append(devices == 1 ? "1 device" : "\(devices) devices")
        }
        return parts.joined(separator: " · ")
    }

    static func decisionColor(_ decision: String) -> NSColor {
        switch decision {
        case "sent": return Theme.success
        case "cleared", "clear_sent": return Theme.accent
        case "suppressed", "dropped": return Theme.dimText
        case "deferred", "held", "batched": return Theme.caution
        default: return Theme.foreground
        }
    }
}

extension AppDelegate {
    @objc func showPushLog(_ sender: Any?) {
        if pushLogWindow == nil { pushLogWindow = PushLogWindowController(app: self) }
        pushLogWindow?.show()
    }
}
