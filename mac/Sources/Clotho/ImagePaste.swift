import AppKit
import ClothoKit
import ImageIO

// Fast terminal pasting (images, large text, and paste history):
// - Images: off-main-thread downscale (max 2048px longest edge) + JPEG (0.85) or PNG (when alpha present),
//   sent in a single `pane.paste_file` RPC when the daemon supports `pane.paste`, falling back cleanly
//   to legacy `fs.write` / local temp file on older daemons.
// - Text: records into the in-memory `PasteHistoryBuffer` (`⇧⌘V`), routes multi-line or >1 KiB text via
//   `pane.paste` when supported, and for pastes >10 KiB offers a non-blocking "Large paste (N KB) —
//   Paste inline | Paste as File" bar (plus direct `⌥⇧⌘V` Paste as File).

/// The decisions & image encoder, kept pure so they can be tested without AppKit UI state.
enum ImagePaste {
    enum Key { case command, control }

    struct Context: Equatable {
        var key: Key
        /// The pane is on another machine.
        var remote: Bool
        var hasText: Bool
        var hasImage: Bool
        /// A Claude Code or Codex runs in the pane (from the daemon's agent status).
        var agent: Bool
    }

    enum Action: Equatable {
        /// What the terminal does anyway: a text paste for ⌘V, ^V for ⌃V.
        case terminal
        /// Save the image as a file on the pane's machine and paste its path.
        case imageFile
    }

    struct PreparedImage: Equatable, Sendable {
        let data: Data
        let fileExtension: String
        let width: Int
        let height: Int
    }

    /// Maximum pixel dimension along the longest edge before downscaling.
    static let maxLongestEdge: Int = 2048
    /// Default JPEG quality for opaque screenshots/photos.
    static let defaultJPEGQuality: CGFloat = 0.85

    static func action(_ c: Context) -> Action {
        switch c.key {
        // Text wins, as before. An image alone pasted nothing, here or remotely.
        case .command:
            return c.hasImage && !c.hasText ? .imageFile : .terminal
        // ⌃V is Claude Code's image-paste key, but vim, shells and others use it too. A local agent reads
        // this Mac's clipboard itself, so only a remote agent with an image on the clipboard gets a file.
        case .control:
            return c.remote && c.agent && c.hasImage ? .imageFile : .terminal
        }
    }

    static let agentKinds: Set<String> = ["claude", "codex"]

    /// Where pastes go on a remote machine, from its home directory.
    static func remoteFolder(home: String) -> String { filePath(home, ".cache/clotho/paste") }

