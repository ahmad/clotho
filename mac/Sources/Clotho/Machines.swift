import AppKit
import ClothoKit

// Saved SSH machines: adding, editing and removing them, a connection check for machines that aren't
// connected, and the sidebar's machine menu. Connected machines' workspaces are in MachineConnections.swift.

enum MachineStatus: Equatable {
    case unknown, checking, reachable
    case unreachable(String)

    var color: NSColor? {
        switch self {
        case .unknown: return nil
        case .checking: return Theme.dimText
        case .reachable: return Theme.success
        case .unreachable: return Theme.danger
        }
    }

    var summary: String {
        switch self {
        case .unknown: return "Not checked yet"
        case .checking: return "Checking the connection…"
        case .reachable: return "Reachable over SSH"
        case .unreachable(let reason): return "Can't connect: \(reason)"
        }
    }
}

extension AppDelegate {
    /// Saved machines that are switched on, without Local: the ones the sidebar, Agents, ⌘P and the
    /// file browser show. Manage Machines lists every saved machine (`Machine.all()`).
    var remoteMachines: [Machine] { Machine.enabled().filter { !$0.isLocal } }

    /// Switches a saved machine on or off in Clotho. Off closes the connection at once (its bridge and
    /// ssh) and stops every retry; the machine's clothod and shells keep running there, and switching
    /// it back on reconnects and shows them again. This Mac can't be switched off.
    func setMachineEnabled(_ machine: Machine, _ on: Bool) {
        guard !machine.isLocal, let id = machine.id else { return }
        Machine.setEnabled(id, on)
        log("\(machine.label): switched \(on ? "on" : "off")")
        if on {
            machineStatus[id] = .unknown
            if let current = Machine.all().first(where: { $0.id == id }) { connect(current) }
        } else {
            // Its transfers can't go on without the connection: they end as cancelled, not as retries.
            transfers.cancelAll(touching: machine)
            disconnect(machine.key)
            machineStatus[id] = nil
            fileBrowser?.machineSwitchedOff(machine)
        }
        sync()
    }

    // MARK: Connection checks

