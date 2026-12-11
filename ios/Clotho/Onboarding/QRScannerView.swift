import AVFoundation
import ClothoKit
import SwiftUI
import UIKit

/// Pure helpers bridging `ClothoKit.PairingInvite` into iOS `Machine` onboarding and host-key verification.
/// Strictly non-secret: never imports or expects private keys, passwords, passphrases, or tokens.
enum PairingPrefill {
    /// Pre-fills `machine` and `port` from a validated `PairingInvite` without touching SSH keys or secrets.
    static func apply(_ invite: PairingInvite, to machine: inout Machine, port: inout String) {
        machine.host = invite.profile.host
        machine.port = invite.profile.port
        port = String(invite.profile.port)
        machine.user = invite.profile.user
        machine.name = invite.profile.label
    }

    /// Returns `invite.profile.hostKeyFingerprint` ONLY when `machine` still targets the exact host & port
    /// from `invite` (so manual edits after scanning don't compare against a stale machine's fingerprint).
    static func expectedFingerprint(for machine: Machine, invite: PairingInvite?) -> String? {
        guard let invite,
              let fp = invite.profile.hostKeyFingerprint, !fp.isEmpty,
              machine.host == invite.profile.host,
              machine.port == invite.profile.port else { return nil }
        return fp
    }

    /// Compares the SSH host key presented during TOFU (`openSSH` line) against an optional SHA-256
    /// fingerprint from a `PairingInvite` (`SHA256:<base64>`, tolerating trailing `=` padding differences).
    static func fingerprintMatches(presentedOpenSSH: String, expected: String) -> Bool {
        guard let actual = HostKeys.fingerprint(presentedOpenSSH) else { return false }
        return normalize(actual) == normalize(expected)
    }

    private static func normalize(_ fingerprint: String) -> String {
        fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "=", with: "")
    }
}

/// Transparent confirmation card listing every field carried in a `PairingInvite` (`invite.summaryItems`).
struct PairingInviteSummaryCard: View {
    let invite: PairingInvite
    var onClear: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Paired from Invite", systemImage: "qrcode")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.selection)
                Spacer()
                if let onClear {
                    Button("Clear", action: onClear)
                        .font(.caption.weight(.medium))
                }
            }
            ForEach(Array(invite.summaryItems.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline) {
                    Text(item.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(item.value)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
            }
            Text("Non-secret connection details only — no private keys or passwords are ever included.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.selection.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.selection.opacity(0.35), lineWidth: 0.75))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pairingSummaryCard")
    }
}

/// Camera QR scanner (`AVCaptureSession` + `AVMetadataObject.ObjectType.qr`) with transparent confirmation
/// and a direct `"Paste Link / JSON"` fallback (also used on camera-less devices and Simulator).
struct QRScannerSheet: View {
    let onPaired: (PairingInvite) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var authStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var scannedInvite: PairingInvite?
    @State private var scanError: String?
    @State private var showingPaste = false

    private var hasCamera: Bool {
        AVCaptureDevice.default(for: .video) != nil
    }

    var body: some View {
        NavigationStack {
            Group {
                if let invite = scannedInvite {
                    confirmationView(invite)
                } else if !hasCamera {
                    fallbackView(
                        title: "No Camera Available",
                        message: "Paste a Clotho pairing link (`clotho://pair?...`) or JSON payload from your Mac instead."
                    )
                } else {
                    switch authStatus {
                    case .authorized:
                        ZStack(alignment: .bottom) {
                            QRScannerControllerView(isPaused: scannedInvite != nil) { raw in
                                handleScannedString(raw)
                            }
                            .ignoresSafeArea(edges: .bottom)

                            VStack(spacing: 12) {
                                if let scanError {
                                    Text(scanError)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(Color.orange.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
                                }
                                Text("Point at the QR code in Clotho › Settings › Machines › Pair iPhone")
                                    .font(.caption)
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(.black.opacity(0.65), in: Capsule())
                                Button("Paste Link / JSON Instead") { showingPaste = true }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.black.opacity(0.75))
                                    .accessibilityIdentifier("qrFallbackPasteButton")
                            }
                            .padding(.bottom, 28)
                            .padding(.horizontal, 16)
                        }
                    case .notDetermined:
                        VStack(spacing: 16) {
                            ProgressView("Requesting Camera Access…")
                            Button("Paste Link / JSON Instead") { showingPaste = true }
                                .buttonStyle(.bordered)
                        }
                        .padding(24)
                        .task {
                            let granted = await AVCaptureDevice.requestAccess(for: .video)
                            authStatus = granted ? .authorized : .denied
                        }
                    default:
                        fallbackView(
                            title: "Camera Access Off",
                            message: "Enable camera access for Clotho in Settings to scan QR codes, or paste the pairing link directly."
                        )
                    }
                }
            }
            .navigationTitle("Scan Pairing QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(isPresented: $showingPaste) {
                PastePairingSheet { invite in
                    onPaired(invite)
                    dismiss()
                }
            }
        }
    }

