import ClothoKit
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Fast terminal pasting on iOS (Phase 4):
// - Images: off-main-thread (`Task.detached`) downscale to max 2048px longest edge with explicit RGB color
//   space handling (sRGB/Display P3; safely converting grayscale/CMYK/indexed images) + PNG when meaningful
//   alpha is present or JPEG (0.85) when opaque -> single RPC `pane.paste_file` when `.panePaste` is
//   supported, falling back cleanly to legacy `fs.write` on older daemons, with subtle HUD toast feedback.
// - Text: single clipboard read (no triple IPC), routes multi-line / >1 KiB pastes via `pane.paste` when
//   `.panePaste` is supported, rejects > 2 MiB inline upfront with clear message, falls back to raw terminal
//   paste ONLY on `BackendError(code: "unknown_method")`, offers "Paste inline | Paste as File" above
//   `TerminalPaste.largePasteThreshold` (10 KiB), and records into purely in-memory `PasteHistoryStore`.

/// Purely in-memory observable store wrapping `ClothoKit.PasteHistoryBuffer` (zero disk / `UserDefaults`).
@MainActor
final class PasteHistoryStore: ObservableObject {
    static let shared = PasteHistoryStore()

    @Published private(set) var buffer = PasteHistoryBuffer()

    var items: [PasteHistoryItem] { buffer.items }

    @discardableResult
    func record(_ text: String, at date: Date = Date()) -> PasteHistoryItem? {
        guard !text.isEmpty, text.utf8.count <= TerminalPaste.maxPasteFileBytes else { return nil }
        return buffer.record(text, at: date)
    }

    func remove(id: UUID) {
        buffer.remove(id: id)
    }

    func clear() {
        buffer.clear()
    }
}

/// Pure, unit-testable routing policy for smart terminal text pastes.
enum TextPasteRouter {
    enum Route: Equatable, Sendable {
        /// Text exceeds `TerminalPaste.maxPasteTextBytes` (2 MiB): reject inline upfront.
        case rejectTooLargeInline(canPasteAsFile: Bool)
        /// Text exceeds `TerminalPaste.largePasteThreshold` (10 KiB) and daemon supports `pane.paste`.
        case promptLarge(byteCount: Int)
        /// Multi-line or > 1 KiB text when daemon supports `pane.paste`: send via `pane.paste` RPC.
        case rpcPaste
        /// Short single-line paste (<= 1 KiB) or daemon without `pane.paste`: paste directly into terminal.
        case terminalDirect
    }

    static let rpcByteThreshold = 1024

    static func route(text: String, supportsPanePaste: Bool) -> Route {
        let bytes = text.utf8.count
        if bytes > TerminalPaste.maxPasteTextBytes {
            return .rejectTooLargeInline(canPasteAsFile: supportsPanePaste && bytes <= TerminalPaste.maxPasteFileBytes)
        }
        if TerminalPaste.isLargePaste(text) && supportsPanePaste {
            return .promptLarge(byteCount: bytes)
        }
        if supportsPanePaste && (text.contains("\n") || text.contains("\r") || bytes > rpcByteThreshold) {
            return .rpcPaste
        }
        return .terminalDirect
    }

    /// Fallback to raw terminal paste is permitted ONLY when the daemon reports `unknown_method`.
    static func shouldFallbackToRawPaste(on error: Error) -> Bool {
        (error as? BackendError)?.code == "unknown_method"
    }

    static func formattedSize(_ byteCount: Int) -> String {
        if byteCount >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(byteCount) / (1024 * 1024))
        }
        if byteCount >= 1024 {
            return "\(max(1, Int((Double(byteCount) / 1024.0).rounded()))) KB"
        }
        return "\(byteCount) B"
    }
}

enum ImagePaste {
    struct PreparedImage: Equatable, Sendable {
        let data: Data
        let fileExtension: String
        let width: Int
        let height: Int
    }

    enum ClipboardPayload: Equatable, Sendable {
        case text(String)
        case imageData(Data)
    }

    /// Maximum pixel dimension along the longest edge before downscaling.
    static let maxLongestEdge: Int = 2048
    /// Default JPEG quality for opaque screenshots/photos.
    static let defaultJPEGQuality: CGFloat = 0.85