    /// Runs `ssh <target> true` without prompts, the same way the file browser connects.
    func checkMachine(_ machine: Machine) {
        guard let id = machine.id, machineStatus[id] != .checking else { return }
        machineStatus[id] = .checking
        sync()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status: MachineStatus
            do {
                _ = try SSH.run(machine, "true")
                status = .reachable
            } catch {
                // ssh's own message, minus the "Can't reach <name> over SSH." lead-in.
                let message = error.localizedDescription.replacingOccurrences(of: "Can't reach \(machine.label) over SSH. ", with: "")
                status = .unreachable(message.isEmpty ? "ssh failed" : message)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                machineStatus[id] = status
                sync()
            }
        }
    }

    /// Checks every machine, at most once a minute (on launch and whenever the app comes forward).
    func checkMachinesIfStale() {
        guard Date().timeIntervalSince(lastMachineCheck) > 60 else { return }
        lastMachineCheck = Date()
        remoteMachines.forEach(checkMachine)
    }

    // MARK: Editing

    @objc func addMachine(_ sender: Any?) {
        promptForMachine(editing: nil) { _ in }
    }

    /// Opens the unified Add / Edit Machine sheet (replacing the legacy 2-field NSAlert) with `~/.ssh/config`
    /// host completion, inline `SSHCheck` / `SSHDiagnosis`, auto-connect option, and optional user-confirmed
    /// Agent Status setup after connecting.
    func promptForMachine(editing existing: Machine?, in parent: NSWindow? = nil, then done: @escaping (Machine?) -> Void) {
        let host = parent ?? window!
        guard host.attachedSheet == nil else { return done(nil) }
        let sheet = MachineEditorSheet(editing: existing, sshHosts: SSHConfigHosts.load())
        sheet.onSave = { [weak self, weak host] label, sshTarget, autoConnect, offerHooks in
            guard let self else { return done(nil) }
            let machine = existing?.id.map { Machine.update($0, label: label, target: sshTarget) }
                ?? Machine.add(label: label, target: sshTarget)
            if let id = machine.id { machineStatus[id] = .unknown }
            if let existing, existing.target != sshTarget, connections[existing.key] != nil {
                log("\(machine.label): target changed to \(sshTarget), reconnecting")
                disconnect(existing.key)
                connect(machine)
            } else if autoConnect {
                connect(machine)
            } else {
                checkMachine(machine)
            }
            if offerHooks {
                // Opens the strictly user-confirmed Agent Status sheet once connected; never auto-edits configs.
                let key = machine.key
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak host] in
                    guard let self, connections[key] != nil else { return }
                    setUpAgentHooks(on: key, in: host)
                }
            }
            done(machine)
        }
        sheet.onCancel = { done(nil) }
        host.beginSheet(sheet) { _ in }
    }

    func removeMachine(_ machine: Machine, in parent: NSWindow? = nil) {
        let host = parent ?? window!
        guard machine.isEditable, let id = machine.id, host.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \(machine.label)?"
        alert.informativeText = "This only removes it from Clotho's list. Nothing on the machine changes: its clothod and its shells keep running there, and adding it again shows them."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: host) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            // Its workspaces keep running on the machine; Clotho just stops showing them.
            self?.disconnect(machine.key)
            Machine.remove(id)
            self?.machineStatus[id] = nil
        }
    }

    /// The right-click menu for a machine's header in the sidebar.
    func menu(forMachine key: MachineKey) -> NSMenu {
        let menu = NSMenu()
        let add = { (title: String, action: @escaping () -> Void) in menu.addItem(ClosureMenuItem(title: title, action: action)) }
        let machine = key == Self.localKey ? Machine.local : remoteMachines.first { $0.key == key }
        guard let machine else { return menu }
        let connected = connections[key] != nil
        if connected || machine.isLocal {
            add("New Workspace") { [weak self] in self?.newWorkspace(on: key) }
        } else {
            add("Connect") { [weak self] in self?.connect(machine) }
            add("Connect and Start a Workspace") { [weak self] in self?.connect(machine, startWorkspace: true) }
        }
        add("Browse Files") { [weak self] in self?.showFileBrowser(on: machine) }
        // Agents on this machine show in the sidebar, Overview, menu bar and ⌘P, notify and count toward the
        // Dock badge.
        let monitor = ClosureMenuItem(title: "Monitor Agents") { [weak self] in
            guard let self else { return }
            setMonitorsAgents(key, !monitorsAgents(key))
        }
        monitor.state = monitorsAgents(key) ? .on : .off
        menu.addItem(monitor)
        // The agents' status hooks on this machine, each with its own Install, Update and Remove (never
        // automatically). The title says what there is to do: set up, update, or just look.
        if connected || machine.isLocal {
            add(hooksMenuTitle(key)) { [weak self] in self?.setUpAgentHooks(on: key) }
        }
        add("Pair iPhone via QR Code…") { [weak self] in self?.showPairingSheet(for: machine) }
        guard !machine.isLocal else { return menu }
        if connected {
            add("Reconnect") { [weak self] in self?.connections[key]?.store.backend.reconnectNow() }
            add("Disconnect") { [weak self] in self?.disconnect(key) }
        } else {
            add("Check Connection") { [weak self] in self?.checkMachine(machine) }
        }
        menu.addItem(.separator())
        add("Edit…") { [weak self] in self?.promptForMachine(editing: machine) { _ in } }
        add("Remove…") { [weak self] in self?.removeMachine(machine) }
        add("Manage Machines…") { [weak self] in self?.showMachineManager(nil) }
        return menu
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}

extension AppDelegate {
    /// The sidebar's Create Workspace: on a connected machine at once; on another, it connects first.
    func createWorkspace(on key: MachineKey) {
        if key == Self.localKey || connections[key] != nil { return newWorkspace(on: key) }
        guard let machine = remoteMachines.first(where: { $0.key == key }) else { return }
        connect(machine, startWorkspace: true)
    }
}

