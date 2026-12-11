import AppKit
import ClothoKit
import CoreImage

// Phase 3 Machine Health Telemetry Formatting & "Pair iPhone via QR Code…" Sheet:
// - Displays live privacy-safe `daemon.health` metrics (uptime, panes, clients, serve/holder RSS,
//   sanitized rewrite health) with zero paths, hostnames, or CLI stderr.
// - Generates a CoreImage QR code from `ClothoKit`'s non-secret `PairingInvite` (`clotho://pair?...`)
//   and transparently lists every field included before the user scans it on iOS.

/// Formats `DaemonHealth` telemetry into concise human-readable text.
enum DaemonHealthFormatter {
    static func uptime(_ seconds: UInt64) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        if hours < 24 { return remMinutes > 0 ? "\(hours)h \(remMinutes)m" : "\(hours)h" }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }

    static func memory(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        formatter.allowedUnits = [.useMB, .useGB, .useKB]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func rewriteLabel(_ state: DaemonSettings.RewriteHealth.State) -> String {
        switch state {
        case .ok: return "Rewrite OK"
        case .failing: return "Rewrite failing"
        case .unknown: return "Rewrite idle"
        case .off: return "Rewrite off"
        case .unavailable: return "Rewrite unavailable"
        }
    }

    static func summary(for health: DaemonHealth) -> String {
        var parts: [String] = []
        if !health.version.isEmpty { parts.append("v\(DiffText.display(health.version))") }
        parts.append("up \(uptime(health.uptimeSecs))")
        parts.append("\(health.panes) \(health.panes == 1 ? "pane" : "panes")")
        parts.append("\(health.clients) \(health.clients == 1 ? "client" : "clients")")
        switch (health.serveRssBytes, health.holderRssBytes) {
        case let (serve?, holder?):
            parts.append("\(memory(serve)) serve / \(memory(holder)) holder")
        case let (serve?, nil):
            parts.append("\(memory(serve)) RSS")
        case let (nil, holder?):
            parts.append("\(memory(holder)) holder")
        case (nil, nil):
            break
        }
        if let rw = health.rewriteHealth {
            parts.append(rewriteLabel(rw.state))
        }
        return parts.joined(separator: " · ")
    }
}

/// Renders crisp nearest-neighbor QR code `NSImage`s via CoreImage (`CIQRCodeGenerator`).
enum QRCodeRenderer {
    static func image(for string: String, dimension: CGFloat = 220) -> NSImage? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }

        let scale = max(1, floor(dimension / output.extent.width))
        let transformed = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: dimension, height: dimension))
    }
}

/// Modal sheet displaying a live QR code and transparent field list for pairing an iPhone with a machine.
@MainActor
final class PairingSheet: NSPanel, NSTextFieldDelegate {
    let hostField = NSTextField()
    let portField = NSTextField()
    let userField = NSTextField()
    let labelField = NSTextField()
    let fingerprintField = NSTextField()
    let qrImageView = NSImageView()
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let sharedSummaryLabel = NSTextField(wrappingLabelWithString: "")
    let copyLinkButton = NSButton(title: "Copy Pairing Link", target: nil, action: nil)

    private(set) var currentInvite: PairingInvite?
    var copyToPasteboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    init(profile: MachineProfile) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = "Pair iPhone via QR Code"
        isReleasedWhenClosed = false

        let heading = NSTextField(labelWithString: "Pair iPhone with \(DiffText.display(profile.label))")
        heading.font = .systemFont(ofSize: 15, weight: .semibold)

        let subtitle = NSTextField(wrappingLabelWithString:
            "Scan this QR code in Clotho on iOS to pre-fill this machine's SSH connection. "
            + "Contains connection details only — never private keys, passwords, or push tokens.")
        subtitle.font = .systemFont(ofSize: 11.5)
        subtitle.textColor = .secondaryLabelColor

        qrImageView.imageScaling = .scaleProportionallyUpOrDown
        qrImageView.wantsLayer = true
        qrImageView.layer?.backgroundColor = NSColor.white.cgColor
        qrImageView.layer?.cornerRadius = 10
        qrImageView.layer?.borderWidth = 1
        qrImageView.layer?.borderColor = NSColor.separatorColor.cgColor
        qrImageView.setAccessibilityLabel("Machine pairing QR code")

        hostField.stringValue = profile.host
        hostField.placeholderString = "hostname or IP reachable from iPhone"
        portField.stringValue = "\(profile.port)"
        portField.placeholderString = "22"
        userField.stringValue = profile.user
        userField.placeholderString = "username"
        labelField.stringValue = profile.label
        labelField.placeholderString = "Machine label"
        fingerprintField.stringValue = profile.hostKeyFingerprint ?? ""
        fingerprintField.placeholderString = "Optional SHA256:… host key fingerprint"