    private func confirmationView(_ invite: PairingInvite) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            PairingInviteSummaryCard(invite: invite)
            Button {
                onPaired(invite)
                dismiss()
            } label: {
                Text("Use These Machine Details")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.selection)
            .accessibilityIdentifier("confirmPairingInvite")

            Button("Scan Again") {
                scannedInvite = nil
                scanError = nil
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)

            Spacer()
        }
        .padding(20)
    }

    private func fallbackView(title: String, message: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "qrcode.viewfinder")
        } description: {
            Text(message)
        } actions: {
            Button("Paste Pairing Link / JSON") { showingPaste = true }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("qrFallbackPasteButton")
        }
    }

    private func handleScannedString(_ raw: String) {
        guard scannedInvite == nil else { return }
        do {
            let invite = try PairingInvite(string: raw)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            scanError = nil
            scannedInvite = invite
        } catch {
            scanError = error.localizedDescription
        }
    }
}

/// Paste-based pairing sheet accepting either `clotho://pair?...` or compact JSON via `ClothoKit.PairingInvite`.
struct PastePairingSheet: View {
    let onPaired: (PairingInvite) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var rawInput = ""
    @FocusState private var focused: Bool

    private var parseResult: Result<PairingInvite, Error>? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Result { try PairingInvite(string: trimmed) }
    }

    private var validInvite: PairingInvite? {
        if case let .success(invite) = parseResult { return invite }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $rawInput)
                        .focused($focused)
                        .font(.caption.monospaced())
                        .frame(minHeight: 110)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("pairingPasteField")
                    Button {
                        if let text = UIPasteboard.general.string {
                            rawInput = text
                        }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .accessibilityIdentifier("pairingPasteClipboard")
                } header: {
                    Text("Pairing Link or JSON")
                } footer: {
                    Text("Paste a clotho://pair?... link or JSON copied from Clotho on your Mac. Any payload containing private keys, passwords, or tokens is rejected.")
                }

                if case let .failure(error) = parseResult {
                    Section {
                        Text(error.localizedDescription)
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("pairingParseError")
                    }
                }

                if let invite = validInvite {
                    Section("Preview") {
                        ForEach(Array(invite.summaryItems.enumerated()), id: \.offset) { _, item in
                            LabeledContent(item.label) {
                                Text(item.value).font(.caption.monospaced())
                            }
                        }
                    }
                }
            }
            .navigationTitle("Paste Pairing Invite")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        if let invite = validInvite {
                            onPaired(invite)
                            dismiss()
                        }
                    }
                    .disabled(validInvite == nil)
                    .accessibilityIdentifier("confirmPairingInvite")
                }
            }
            .onAppear { focused = true }
        }
    }
}

/// Live `AVCaptureSession` QR scanner view controller.
private struct QRScannerControllerView: UIViewControllerRepresentable {
    let isPaused: Bool
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCode = onCode
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.onCode = onCode
        uiViewController.setPaused(isPaused)
    }
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "clotho.qr.capture")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    /// Accessed strictly on `sessionQueue`.
    private var configured = false
    /// Accessed strictly on `sessionQueue`.
    private var sessionPaused = false
    /// Accessed strictly on the main thread (mirrors `isPaused` for `metadataOutput`).
    private var mainPaused = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        configureAndStart()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        let captureSession = session
        sessionQueue.async {
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopSession()
    }

    @objc private func appDidEnterBackground() {
        stopSession()
    }

    @objc private func appWillEnterForeground() {
        guard !mainPaused, view.window != nil else { return }
        startSession()
    }

    func setPaused(_ value: Bool) {
        mainPaused = value
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.sessionPaused = value
            if value {
                if self.session.isRunning { self.session.stopRunning() }
            } else if self.configured, !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self, !self.configured else { return }
            self.configured = true
            self.session.beginConfiguration()
            var ready = false
            if let device = AVCaptureDevice.default(for: .video),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                let output = AVCaptureMetadataOutput()
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    if output.availableMetadataObjectTypes.contains(.qr) {
                        output.metadataObjectTypes = [.qr]
                    }
                    ready = true
                }
            }
            // Always commit configuration BEFORE starting the capture session.
            self.session.commitConfiguration()
            if ready && !self.sessionPaused && !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func startSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.configured, !self.sessionPaused, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    private func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !mainPaused,
              let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              readable.type == .qr,
              let value = readable.stringValue, !value.isEmpty else { return }
        onCode?(value)
    }
}