/// Read-only `~/.ssh/config` `Host` alias parser for the unified Add/Edit Machine sheet.
enum SSHConfigHosts {
    /// Extracts concrete (non-wildcard, non-negated) `Host` aliases from SSH config text in order.
    static func parse(_ contents: String) -> [String] {
        var hosts: [String] = []
        var seen = Set<String>()
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let withoutComment = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let trimmed = withoutComment.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count >= 2, parts[0].lowercased() == "host" else { continue }
            for token in parts.dropFirst() {
                let alias = String(token)
                guard !alias.isEmpty,
                      !alias.contains("*"),
                      !alias.contains("?"),
                      !alias.hasPrefix("!"),
                      SSHTarget.problem(alias) == nil,
                      seen.insert(alias).inserted else { continue }
                hosts.append(alias)
            }
        }
        return hosts
    }

    static func load(path: String = (NSHomeDirectory() as NSString).appendingPathComponent(".ssh/config")) -> [String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return parse(text)
    }
}

/// Unified Add / Edit Machine sheet with `~/.ssh/config` completion, inline `SSHCheck`/`SSHDiagnosis`,
/// auto-connect toggle, and optional user-confirmed Agent Status setup.
@MainActor
final class MachineEditorSheet: NSWindow, NSComboBoxDelegate {
    let existing: Machine?
    let sshHosts: [String]
    let targetField = NSComboBox()
    let nameField = NSTextField()
    let testButton = NSButton(title: "Test Connection", target: nil, action: nil)
    let spinner = NSProgressIndicator()
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let adviceLabel = NSTextField(wrappingLabelWithString: "")
    let autoConnectCheckbox = NSButton(checkboxWithTitle: "Connect immediately after saving", target: nil, action: nil)
    let offerHooksCheckbox = NSButton(checkboxWithTitle: "Open Agent Status setup after connecting (always asks before editing configs)", target: nil, action: nil)
    let saveButton = NSButton(title: "Add", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    /// Injectable connection probe (defaults to `SSHCheck.run`, overridden in tests).
    var runSSHCheck: (String) async -> SSHCheck.Result = { target in await SSHCheck.run(target: target) }
    var onSave: ((_ label: String, _ target: String, _ autoConnect: Bool, _ offerHooks: Bool) -> Void)?
    var onCancel: (() -> Void)?

    init(editing existing: Machine?, sshHosts: [String]) {
        self.existing = existing
        self.sshHosts = sshHosts
        let width: CGFloat = 460
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: 340),
                   styleMask: [.titled], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = existing == nil ? "Add Machine" : "Edit \(existing!.label)"

        let heading = SettingsStyle.heading(existing == nil ? "Add Machine" : "Edit \(existing!.label)")
        let intro = SettingsStyle.caption("Clotho connects with ssh using your ~/.ssh/config and keys without password prompts.")
        intro.preferredMaxLayoutWidth = width - 40

        targetField.placeholderString = "SSH target: user@host, ~/.ssh/config alias, or Tailscale name"
        targetField.stringValue = existing?.target ?? ""
        targetField.completes = true
        targetField.usesDataSource = false
        targetField.addItems(withObjectValues: sshHosts)
        targetField.delegate = self
        targetField.setAccessibilityLabel("SSH target")

        nameField.placeholderString = "Display name (optional — defaults to host)"
        nameField.stringValue = existing?.label ?? ""
        nameField.setAccessibilityLabel("Machine name")

        testButton.bezelStyle = .rounded
        testButton.controlSize = .small
        testButton.target = self
        testButton.action = #selector(testConnection)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.isHidden = true
        statusLabel.preferredMaxLayoutWidth = width - 40

        adviceLabel.font = SettingsStyle.captionFont
        adviceLabel.textColor = .secondaryLabelColor
        adviceLabel.isSelectable = true
        adviceLabel.isHidden = true
        adviceLabel.preferredMaxLayoutWidth = width - 40

        autoConnectCheckbox.state = existing == nil ? .on : .off
        offerHooksCheckbox.state = .off
        offerHooksCheckbox.isHidden = existing != nil

        saveButton.title = existing == nil ? "Add" : "Save"
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(saveClicked)

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)

