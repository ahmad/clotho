import Foundation

/// Foundation-only paste sizing, safe filename suggestion, and in-memory paste history shared by macOS and iOS.
/// Purely in-memory so `ClothoKit` stays privacy-clean for `ClothoNotify`.
public enum TerminalPaste {
    /// Threshold (10 KiB) above which clients offer non-blocking "Paste as File".
    public static let largePasteThreshold: Int = 10 * 1024
    /// Maximum UTF-8 byte length accepted by `pane.paste` (2 MiB, matching `clothod`).
    public static let maxPasteTextBytes: Int = 2 * 1024 * 1024
    /// Maximum decoded payload size accepted by `pane.paste_file` (4 MiB, matching `clothod`).
    public static let maxPasteFileBytes: Int = 4 * 1024 * 1024

    /// Whether `text` exceeds `largePasteThreshold` (10 KiB) and should offer "Paste as File".
    public static func isLargePaste(_ text: String) -> Bool {
        text.utf8.count > largePasteThreshold
    }

    /// Suggests a clean, allowlisted filename (`paste-YYYYMMDD-HHMMSS.<ext>`) for `pane.paste_file`
    /// based on `text`'s shape (`.json`, `.log`, `.md`, or `.txt`).
    public static func suggestedFilename(for text: String, now: Date = Date()) -> String {
        let ext = detectedExtension(for: text)
        return "paste-\(utcStamp(now)).\(ext)"
    }

    private static func detectedExtension(for text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "txt" }

        // Valid JSON object or array -> .json
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
           let data = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data, options: [])) != nil {
            return "json"
        }

        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).prefix(40)
        // Log output heuristic: timestamped lines, log levels, or stack traces.
        var logHits = 0
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[INFO]") || line.hasPrefix("[WARN]") || line.hasPrefix("[ERROR]")
                || line.hasPrefix("[DEBUG]") || line.hasPrefix("ERROR:") || line.hasPrefix("WARN:")
                || line.hasPrefix("INFO:") || line.hasPrefix("Traceback ") || line.hasPrefix("thread '")
                || line.hasPrefix("    at ") || isISOTimestampPrefix(line) {
                logHits += 1
            }
        }
        if logHits >= 2 { return "log" }

        // Markdown heuristic: headings, fenced code blocks, or multiple bullet/bold lines.
        var mdHits = 0
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("# ") || line.hasPrefix("## ") || line.hasPrefix("### ")
                || line.hasPrefix("```") || line.hasPrefix("~~~") {
                return "md"
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.contains("**") {
                mdHits += 1
            }
        }
        if mdHits >= 3 { return "md" }

        return "txt"
    }

    private static func isISOTimestampPrefix(_ line: String) -> Bool {
        let bytes = Array(line.utf8)
        guard bytes.count >= 19 else { return false }
        // YYYY-MM-DD[T ]HH:MM:SS
        func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
        return isDigit(bytes[0]) && isDigit(bytes[1]) && isDigit(bytes[2]) && isDigit(bytes[3])
            && bytes[4] == 0x2D
            && isDigit(bytes[5]) && isDigit(bytes[6])
            && bytes[7] == 0x2D
            && isDigit(bytes[8]) && isDigit(bytes[9])
            && (bytes[10] == 0x54 || bytes[10] == 0x20)
            && isDigit(bytes[11]) && isDigit(bytes[12])
            && bytes[13] == 0x3A
            && isDigit(bytes[14]) && isDigit(bytes[15])
            && bytes[16] == 0x3A
            && isDigit(bytes[17]) && isDigit(bytes[18])
    }

    private static func utcStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}

/// One entry stored in `PasteHistoryBuffer`.
public struct PasteHistoryItem: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let text: String
    public let date: Date
    public let byteCount: Int

    public init(id: UUID = UUID(), text: String, date: Date = Date()) {
        self.id = id
        self.text = text
        self.date = date
        self.byteCount = text.utf8.count
    }

    /// Safe single-line preview sanitized through `DiffText.display`.
    public var preview: String {
        let flat = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let safe = DiffText.display(flat)
        if safe.count <= 80 { return safe }
        return String(safe.prefix(79)) + "…"
    }

    /// Number of lines in this pasted snippet.
    public var lineCount: Int {
        text.split(separator: "\n", omittingEmptySubsequences: false).count
    }
}

/// Bounded, deduplicated, purely in-memory MRU ring buffer of recent terminal pastes (default 20 items).
/// Purely in-memory (no disk or persistent preference storage).
public struct PasteHistoryBuffer: Equatable, Sendable {
    public static let defaultCapacity = 20

    public let capacity: Int
    /// Most recently pasted item first (`index 0`).
    public private(set) var items: [PasteHistoryItem] = []

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// Records `text` at the head of the ring, deduplicating any earlier identical entry and capping
    /// to `capacity`. Empty text is ignored.
    @discardableResult
    public mutating func record(_ text: String, at date: Date = Date()) -> PasteHistoryItem? {
        guard !text.isEmpty else { return nil }
        items.removeAll { $0.text == text }
        let item = PasteHistoryItem(text: text, date: date)
        items.insert(item, at: 0)
        if items.count > capacity {
            items.removeLast(items.count - capacity)
        }
        return item
    }

    public mutating func remove(id: UUID) {
        items.removeAll { $0.id == id }
    }

    public mutating func clear() {
        items.removeAll()
    }
}