        for field in [hostField, portField, userField, labelField, fingerprintField] {
            field.font = .systemFont(ofSize: 12)
            field.controlSize = .small
            field.delegate = self
        }

        func labeledRow(_ caption: String, _ field: NSTextField) -> NSStackView {
            let lbl = NSTextField(labelWithString: caption)
            lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
            lbl.alignment = .right
            lbl.widthAnchor.constraint(equalToConstant: 82).isActive = true
            let row = NSStackView(views: [lbl, field])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            return row
        }

        let form = NSStackView(views: [
            labeledRow("Label:", labelField),
            labeledRow("Host:", hostField),
            labeledRow("Port:", portField),
            labeledRow("User:", userField),
            labeledRow("Host Key:", fingerprintField),
        ])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 6

        sharedSummaryLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        sharedSummaryLabel.textColor = .secondaryLabelColor
        sharedSummaryLabel.isSelectable = true

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .systemRed
        statusLabel.isHidden = true

        copyLinkButton.bezelStyle = .rounded
        copyLinkButton.target = self
        copyLinkButton.action = #selector(copyLinkClicked)

        let doneButton = NSButton(title: "Done", target: self, action: #selector(doneClicked))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"

        let footer = NSStackView(views: [copyLinkButton, NSView(), doneButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        let stack = NSStackView(views: [heading, subtitle, qrImageView, form, sharedSummaryLabel, statusLabel, footer])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        contentView = content

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.widthAnchor.constraint(equalToConstant: 420),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitle.widthAnchor.constraint(equalTo: stack.widthAnchor),
            qrImageView.widthAnchor.constraint(equalToConstant: 196),
            qrImageView.heightAnchor.constraint(equalToConstant: 196),
            form.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sharedSummaryLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        for row in form.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
        }

        regenerateQR()
    }

    func controlTextDidChange(_ obj: Notification) {
        regenerateQR()
    }

    func regenerateQR() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(portText) ?? -1
        let user = userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = labelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let fp = fingerprintField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        let profile = MachineProfile(
            host: host,
            port: port,
            user: user,
            label: label,
            hostKeyFingerprint: fp.isEmpty ? nil : fp
        )
        do {
            let invite = try PairingInvite(profile: profile)
            let url = try invite.url()
            currentInvite = invite
            qrImageView.image = QRCodeRenderer.image(for: url.absoluteString, dimension: 196)
            sharedSummaryLabel.stringValue = "Shared in QR: " + invite.summaryItems.map { "\($0.label)=\($0.value)" }.joined(separator: " · ")
            statusLabel.isHidden = true
            copyLinkButton.isEnabled = true
        } catch {
            currentInvite = nil
            qrImageView.image = nil
            sharedSummaryLabel.stringValue = ""
            statusLabel.stringValue = error.localizedDescription
            statusLabel.isHidden = false
            copyLinkButton.isEnabled = false
        }
    }

    @objc func copyLinkClicked() {
        guard let invite = currentInvite, let url = try? invite.url() else { return }
        copyToPasteboard(url.absoluteString)
        copyLinkButton.title = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.copyLinkButton.title = "Copy Pairing Link"
        }
    }

    @objc private func doneClicked() {
        sheetParent?.endSheet(self, returnCode: .OK)
        close()
    }
}

extension AppDelegate {
    /// Builds a default non-secret `MachineProfile` for `machine` (local or remote SSH).
    func defaultPairingProfile(for machine: Machine) -> MachineProfile {
        let localUser = NSUserName().isEmpty ? "user" : NSUserName()
        if machine.isLocal {
            let host = connections[Self.localKey]?.store.hello?.machine?.hostname
                ?? ProcessInfo.processInfo.hostName
            return MachineProfile(
                host: host.isEmpty ? "localhost" : host,
                port: MachineProfile.defaultPort,
                user: localUser,
                label: ComputerName.current
            )
        }
        let parsed = PairingInvite.parseSSHTarget(machine.target ?? machine.label, defaultUser: localUser)
        return MachineProfile(
            host: parsed.host,
            port: parsed.port,
            user: parsed.user,
            label: machine.label
        )
    }

    /// Presents the "Pair iPhone via QR Code…" sheet for `machine`.
    func showPairingSheet(for machine: Machine, in parent: NSWindow? = nil) {
        let host = parent ?? window!
        guard host.attachedSheet == nil else { return }
        let sheet = PairingSheet(profile: defaultPairingProfile(for: machine))
        host.beginSheet(sheet) { _ in }
    }
}