        let targetLabel = SettingsStyle.caption("SSH Target", color: .labelColor)
        let nameLabel = SettingsStyle.caption("Display Name", color: .labelColor)
        let testRow = NSStackView(views: [testButton, spinner, NSView()])
        testRow.orientation = .horizontal
        testRow.spacing = 8

        let footer = NSStackView(views: [NSView(), cancelButton, saveButton])
        footer.orientation = .horizontal
        footer.spacing = 8

        let stack = NSStackView(views: [
            heading, intro,
            targetLabel, targetField,
            nameLabel, nameField,
            testRow, statusLabel, adviceLabel,
            autoConnectCheckbox, offerHooksCheckbox,
            footer,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(4, after: targetLabel)
        stack.setCustomSpacing(4, after: nameLabel)
        stack.setCustomSpacing(12, after: intro)
        stack.setCustomSpacing(14, after: offerHooksCheckbox)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalToConstant: width - 40),
            targetField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            nameField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            testRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        contentView = content
        targetField.nextKeyView = nameField
        defaultButtonCell = saveButton.cell as? NSButtonCell
        initialFirstResponder = targetField
        refit()
    }

    private func refit() {
        contentView?.layoutSubtreeIfNeeded()
        if let size = contentView?.fittingSize {
            setContentSize(size)
        }
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        let idx = targetField.indexOfSelectedItem
        guard sshHosts.indices.contains(idx) else { return }
        let host = sshHosts[idx]
        if nameField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
            nameField.stringValue = host
        }
    }

    @objc func testConnection() {
        let target = targetField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else {
            showStatus("Enter an SSH target first.", color: .systemRed, advice: nil)
            return
        }
        if let problem = SSHTarget.problem(target) {
            showStatus("Can't use \"\(target)\"", color: .systemRed, advice: problem)
            return
        }
        testButton.isEnabled = false
        spinner.startAnimation(nil)
        showStatus("Checking SSH connection…", color: .secondaryLabelColor, advice: nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await runSSHCheck(target)
            spinner.stopAnimation(nil)
            testButton.isEnabled = true
            switch result {
            case .ok:
                showStatus("✓ Reachable over SSH", color: .systemGreen, advice: nil)
            case let .failed(diagnosis):
                showStatus(diagnosis.title, color: .systemRed, advice: diagnosis.advice(target: target))
            }
        }
    }

    private func showStatus(_ text: String, color: NSColor, advice: String?) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
        statusLabel.isHidden = false
        if let advice, !advice.isEmpty {
            adviceLabel.stringValue = advice
            adviceLabel.isHidden = false
        } else {
            adviceLabel.stringValue = ""
            adviceLabel.isHidden = true
        }
        refit()
    }

    @objc func saveClicked() {
        let sshTarget = targetField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !sshTarget.isEmpty else {
            showStatus("Enter an SSH target first.", color: .systemRed, advice: nil)
            return
        }
        if let problem = SSHTarget.problem(sshTarget) {
            showStatus("Can't use \"\(sshTarget)\"", color: .systemRed, advice: problem)
            return
        }
        let rawLabel = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let label = rawLabel.isEmpty ? sshTarget : rawLabel
        let autoConnect = autoConnectCheckbox.state == .on
        let offerHooks = !offerHooksCheckbox.isHidden && offerHooksCheckbox.state == .on
        dismissSheet()
        onSave?(label, sshTarget, autoConnect, offerHooks)
    }

    @objc func cancelClicked() {
        dismissSheet()
        onCancel?()
    }

    private func dismissSheet() {
        if let sheetParent { sheetParent.endSheet(self) } else { close() }
    }

    override func cancelOperation(_ sender: Any?) { cancelClicked() }
}