    /// Where pastes go on this Mac.
    static var localFolder: String {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "app.clotho.desktop")
            .appendingPathComponent("paste").path
    }

    /// `20261027-150102-a1b2c3`: sorts by time, and the id keeps two pastes in one second apart.
    static func stamp(_ date: Date, id: String) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd-HHmmss"
        return "\(format.string(from: date))-\(id)"
    }

    static func newID() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased() }

    static func imageName(_ date: Date, id: String, ext: String = "png") -> String {
        stamp(date, id: id) + "." + ext
    }

    /// How long pasted files are kept.
    static let lifetime: TimeInterval = 7 * 24 * 3600

    /// Paths in the paste folder older than `lifetime`.
    static func expired(_ entries: [FileEntry], now: Date) -> [String] {
        let cutoff = now.timeIntervalSince1970 - lifetime
        return entries.filter { $0.mtime < cutoff }.map(\.path)
    }

    /// A path as typed into a shell or agent prompt: special characters escaped with a backslash, as
    /// Terminal and iTerm2 do for dropped files.
    static func typed(_ path: String) -> String {
        let special = Set(" \t'\"\\()[]{}&;|<>*?$`!#")
        return String(path.flatMap { special.contains($0) ? ["\\", $0] : [$0] })
    }

    // MARK: Fast Off-Main-Thread Image Downscale & Optimal Encoding

    /// Downscales `cgImage` if its longest edge exceeds `maxLongestEdge` (2048px) and encodes as PNG
    /// when meaningful transparency is present, or JPEG (quality 0.85) when opaque — guaranteed
    /// `<= TerminalPaste.maxPasteFileBytes` (4 MiB). Safe to invoke off the main thread.
    static func prepareImage(from rawData: Data, maxLongestEdge: Int = maxLongestEdge,
                             jpegQuality: CGFloat = defaultJPEGQuality) -> PreparedImage? {
        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return prepareImage(cgImage: cgImage, maxLongestEdge: maxLongestEdge, jpegQuality: jpegQuality)
    }

    static func prepareImage(cgImage: CGImage, maxLongestEdge: Int = maxLongestEdge,
                             jpegQuality: CGFloat = defaultJPEGQuality) -> PreparedImage? {
        let origW = cgImage.width
        let origH = cgImage.height
        guard origW > 0, origH > 0 else { return nil }

        let target: CGImage
        let longest = max(origW, origH)
        if longest > maxLongestEdge {
            let scale = Double(maxLongestEdge) / Double(longest)
            let newW = max(1, Int((Double(origW) * scale).rounded()))
            let newH = max(1, Int((Double(origH) * scale).rounded()))
            target = resize(cgImage, width: newW, height: newH) ?? cgImage
        } else {
            target = cgImage
        }

        let hasAlpha = hasMeaningfulAlpha(target)
        let rep = NSBitmapImageRep(cgImage: target)

        if hasAlpha, let pngData = rep.representation(using: .png, properties: [:]),
           pngData.count <= TerminalPaste.maxPasteFileBytes {
            return PreparedImage(data: pngData, fileExtension: "png", width: target.width, height: target.height)
        }

        // Opaque (or huge transparent image that exceeded 4 MiB as PNG): encode as JPEG 0.85, stepping down if needed.
        for q in [jpegQuality, 0.72, 0.55, 0.4] {
            if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: NSNumber(value: Double(q))]),
               jpg.count <= TerminalPaste.maxPasteFileBytes {
                return PreparedImage(data: jpg, fileExtension: "jpg", width: target.width, height: target.height)
            }
        }
        return nil
    }

    private static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let colorSpace: CGColorSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Returns `true` if `image` actually has any pixel with alpha < 255.
    static func hasMeaningfulAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        // Sample onto a bounded RGBA8 canvas (max 256px) for fast O(1) alpha check without copying 4K buffers.
        let sampleW = min(image.width, 256)
        let sampleH = min(image.height, 256)
        guard sampleW > 0, sampleH > 0 else { return false }
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let ok = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: sampleW,
                    height: sampleH,
                    bitsPerComponent: 8,
                    bytesPerRow: sampleW * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.clear(CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            return true
        }
        guard ok else { return true }
        var i = 3
        while i < pixels.count {
            if pixels[i] < 255 { return true }
            i += 4
        }
        return false
    }

    // MARK: The clipboard

    static func hasText(_ pasteboard: NSPasteboard) -> Bool {
        !(pasteboard.string(forType: .string) ?? "").isEmpty
    }

    static func hasImage(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    /// Raw clipboard image data (PNG or TIFF) for off-main-thread processing.
    static func rawImageData(_ pasteboard: NSPasteboard) -> Data? {
        pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)
    }

    /// The clipboard's image as PNG (legacy helper).
    static func png(_ pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png) { return png }
        guard let tiff = pasteboard.data(forType: .tiff), let image = NSBitmapImageRep(data: tiff) else { return nil }
        return image.representation(using: .png, properties: [:])
    }
}

extension AppDelegate {
    /// Whether an agent (Claude Code, Codex) runs in the pane.
    func paneRunsAgent(_ key: PaneKey) -> Bool {
        guard let agent = connections[key.machine]?.store.state.pane(key.pane)?.agent else { return false }
        return ImagePaste.agentKinds.contains(agent.kind)
    }

    /// Unified paste handler for `⌘V` (Edit ▸ Paste, Pane menu Paste):
    /// 1. Image paste (off-main-thread downscale + optimal PNG/JPEG -> `pane.paste_file` or legacy fallback).
    /// 2. Records text in `pasteHistory` (`⇧⌘V`).
    /// 3. Pastes > 10 KiB show a non-blocking inline "Large paste (N KB) — Paste inline | Paste as File" prompt.
    /// 4. Multi-line or > 1 KiB text routes via `pane.paste` when daemon supports `.panePaste`.
    func handleTerminalPaste(into terminal: PaneTerminalView, key: ImagePaste.Key) -> Bool {
        if pasteImage(into: terminal, key: key) { return true }
        guard key == .command else { return false }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return false }

        pasteHistory.record(text)
        let paneKey = PaneKey(machine: terminal.machine, pane: terminal.paneID)
        guard let session = connections[paneKey.machine],
              let host = paneHosts[paneKey] ?? (terminal.superview as? PaneHostView) else {
            return false
        }