    /// Text wins, as before; an image alone used to paste nothing.
    static func shouldPasteImage(hasText: Bool, hasImage: Bool) -> Bool { hasImage && !hasText }

    /// Where pastes go on a machine, from its home directory.
    static func remoteFolder(home: String) -> String {
        (home.hasSuffix("/") ? home : home + "/") + ".cache/clotho/paste"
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

    /// A path as typed into a shell or agent prompt: special characters escaped with a backslash.
    static func typed(_ path: String) -> String {
        let special = Set(" \t'\"\\()[]{}&;|<>*?$`!#")
        return String(path.flatMap { special.contains($0) ? ["\\", $0] : [$0] })
    }

    /// An image as PNG (legacy helper kept for tests).
    static func png(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return image.pngData()
    }

    /// The clipboard's image as PNG (legacy helper).
    static func png(from pasteboard: UIPasteboard) -> Data? {
        if let png = pasteboard.data(forPasteboardType: "public.png") { return png }
        return pasteboard.image?.pngData()
    }

    // MARK: Single Clipboard Read & NSItemProvider Loading

    /// Reads the clipboard in ONE pasteboard snapshot (eliminating triple `hasStrings`/`hasImages`/`string` IPC).
    /// Text takes precedence over images, matching `shouldPasteImage`.
    static func readClipboardOnce(from pasteboard: UIPasteboard = .general) -> ClipboardPayload? {
        guard let item = pasteboard.items.first else { return nil }
        let textTypes = [UTType.utf8PlainText.identifier, UTType.plainText.identifier, "public.text"]
        for type in textTypes {
            if let value = item[type] {
                if let str = value as? String, !str.isEmpty { return .text(str) }
                if let data = value as? Data, let str = String(data: data, encoding: .utf8), !str.isEmpty {
                    return .text(str)
                }
            }
        }
        let imageTypes = [
            UTType.png.identifier,
            UTType.jpeg.identifier,
            UTType.heic.identifier,
            UTType.tiff.identifier,
            UTType.image.identifier,
        ]
        for type in imageTypes {
            if let value = item[type] {
                if let data = value as? Data, !data.isEmpty { return .imageData(data) }
                if let image = value as? UIImage, let data = image.pngData() { return .imageData(data) }
            }
        }
        return nil
    }

    /// Reads the first text or image payload ONCE from `NSItemProvider`s delivered by `UIPasteControl`
    /// without touching `UIPasteboard.general` (eliminating iOS's "Allow Paste" permission alert).
    static func loadFromItemProviders(_ providers: [NSItemProvider]) async -> ClipboardPayload? {
        guard let provider = providers.first else { return nil }
        let textTypes = [UTType.utf8PlainText.identifier, UTType.plainText.identifier]
        for typeID in textTypes where provider.hasItemConformingToTypeIdentifier(typeID) {
            if let text = await loadText(from: provider, typeIdentifier: typeID), !text.isEmpty {
                return .text(text)
            }
        }
        let imageTypes = [
            UTType.png.identifier,
            UTType.jpeg.identifier,
            UTType.heic.identifier,
            UTType.tiff.identifier,
            UTType.image.identifier,
        ]
        for typeID in imageTypes where provider.hasItemConformingToTypeIdentifier(typeID) {
            if let data = await loadData(from: provider, typeIdentifier: typeID), !data.isEmpty {
                return .imageData(data)
            }
        }
        return nil
    }

    private static func loadText(from provider: NSItemProvider, typeIdentifier: String) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                if let data, let str = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: str)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadData(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    // MARK: Fast Off-Main-Thread Image Downscale & Optimal Encoding

    /// Downscales `rawData` if its longest edge exceeds `maxLongestEdge` (2048px), respects EXIF orientation,
    /// normalizes non-RGB color spaces (grayscale/CMYK/indexed) into RGB while preserving sRGB/Display P3,
    /// and encodes as PNG when meaningful alpha is present or JPEG (0.85) when opaque — guaranteed
    /// `<= TerminalPaste.maxPasteFileBytes` (4 MiB). 100% thread-safe for `Task.detached`.
    static func prepareImage(
        from rawData: Data,
        maxLongestEdge: Int = maxLongestEdge,
        jpegQuality: CGFloat = defaultJPEGQuality
    ) -> PreparedImage? {
        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawOrientation = (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return prepareImage(cgImage: cgImage, orientation: rawOrientation, maxLongestEdge: maxLongestEdge, jpegQuality: jpegQuality)
    }

    static func prepareImage(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        maxLongestEdge: Int = maxLongestEdge,
        jpegQuality: CGFloat = defaultJPEGQuality
    ) -> PreparedImage? {
        let swapped = orientation == .left || orientation == .right || orientation == .leftMirrored || orientation == .rightMirrored
        let origW = swapped ? cgImage.height : cgImage.width
        let origH = swapped ? cgImage.width : cgImage.height
        guard origW > 0, origH > 0 else { return nil }

        let longest = max(origW, origH)
        let targetW: Int
        let targetH: Int
        if longest > maxLongestEdge {
            let scale = Double(maxLongestEdge) / Double(longest)
            targetW = max(1, Int((Double(origW) * scale).rounded()))
            targetH = max(1, Int((Double(origH) * scale).rounded()))
        } else {
            targetW = origW
            targetH = origH
        }

        let needsRender = (targetW != origW || targetH != origH)
            || orientation != .up
            || cgImage.colorSpace?.model != .rgb
        let target: CGImage
        if needsRender {
            target = renderToRGB(cgImage, width: targetW, height: targetH, orientation: orientation) ?? cgImage
        } else {
            target = cgImage
        }

        let hasAlpha = hasMeaningfulAlpha(target)
        if hasAlpha, let pngData = encode(target, type: UTType.png.identifier, quality: nil),
           pngData.count <= TerminalPaste.maxPasteFileBytes {
            return PreparedImage(data: pngData, fileExtension: "png", width: target.width, height: target.height)
        }

        for quality in [jpegQuality, 0.72, 0.55, 0.4] {
            if let jpgData = encode(target, type: UTType.jpeg.identifier, quality: quality),
               jpgData.count <= TerminalPaste.maxPasteFileBytes {
                return PreparedImage(data: jpgData, fileExtension: "jpg", width: target.width, height: target.height)
            }
        }
        return nil
    }

    /// Renders `image` into an explicit 8-bpc RGBA bitmap context in an RGB color space (preserving sRGB or
    /// Display P3 when already RGB, and converting grayscale/CMYK/indexed cleanly into sRGB).
    private static func renderToRGB(
        _ image: CGImage,
        width: Int,
        height: Int,
        orientation: CGImagePropertyOrientation
    ) -> CGImage? {
        let colorSpace = rgbColorSpace(for: image)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.interpolationQuality = .high
        let drawRect = applyOrientationTransform(orientation, to: ctx, width: CGFloat(width), height: CGFloat(height))
        ctx.draw(image, in: drawRect)
        return ctx.makeImage()
    }

    private static func rgbColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb,
           cs.name == CGColorSpace.sRGB || cs.name == CGColorSpace.displayP3 {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func applyOrientationTransform(
        _ orientation: CGImagePropertyOrientation,
        to ctx: CGContext,
        width: CGFloat,
        height: CGFloat
    ) -> CGRect {
        switch orientation {
        case .up:
            return CGRect(x: 0, y: 0, width: width, height: height)
        case .upMirrored:
            ctx.translateBy(x: width, y: 0)
            ctx.scaleBy(x: -1, y: 1)
            return CGRect(x: 0, y: 0, width: width, height: height)
        case .down:
            ctx.translateBy(x: width, y: height)
            ctx.rotate(by: .pi)
            return CGRect(x: 0, y: 0, width: width, height: height)
        case .downMirrored:
            ctx.translateBy(x: 0, y: height)
            ctx.scaleBy(x: 1, y: -1)
            return CGRect(x: 0, y: 0, width: width, height: height)
        case .leftMirrored:
            ctx.translateBy(x: width, y: height)
            ctx.scaleBy(x: -1, y: 1)
            ctx.rotate(by: -.pi / 2)
            return CGRect(x: 0, y: 0, width: height, height: width)
        case .right:
            ctx.translateBy(x: 0, y: height)
            ctx.rotate(by: -.pi / 2)
            return CGRect(x: 0, y: 0, width: height, height: width)
        case .rightMirrored:
            ctx.scaleBy(x: -1, y: 1)
            ctx.rotate(by: .pi / 2)
            return CGRect(x: 0, y: 0, width: height, height: width)
        case .left:
            ctx.translateBy(x: width, y: 0)
            ctx.rotate(by: .pi / 2)
            return CGRect(x: 0, y: 0, width: height, height: width)
        }
    }

    private static func encode(_ image: CGImage, type: String, quality: CGFloat?) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type as CFString, 1, nil) else {
            return nil
        }
        var options: [CFString: Any] = [:]
        if let quality {
            options[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(dest, image, options.isEmpty ? nil : options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Returns `true` if `image` actually has any pixel with alpha < 255 (O(1) bounded 256px sample).
    static func hasMeaningfulAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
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
}

extension MachineConnection {
    /// Fast off-main-thread image paste: downscales to <= 2048px longest edge & encodes as PNG (alpha) or
    /// JPEG 0.85 (opaque) off the main thread, then uploads in a single `pane.paste_file` RPC when `.panePaste`
    /// is supported (falling back cleanly to legacy `fs.write` on older daemons).
    func pasteImage(_ rawData: Data, into host: PaneHostView) {
        let paneID = host.paneID
        let machineName = machine.displayName
        Task { @MainActor in
            let prepared = await Task.detached(priority: .userInitiated) {
                ImagePaste.prepareImage(from: rawData)
            }.value
            guard let prepared else {
                TransferCenter.shared.fail("Paste image", on: self, "The image couldn't be encoded.")
                return
            }
            let name = ImagePaste.imageName(Date(), id: ImagePaste.newID(), ext: prepared.fileExtension)
            if store.features.contains(.panePaste) {
                do {
                    let result = try await store.backend.pasteFile(
                        pane: paneID,
                        name: name,
                        data: prepared.data,
                        pastePath: true
                    )
                    log("paste: image via pane.paste_file (\(result.bytes) bytes) into pane \(paneID) on \(machineName) as \(result.path)")
                    host.onToast?("Pasted image (\(TextPasteRouter.formattedSize(result.bytes)))")
                    return
                } catch {
                    if !TextPasteRouter.shouldFallbackToRawPaste(on: error) {
                        log("paste: pane.paste_file failed on \(machineName): \(error.localizedDescription)")
                        TransferCenter.shared.fail("Paste image", on: self, error.localizedDescription)
                        return
                    }
                }
            }
            pasteImageLegacy(prepared.data, name: name, into: host)
        }
    }

    /// Legacy `fs.write` upload fallback for daemons older than `0.1.37` without `.panePaste`.
    private func pasteImageLegacy(_ imageData: Data, name: String, into host: PaneHostView) {
        let title = "Uploading image…"
        let center = TransferCenter.shared
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("clotho-paste-" + ImagePaste.newID(), isDirectory: true)
        let file = staging.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try imageData.write(to: file)
        } catch {
            return center.fail(title, on: self, "Couldn't stage the image: \(error.localizedDescription)")
        }
        let removeStaging: () -> Void = { try? FileManager.default.removeItem(at: staging) }
        let files: FileBackend
        do {
            files = try fileBackend()
        } catch {
            removeStaging()
            return center.fail(title, on: self, error.localizedDescription)
        }
        guard let home = files.homeDirectory else {
            removeStaging()
            return center.fail(title, on: self, "\(machine.displayName) didn't say where its home folder is.")
        }
        let folder = ImagePaste.remoteFolder(home: home)
        log("paste: image legacy fs.write (\(imageData.count) bytes) into pane \(host.paneID) on \(machine.displayName) as \(name)")
        Task { @MainActor in
            do {
                _ = try await files.mkdir(folder, parents: true)
            } catch where error.fileErrorCode == .exists {
            } catch {
                removeStaging()
                return center.fail(title, on: self, "Couldn't create \(folder): \(error.localizedDescription)")
            }
            center.upload([file], into: folder, on: self, conflict: .replace, title: title, release: removeStaging) { ok in
                guard ok else { return }
                host.terminal.pasteText(ImagePaste.typed(folder + "/" + name))
                host.onToast?("Pasted image (\(TextPasteRouter.formattedSize(imageData.count)))")
            }
            Self.cleanUpPastes(in: folder, on: files)
        }
    }

    /// Smart text paste entry point: records into in-memory `PasteHistoryStore`, rejects >2 MiB inline
    /// upfront, prompts "Paste inline | Paste as File" above 10 KiB, and routes multi-line / >1 KiB text
    /// through `pane.paste` when supported.
    func pasteTextSmart(_ text: String, into host: PaneHostView) {
        guard !text.isEmpty, !host.readOnly else { return }
        PasteHistoryStore.shared.record(text)
        let supportsPanePaste = store.features.contains(.panePaste)
        switch TextPasteRouter.route(text: text, supportsPanePaste: supportsPanePaste) {
        case .rejectTooLargeInline(let canPasteAsFile):
            if canPasteAsFile {
                host.onLargePastePrompt?(text, true)
            } else {
                host.onToast?("Paste too large (2 MiB inline / 4 MiB file limit)")
            }
        case .promptLarge:
            if let prompt = host.onLargePastePrompt {
                prompt(text, false)
            } else {
                pasteTextDirect(text, into: host)
            }
        case .rpcPaste:
            pasteTextDirect(text, into: host)
        case .terminalDirect:
            host.terminal.pasteText(text)
        }
    }

    /// Sends `text` inline: rejects `> TerminalPaste.maxPasteTextBytes` (2 MiB) upfront, routes multi-line
    /// or `> 1 KiB` text through `pane.paste` when supported, and falls back to raw `terminal.pasteText`
    /// ONLY on `BackendError(code: "unknown_method")`.
    func pasteTextDirect(_ text: String, into host: PaneHostView) {
        guard !text.isEmpty, !host.readOnly else { return }
        let bytes = text.utf8.count
        guard bytes <= TerminalPaste.maxPasteTextBytes else {
            host.onToast?("Text exceeds 2 MiB inline paste limit")
            return
        }
        let supportsPanePaste = store.features.contains(.panePaste)
        let useRPC = supportsPanePaste && (text.contains("\n") || text.contains("\r") || bytes > TextPasteRouter.rpcByteThreshold)
        guard useRPC else {
            host.terminal.pasteText(text)
            return
        }
        let paneID = host.paneID
        let machineName = machine.displayName
        Task { @MainActor in
            do {
                let result = try await store.backend.pasteText(pane: paneID, text: text, bracketed: nil)
                if result.bytes >= TextPasteRouter.rpcByteThreshold {
                    host.onToast?("Pasted \(TextPasteRouter.formattedSize(result.bytes))")
                }
            } catch {
                if TextPasteRouter.shouldFallbackToRawPaste(on: error) {
                    host.terminal.pasteText(text)
                } else {
                    log("paste: pane.paste failed on \(machineName): \(error.localizedDescription)")
                    host.onToast?("Paste failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Uploads `text` as a file via `pane.paste_file` (using `TerminalPaste.suggestedFilename`) and pastes
    /// its shell-escaped path into the pane.
    func pasteTextAsFile(_ text: String, into host: PaneHostView) {
        guard !text.isEmpty, !host.readOnly else { return }
        let data = Data(text.utf8)
        guard data.count <= TerminalPaste.maxPasteFileBytes else {
            host.onToast?("File exceeds 4 MiB paste limit")
            return
        }
        guard store.features.contains(.panePaste) else {
            host.onToast?("Update clothod on \(machine.displayName) to paste as file")
            return
        }
        let name = TerminalPaste.suggestedFilename(for: text)
        let paneID = host.paneID
        let machineName = machine.displayName
        Task { @MainActor in
            do {
                let result = try await store.backend.pasteFile(pane: paneID, name: name, data: data, pastePath: true)
                log("paste: text as file (\(result.bytes) bytes) into pane \(paneID) on \(machineName) as \(result.path)")
                host.onToast?("Pasted as \(name)")
            } catch {
                log("paste: pasteTextAsFile failed on \(machineName): \(error.localizedDescription)")
                host.onToast?("Paste as file failed: \(error.localizedDescription)")
            }
        }
    }

    /// Removes pastes older than a week, in the background; failures don't matter.
    static func cleanUpPastes(in folder: String, on files: FileBackend) {
        Task.detached {
            guard let listing = try? await files.listAll(folder) else { return }
            for path in ImagePaste.expired(listing.entries, now: Date()) {
                try? await files.remove(path, recursive: true)
            }
        }
    }
}