        if TerminalPaste.isLargePaste(text) {
            host.showLargePastePrompt(
                text: text,
                onInline: { [weak self, weak host] in
                    guard let self, let host else { return }
                    self.pasteTextSmart(text, into: host)
                },
                onAsFile: { [weak self, weak host] in
                    guard let self, let host else { return }
                    self.pasteTextAsFile(text, into: host)
                }
            )
            return true
        }

        let isMultiLineOrLarge = text.contains("\n") || text.contains("\r") || text.utf8.count > 1024
        if isMultiLineOrLarge && session.store.features.contains(.panePaste) {
            pasteTextViaDaemon(text, pane: paneKey.pane, session: session, host: host)
            return true
        }
        return false
    }

    /// Pastes `text` inline into `host`, using `pane.paste` when `.panePaste` is supported (otherwise SwiftTerm).
    /// Rejects payloads exceeding `TerminalPaste.maxPasteTextBytes` (2 MiB) up front instead of dumping
    /// megabytes synchronously into the PTY.
    func pasteTextSmart(_ text: String, into host: PaneHostView) {
        guard !text.isEmpty else { return }
        if text.utf8.count > TerminalPaste.maxPasteTextBytes {
            host.showToast("Paste exceeds 2 MiB inline limit — use Paste as File")
            return
        }
        pasteHistory.record(text)
        let key = PaneKey(machine: host.terminal.machine, pane: host.paneID)
        if let session = connections[key.machine], session.store.features.contains(.panePaste) {
            pasteTextViaDaemon(text, pane: key.pane, session: session, host: host)
        } else {
            host.terminal.pasteText(text)
        }
    }

    private func pasteTextViaDaemon(_ text: String, pane: PaneID, session: MachineConnection, host: PaneHostView) {
        guard text.utf8.count <= TerminalPaste.maxPasteTextBytes else {
            host.showToast("Paste exceeds 2 MiB inline limit — use Paste as File")
            return
        }
        let backend = session.store.backend
        Task { @MainActor [weak host] in
            do {
                _ = try await backend.pasteText(pane: pane, text: text, bracketed: nil)
            } catch let error as BackendError where error.code == "unknown_method" {
                log("pane.paste unsupported on pane \(pane); falling back to terminal paste")
                host?.terminal.pasteText(text)
            } catch {
                log("pane.paste failed on pane \(pane): \(error.localizedDescription)")
                host?.showToast("Paste failed")
            }
        }
    }

    /// Uploads `text` as a file (`TerminalPaste.suggestedFilename`) via `pane.paste_file` (or local/legacy fallback)
    /// and pastes its path into `host`.
    func pasteTextAsFile(_ text: String, into host: PaneHostView) {
        guard !text.isEmpty else { return }
        pasteHistory.record(text)
        let data = Data(text.utf8)
        let name = TerminalPaste.suggestedFilename(for: text)
        let key = PaneKey(machine: host.terminal.machine, pane: host.paneID)
        guard let session = connections[key.machine] else { return }

        if data.count > TerminalPaste.maxPasteFileBytes {
            host.showToast("Paste exceeds 4 MiB limit")
            return
        }

        if session.store.features.contains(.panePaste) {
            host.showToast("Pasting as file…")
            let backend = session.store.backend
            Task { @MainActor [weak host] in
                do {
                    _ = try await backend.pasteFile(pane: key.pane, name: name, data: data, pastePath: true)
                    host?.showToast("Pasted as file")
                } catch {
                    log("pane.paste_file (text) failed: \(error.localizedDescription)")
                    host?.showToast("Paste as file failed")
                }
            }
            return
        }

        // Legacy fallback when daemon predates `pane.paste`.
        if session.machine.isLocal {
            let folder = ImagePaste.localFolder
            let path = filePath(folder, name)
            do {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try data.write(to: URL(fileURLWithPath: path))
                host.terminal.pasteText(ImagePaste.typed(path))
                host.showToast("Pasted as file")
                cleanUpPastes(in: folder, on: Self.localFiles)
            } catch {
                showTransferError("Paste as File", session.machine, error.localizedDescription)
            }
            return
        }
        let staging = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("clotho-paste-" + ImagePaste.newID())
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try data.write(to: staging.appendingPathComponent(name))
        } catch {
            showTransferError("Paste as File", session.machine, error.localizedDescription)
            return
        }
        uploadForPaste([staging.appendingPathComponent(name)], into: host.terminal, on: session.machine,
                       title: "Uploading \(name)…", subfolder: false) { try? FileManager.default.removeItem(at: staging) }
    }

    /// `⌥⇧⌘V`: Pastes clipboard text directly as a file into the focused pane.
    @objc func pasteAsFileActivePane(_ sender: Any?) {
        guard let host = focusedPaneHostForAction() else { return }
        pasteAsFile(on: host)
    }

    func pasteAsFile(on host: PaneHostView) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            host.showToast("Clipboard has no text")
            return
        }
        pasteTextAsFile(text, into: host)
    }

    /// `⇧⌘V`: Shows the in-memory Paste History popover anchored to the focused pane.
    @objc func showPasteHistory(_ sender: Any?) {
        if let existing = pasteHistoryPopover, existing.isShown {
            existing.performClose(nil)
            pasteHistoryPopover = nil
            if !isOverviewShown && !isChangesDiffShown { return }
        }
        guard let host = focusedPaneHostForAction() else { return }
        showPasteHistory(on: host)
    }

    func showPasteHistory(on host: PaneHostView) {
        if let existing = pasteHistoryPopover, existing.isShown {
            existing.performClose(nil)
            pasteHistoryPopover = nil
        }
        let vc = PasteHistoryPopoverController(items: pasteHistory.items)
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.contentSize = NSSize(width: 420, height: 340)

        vc.onPasteInline = { [weak self, weak host] item in
            guard let self, let host else { return }
            self.pasteTextSmart(item.text, into: host)
        }
        vc.onPasteAsFile = { [weak self, weak host] item in
            guard let self, let host else { return }
            self.pasteTextAsFile(item.text, into: host)
        }
        vc.onClose = { [weak self, weak host, weak pop] in
            pop?.performClose(nil)
            self?.pasteHistoryPopover = nil
            if let host { self?.returnKeyboard(to: host.terminal) }
        }
        pasteHistoryPopover = pop
        if window.isVisible {
            let anchor = NSRect(x: host.bounds.midX - 1, y: PaneHeader.height + 6, width: 2, height: 2)
            pop.show(relativeTo: anchor, of: host, preferredEdge: .maxY)
        }
    }

    /// ⌘V (the terminal's paste:) or ⌃V in a pane. Returns true when it took the paste: an image is
    /// downscaled/encoded off the main thread and uploaded in a single `pane.paste_file` RPC when
    /// `.panePaste` is supported (falling back to legacy `fs.write` / local cache on older daemons).
    func pasteImage(into terminal: PaneTerminalView, key: ImagePaste.Key) -> Bool {
        let pane = PaneKey(machine: terminal.machine, pane: terminal.paneID)
        guard let session = connections[pane.machine] else { return false }
        let pasteboard = NSPasteboard.general
        let context = ImagePaste.Context(key: key, remote: !session.machine.isLocal, hasText: ImagePaste.hasText(pasteboard),
                                         hasImage: ImagePaste.hasImage(pasteboard), agent: paneRunsAgent(pane))
        guard ImagePaste.action(context) == .imageFile else { return false }
        let machine = session.machine
        guard let rawImage = ImagePaste.rawImageData(pasteboard) else {
            showTransferError("Paste image on \(machine.label)", machine, "The clipboard's image couldn't be read.")
            return true
        }
        let host = paneHosts[pane] ?? (terminal.superview as? PaneHostView)
        let supportsPasteFile = session.store.features.contains(.panePaste)
        host?.showToast("Pasting image…")

        Task.detached(priority: .userInitiated) {
            let prepared = ImagePaste.prepareImage(from: rawImage)
            await MainActor.run { [weak self, weak terminal, weak host] in
                guard let self, let terminal else { return }
                guard let prepared else {
                    self.showTransferError("Paste image on \(machine.label)", machine, "Couldn't encode clipboard image.")
                    return
                }
                let name = ImagePaste.imageName(Date(), id: ImagePaste.newID(), ext: prepared.fileExtension)
                log("paste: image (\(prepared.data.count) bytes, \(prepared.width)x\(prepared.height) .\(prepared.fileExtension)) into pane \(pane.pane) on \(machine.label) as \(name)")

                if supportsPasteFile {
                    let backend = session.store.backend
                    Task { @MainActor [weak host] in
                        do {
                            _ = try await backend.pasteFile(pane: pane.pane, name: name, data: prepared.data, pastePath: true)
                            host?.showToast("Image pasted")
                        } catch {
                            log("pane.paste_file (image) failed on \(machine.label): \(error.localizedDescription)")
                            self.showTransferError("Paste image on \(machine.label)", machine, error.localizedDescription)
                        }
                    }
                    return
                }

                // Legacy fallback for daemons without `pane.paste`.
                if machine.isLocal {
                    let folder = ImagePaste.localFolder
                    let path = filePath(folder, name)
                    do {
                        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                        try prepared.data.write(to: URL(fileURLWithPath: path))
                    } catch {
                        self.showTransferError("Paste image", machine, "Couldn't save the image: \(error.localizedDescription)")
                        return
                    }
                    terminal.pasteText(path)
                    host?.showToast("Image pasted")
                    self.cleanUpPastes(in: folder, on: Self.localFiles)
                    return
                }
                let staging = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("clotho-paste-" + ImagePaste.newID())
                do {
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                    try prepared.data.write(to: staging.appendingPathComponent(name))
                } catch {
                    self.showTransferError("Paste image on \(machine.label)", machine, "Couldn't stage the image: \(error.localizedDescription)")
                    return
                }
                self.uploadForPaste([staging.appendingPathComponent(name)], into: terminal, on: machine, title: "Uploading image…",
                                    subfolder: false) { try? FileManager.default.removeItem(at: staging) }
            }
        }
        return true
    }

    /// Files dropped on a pane. On a remote pane where an agent runs they go to the paste folder (each drop in
    /// its own folder, so names can't clash) and their paths are typed, so the agent attaches them;
    /// otherwise they go to the pane's folder as before. (Option-drop types the local paths, unchanged.)
    func dropFiles(_ urls: [URL], on key: PaneKey) {
        guard let session = connections[key.machine], !session.machine.isLocal, paneRunsAgent(key),
              let terminal = paneHosts[key]?.terminal else {
            return upload(urls, toPane: key)
        }
        uploadForPaste(urls, into: terminal, on: session.machine,
                       title: urls.count == 1 ? "Uploading \(urls[0].lastPathComponent)…" : "Uploading \(urls.count) items…",
                       subfolder: true, then: nil)
    }

    /// Uploads local files to the machine's paste folder and pastes their paths into the pane when done.
    private func uploadForPaste(_ urls: [URL], into terminal: PaneTerminalView, on machine: Machine, title: String,
                                subfolder: Bool, then cleanup: (() -> Void)?) {
        let files: FileBackend
        do {
            files = try fileBackend(for: machine)
        } catch {
            cleanup?()
            return showTransferError(title, machine, error.localizedDescription)
        }
        guard let home = files.homeDirectory else {
            cleanup?()
            return showTransferError(title, machine, "\(machine.label) didn't say where its home folder is.")
        }
        let root = ImagePaste.remoteFolder(home: home)
        let folder = subfolder ? filePath(root, ImagePaste.stamp(Date(), id: ImagePaste.newID())) : root
        Task { @MainActor [self] in
            do {
                _ = try await files.mkdir(folder, parents: true)
            } catch where error.fileErrorCode == .exists {
            } catch {
                cleanup?()
                return showTransferError(title, machine, "Couldn't create \(folder): \(error.localizedDescription)")
            }
            let sources = urls.map { Location(machine: .local, path: $0.path) }
            transfers.start(title: title, sources: sources, to: Location(machine: machine, path: folder)) { ok in
                cleanup?()
                guard ok else { return }
                let paths = urls.map { ImagePaste.typed(filePath(folder, $0.lastPathComponent)) }
                terminal.pasteText(paths.joined(separator: " ") + (subfolder ? " " : ""))
            }
            cleanUpPastes(in: root, on: files)
        }
    }

    /// Removes pastes older than a week, in the background; failures don't matter.
    func cleanUpPastes(in folder: String, on files: FileBackend) {
        Task.detached {
            guard let listing = try? await files.listAll(folder) else { return }
            for path in ImagePaste.expired(listing.entries, now: Date()) {
                try? await files.remove(path, recursive: true)
            }
        }
    }

    /// A failed row in the transfer toast.
    func showTransferError(_ title: String, _ machine: Machine, _ message: String) {
        log("paste failed on \(machine.label): \(message)")
        let failed = transfers.start(title: title, sources: [], to: Location(machine: machine, path: "~"))
        failed.state = .failed(message)
        failed.detail = message
        transferToast.refresh()
    }
}
