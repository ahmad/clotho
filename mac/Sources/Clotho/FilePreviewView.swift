import AppKit
import ClothoKit
import PDFKit
import UniformTypeIdentifiers
import WebKit

// Inline file preview shown over the pane area when the user clicks a file path or OSC 8 file link
// in any terminal pane (Claude Code, Codex, Antigravity, or shell) on any machine (local or remote).
//
// Like `ChangesDiffView`, it creates no shell and nothing on the daemon; panes beneath keep their
// layout and size, and `‹ Back`, `Esc`, or `⌘W` return straight to the terminal.
// - HTML (`.html`, `.htm`): rendered live in a sandboxed `WKWebView` (with a `clotho-file://` scheme
//   handler so relative CSS/JS/images on remote machines also load!) plus a `Source` toggle.
// - Markdown (`.md`, `.markdown`, `.mdx`): rendered with clean dark/light typography, tables, task
//   lists, code blocks, and images, plus a `Source` toggle.
// - Code / text: line-numbered, syntax-highlighted (`DiffSyntax`) viewer with `:line` jump & highlight
//   and inline `⌘F` find.
// - Images & PDFs: native `NSImageView` and `PDFView`.
// - Website URLs clicked inside HTML/Markdown previews open in the user's default browser.

/// How a file is rendered inline in `FilePreviewView`.
enum FilePreviewKind: Equatable, Sendable {
    case html
    case markdown
    case svg
    case image
    case pdf
    case code
    case binary

    var supportsPreviewToggle: Bool {
        switch self {
        case .html, .markdown, .svg: return true
        default: return false
        }
    }

    static func classify(path: String, data: Data? = nil) -> FilePreviewKind {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return .html
        case "md", "markdown", "mdx": return .markdown
        case "svg": return .svg
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "tif", "heic", "ico": return .image
        case "pdf": return .pdf
        default:
            if let data {
                // Check leading bytes for NUL or invalid UTF-8 to avoid dumping binary blobs as text.
                let probe = data.prefix(8192)
                if probe.contains(0) { return .binary }
                if String(data: data, encoding: .utf8) == nil && String(data: data, encoding: .isoLatin1) == nil {
                    return .binary
                }
            }
            return .code
        }
    }

    static func mimeType(for path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs", "cjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "pdf": return "application/pdf"
        case "xml": return "application/xml; charset=utf-8"
        case "md", "markdown", "txt", "csv", "tsv": return "text/plain; charset=utf-8"
        default:
            if let ut = UTType(filenameExtension: ext), let mime = ut.preferredMIMEType {
                return mime
            }
            return "application/octet-stream"
        }
    }
}

/// Pure, XSS-safe Markdown-to-HTML renderer for inline preview (tables, headings, fenced code,
/// task lists, blockquotes, links, and relative images).
enum FilePreviewMarkdown {
    static func renderHTML(_ raw: String, isDark: Bool, title: String) -> String {
        let clean = SafeMarkdown.sanitize(raw, maxCharacters: 512_000)
        let lines = clean.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var body = ""
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fence = String(trimmed.prefix(3))
                let lang = escapeHTML(String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces))
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                let langAttr = lang.isEmpty ? "" : " data-lang=\"\(lang)\""
                body += "<pre\(langAttr)><code>\(escapeHTML(codeLines.joined(separator: "\n")))</code></pre>\n"
                continue
            }

            // Horizontal rule
            if isHorizontalRule(trimmed) {
                body += "<hr>\n"
                i += 1
                continue
            }

            // Heading (# .. ######)
            if let (level, text) = parseHeading(trimmed) {
                body += "<h\(level)>\(renderInline(text))</h\(level)>\n"
                i += 1
                continue
            }

            // GFM Table (header row + separator row containing `---`)
            if line.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(line)
                i += 2
                body += "<table><thead><tr>"
                for h in headers { body += "<th>\(renderInline(h))</th>" }
                body += "</tr></thead><tbody>\n"
                while i < lines.count {
                    let rowLine = lines[i]
                    let rowTrim = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrim.isEmpty || !rowTrim.contains("|") { break }
                    let cols = splitTableRow(rowLine)
                    body += "<tr>"
                    for c in cols { body += "<td>\(renderInline(c))</td>" }
                    body += "</tr>\n"
                    i += 1
                }
                body += "</tbody></table>\n"
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var content = String(t.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    i += 1
                }
                body += "<blockquote>\(renderInline(quoteLines.joined(separator: "<br>")))</blockquote>\n"
                continue
            }

            // Unordered list (including task items `- [x]` / `- [ ]`)
            if isBullet(trimmed) {
                body += "<ul>\n"
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard isBullet(t) else { break }
                    let rest = String(t.dropFirst(2))
                    if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
                        body += "<li class=\"task\"><input type=\"checkbox\" checked disabled> \(renderInline(String(rest.dropFirst(4))))</li>\n"
                    } else if rest.hasPrefix("[ ] ") {
                        body += "<li class=\"task\"><input type=\"checkbox\" disabled> \(renderInline(String(rest.dropFirst(4))))</li>\n"
                    } else {
                        body += "<li>\(renderInline(rest))</li>\n"
                    }
                    i += 1
                }
                body += "</ul>\n"
                continue
            }

            // Ordered list
            if parseOrderedItem(trimmed) != nil {
                body += "<ol>\n"
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let item = parseOrderedItem(t) else { break }
                    body += "<li>\(renderInline(item))</li>\n"
                    i += 1
                }
                body += "</ol>\n"
                continue
            }

            // Paragraph
            var paraLines: [String] = []
            while i < lines.count {
                let l = lines[i]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("```") || t.hasPrefix("~~~") || t.hasPrefix(">")
                    || parseHeading(t) != nil || isBullet(t) || parseOrderedItem(t) != nil || isHorizontalRule(t) {
                    break
                }
                if l.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) { break }
                paraLines.append(t)
                i += 1
            }
            body += "<p>\(renderInline(paraLines.joined(separator: " ")))</p>\n"
        }

        let bg = isDark ? "#1a1c20" : "#ffffff"
        let fg = isDark ? "#e6e8ec" : "#1c1f24"
        let muted = isDark ? "#9aa1ad" : "#5c6470"
        let border = isDark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.12)"
        let codeBg = isDark ? "rgba(255,255,255,0.07)" : "rgba(0,0,0,0.05)"
        let preBg = isDark ? "#131519" : "#f5f6f8"
        let accent = isDark ? "#66aaff" : "#0969da"
        let tableStripe = isDark ? "rgba(255,255,255,0.03)" : "rgba(0,0,0,0.025)"

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escapeHTML(title))</title>
        <style>
          :root { color-scheme: \(isDark ? "dark" : "light"); }
          * { box-sizing: border-box; }
          body {
            margin: 0; padding: 28px 36px 56px;
            background: \(bg); color: \(fg);
            font: -apple-system-body;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
            font-size: 14px; line-height: 1.65;
            max-width: 920px; margin-left: auto; margin-right: auto;
            word-wrap: break-word;
          }
          h1, h2, h3, h4, h5, h6 {
            margin-top: 1.5em; margin-bottom: 0.55em; font-weight: 600; line-height: 1.3;
          }
          h1 { font-size: 1.85em; padding-bottom: 0.3em; border-bottom: 1px solid \(border); margin-top: 0.2em; }
          h2 { font-size: 1.42em; padding-bottom: 0.25em; border-bottom: 1px solid \(border); }
          h3 { font-size: 1.18em; }
          p { margin: 0 0 1em; }
          a { color: \(accent); text-decoration: none; }
          a:hover { text-decoration: underline; }
          code {
            font-family: ui-monospace, "SF Mono", Menlo, monospace;
            font-size: 0.9em; background: \(codeBg);
            padding: 0.14em 0.36em; border-radius: 4px;
          }
          pre {
            background: \(preBg); border: 1px solid \(border);
            border-radius: 8px; padding: 14px 16px; overflow-x: auto;
            margin: 0 0 1.2em;
          }
          pre code { background: none; padding: 0; font-size: 12.5px; line-height: 1.5; }
          blockquote {
            margin: 0 0 1em; padding: 4px 14px;
            border-left: 3px solid \(accent); color: \(muted);
          }
          ul, ol { margin: 0 0 1em; padding-left: 1.6em; }
          li { margin: 0.25em 0; }
          li.task { list-style: none; margin-left: -1.3em; }
          hr { border: 0; border-top: 1px solid \(border); margin: 1.6em 0; }
          table { border-collapse: collapse; width: 100%; margin: 0 0 1.2em; font-size: 13px; }
          th, td { border: 1px solid \(border); padding: 7px 11px; text-align: left; }
          th { background: \(codeBg); font-weight: 600; }
          tr:nth-child(even) td { background: \(tableStripe); }
          img { max-width: 100%; height: auto; border-radius: 6px; border: 1px solid \(border); }
        </style>
        </head>
        <body>
        \(body)
        </body>
        </html>
        """
    }

    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy { $0 == "-" } || stripped.allSatisfy { $0 == "*" } || stripped.allSatisfy { $0 == "_" }
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard (1...6).contains(level) else { return nil }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: level)
        guard idx < trimmed.endIndex, trimmed[idx] == " " else { return nil }
        let text = trimmed[trimmed.index(after: idx)...].trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    private static func isBullet(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ")
    }

    private static func parseOrderedItem(_ trimmed: String) -> String? {
        var idx = trimmed.startIndex
        var digits = 0
        while idx < trimmed.endIndex && trimmed[idx].isNumber {
            idx = trimmed.index(after: idx)
            digits += 1
        }
        guard digits > 0, idx < trimmed.endIndex, trimmed[idx] == "." || trimmed[idx] == ")" else { return nil }
        let next = trimmed.index(after: idx)
        guard next < trimmed.endIndex, trimmed[next] == " " else { return nil }
        return String(trimmed[trimmed.index(after: next)...])
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return false }
        let cells = splitTableRow(trimmed)
        return !cells.isEmpty && cells.allSatisfy { cell in
            let s = cell.trimmingCharacters(in: .whitespaces)
            return !s.isEmpty && s.allSatisfy { $0 == "-" || $0 == ":" } && s.contains("-")
        }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Renders inline code, images `![alt](src)`, links `[label](href)`, `**bold**`, and `*italic*`.
    static func renderInline(_ text: String) -> String {
        let chars = Array(text)
        let n = chars.count
        var out = ""
        var i = 0

        while i < n {
            // Inline code `...`
            if chars[i] == "`" {
                if let end = ((i + 1)..<n).first(where: { chars[$0] == "`" }) {
                    out += "<code>\(escapeHTML(String(chars[(i + 1)..<end])))</code>"
                    i = end + 1
                    continue
                }
            }
            // Image ![alt](src)
            if chars[i] == "!", i + 1 < n, chars[i + 1] == "[" {
                if let (label, target, after) = parseBracketLink(chars, from: i + 1) {
                    if let safeSrc = safeHref(target, allowRelative: true) {
                        out += "<img src=\"\(escapeHTML(safeSrc))\" alt=\"\(escapeHTML(label))\">"
                    } else {
                        out += escapeHTML(label)
                    }
                    i = after
                    continue
                }
            }
            // Link [label](href)
            if chars[i] == "[" {
                if let (label, target, after) = parseBracketLink(chars, from: i) {
                    if let safe = safeHref(target, allowRelative: true) {
                        out += "<a href=\"\(escapeHTML(safe))\">\(renderInline(label))</a>"
                    } else {
                        out += renderInline(label)
                    }
                    i = after
                    continue
                }
            }
            // Bold **...**
            if chars[i] == "*", i + 1 < n, chars[i + 1] == "*" {
                if let end = findDouble(chars, char: "*", from: i + 2) {
                    out += "<strong>\(renderInline(String(chars[(i + 2)..<end])))</strong>"
                    i = end + 2
                    continue
                }
            }
            // Italic *...*
            if chars[i] == "*" {
                if let end = ((i + 1)..<n).first(where: { chars[$0] == "*" }), end > i + 1 {
                    out += "<em>\(renderInline(String(chars[(i + 1)..<end])))</em>"
                    i = end + 1
                    continue
                }
            }
            // Bare https:// or http:// URL
            if chars[i] == "h" {
                let tail = String(chars[i...])
                if tail.hasPrefix("https://") || tail.hasPrefix("http://") {
                    var end = i
                    while end < n && !" \t<>\"')]}".contains(chars[end]) { end += 1 }
                    while end > i && ".,;:".contains(chars[end - 1]) { end -= 1 }
                    let urlStr = String(chars[i..<end])
                    if let safe = safeHref(urlStr, allowRelative: false) {
                        out += "<a href=\"\(escapeHTML(safe))\">\(escapeHTML(urlStr))</a>"
                        i = end
                        continue
                    }
                }
            }
            out += escapeHTML(String(chars[i]))
            i += 1
        }
        return out
    }

    private static func findDouble(_ chars: [Character], char: Character, from start: Int) -> Int? {
        var idx = start
        while idx + 1 < chars.count {
            if chars[idx] == char && chars[idx + 1] == char { return idx }
            idx += 1
        }
        return nil
    }

    private static func parseBracketLink(_ chars: [Character], from openBracket: Int) -> (String, String, Int)? {
        let n = chars.count
        guard openBracket < n, chars[openBracket] == "[" else { return nil }
        var closeBracket = openBracket + 1
        while closeBracket < n && chars[closeBracket] != "]" { closeBracket += 1 }
        guard closeBracket + 1 < n, chars[closeBracket + 1] == "(" else { return nil }
        var depth = 0
        var closeParen = closeBracket + 2
        while closeParen < n {
            if chars[closeParen] == "(" { depth += 1 }
            else if chars[closeParen] == ")" {
                if depth == 0 { break }
                depth -= 1
            }
            closeParen += 1
        }
        guard closeParen < n, chars[closeParen] == ")" else { return nil }
        let label = String(chars[(openBracket + 1)..<closeBracket])
        let target = String(chars[(closeBracket + 2)..<closeParen]).trimmingCharacters(in: .whitespaces)
        return (label, target, closeParen + 1)
    }

    private static func safeHref(_ raw: String, allowRelative: Bool) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !TerminalLinkDetector.containsControlOrBidi(trimmed) else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: trimmed)?.host?.isEmpty == false ? trimmed : nil
        }
        if lower.hasPrefix("file://") {
            return trimmed
        }
        if allowRelative && !trimmed.contains(":") {
            return trimmed
        }
        return nil
    }
}

/// Serves remote files (and their relative CSS/JS/images) to `WKWebView` over `clotho-file://remote/...`
/// using Clotho's `FileBackend` (`fs.read`). Tracks active tasks and cancels them cleanly on stop.
@MainActor
final class RemotePreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "clotho-file"
    static let maxAssetBytes = 25 * 1024 * 1024

    var backend: FileBackend?
    /// Allowed directory prefixes that relative asset fetches may read from.
    var allowedRoots: [String] = []
    /// Pre-loaded main document bytes so the initial HTML loads instantaneously without a second RPC.
    var preloaded: (path: String, data: Data, mime: String)?

    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    static func url(forRemotePath path: String) -> URL? {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = "remote"
        comps.path = path.hasPrefix("/") ? path : "/" + path
        return comps.url
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme == Self.scheme else {
            urlSchemeTask.didFailWithError(NSError(domain: "ClothoPreview", code: 400))
            return
        }
        let rawPath = url.path
        let stdPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path

        // Instant hit for the main preloaded document.
        if let preloaded, preloaded.path == stdPath {
            let response = URLResponse(url: url, mimeType: preloaded.mime, expectedContentLength: preloaded.data.count, textEncodingName: nil)
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(preloaded.data)
            urlSchemeTask.didFinish()
            return
        }

        guard isPathAllowed(stdPath), let backend else {
            urlSchemeTask.didFailWithError(NSError(domain: "ClothoPreview", code: 403))
            return
        }

        let key = ObjectIdentifier(urlSchemeTask)
        let task = Task { @MainActor [weak self] in
            defer { self?.activeTasks.removeValue(forKey: key) }
            do {
                let data = try await Self.readAll(path: stdPath, from: backend, maxBytes: Self.maxAssetBytes)
                guard !Task.isCancelled else { return }
                let mime = FilePreviewKind.mimeType(for: stdPath)
                let response = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                guard !Task.isCancelled else { return }
                urlSchemeTask.didFailWithError(error)
            }
        }
        activeTasks[key] = task
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        activeTasks.removeValue(forKey: key)?.cancel()
    }

    func cancelAll() {
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
    }

    private func isPathAllowed(_ path: String) -> Bool {
        guard !TerminalLinkDetector.containsControlOrBidi(path) else { return false }
        return allowedRoots.contains { root in
            path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    static func readAll(path: String, from backend: FileBackend, maxBytes: Int) async throws -> Data {
        let stream = try await backend.read(path, options: FileReadOptions())
        var data = Data()
        data.reserveCapacity(min(Int(stream.size), maxBytes))
        do {
            for try await chunk in stream.data {
                if Task.isCancelled {
                    stream.cancel()
                    throw CancellationError()
                }
                data.append(chunk)
                if data.count > maxBytes {
                    stream.cancel()
                    throw FileError(message: "File exceeds \(ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)) inline preview limit.")
                }
            }
        } catch {
            stream.cancel()
            throw error
        }
        return data
    }
}

/// Inline file preview panel displayed over the pane area for any local or remote file.
@MainActor
final class FilePreviewView: NSView, WKNavigationDelegate, NSSearchFieldDelegate {
    enum Mode: Int { case preview = 0, source = 1 }

    static var headerHeight: CGFloat { s(36) }
    static let maxTextBytes = 5 * 1024 * 1024
    static let maxMediaBytes = 25 * 1024 * 1024

    let backButton = NSButton()
    let fileIcon = NSImageView()
    let pathLabel = NSTextField(labelWithString: "")
    let machinePill = NSTextField(labelWithString: "")
    let modeControl = NSSegmentedControl(labels: ["Preview", "Source"], trackingMode: .selectOne, target: nil, action: nil)
    let findButton = NSButton()
    let reloadButton = NSButton()
    let openButton = NSButton()
    let copyButton = NSButton()

    let findBar = NSView()
    let findField = NSSearchField()
    let findCountLabel = NSTextField(labelWithString: "")
    private var findBarHeight: NSLayoutConstraint!

    private let contentContainer = NSView()
    private let schemeHandler = RemotePreviewSchemeHandler()
    private(set) var webView: WKWebView!
    private let codeScroll = NSScrollView()
    private let codeTextView = NSTextView()
    private let imageScroll = NSScrollView()
    private let imageView = NSImageView()
    private let pdfView = PDFView()
    private let statusContainer = NSView()
    private let statusSpinner = NSProgressIndicator()
    private let statusTitle = NSTextField(labelWithString: "")
    private let statusDetail = NSTextField(wrappingLabelWithString: "")
    private let statusActionButton = NSButton()

    var tabTitle: String = "" {
        didSet { backButton.title = tabTitle.isEmpty ? "‹ Back" : "‹ \(tabTitle)" }
    }
    var onClose: (() -> Void)?
    var onOpenExternal: ((MachineKey, String) -> Void)?
    var onOpenWebURL: ((URL) -> Void)?
    var onNavigateRelativeFile: ((MachineKey, String, Int?) -> Void)?
    var copy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private(set) var currentMachineKey: MachineKey?
    private(set) var currentMachineLabel: String = ""
    private(set) var currentPath: String?
    private(set) var currentLine: Int?
    private(set) var currentKind: FilePreviewKind = .code
    private var currentData: Data?
    private var currentText: String?
    private var currentIsLocal: Bool = true
    private var currentBackend: FileBackend?
    private var currentRootDir: String?
    private var loadTask: Task<Void, Never>?
    private var mode: Mode = .preview
    private var searchMatches: [NSRange] = []
    private var searchMatchIndex: Int = 0

    var hasKeyboard: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    /// Covered by the Overview: hidden from accessibility while underneath.
    var isCoveredForAccessibility = false {
        didSet {
            guard isCoveredForAccessibility != oldValue else { return }
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    override func accessibilityChildren() -> [Any]? {
        isCoveredForAccessibility ? [] : super.accessibilityChildren()
    }

    override func isAccessibilityHidden() -> Bool {
        isCoveredForAccessibility || super.isAccessibilityHidden()
    }

    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityIdentifier("FilePreview")
        setAccessibilityLabel("File Preview")

        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(schemeHandler, forURLScheme: RemotePreviewSchemeHandler.scheme)
        config.preferences.isElementFullscreenEnabled = false
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")

        backButton.bezelStyle = .inline
        backButton.isBordered = false
        backButton.font = .systemFont(ofSize: s(12), weight: .medium)
        backButton.contentTintColor = Theme.accent
        backButton.lineBreakMode = .byTruncatingTail
        backButton.target = self
        backButton.action = #selector(closeTapped)
        backButton.toolTip = "Back to the Tab (esc)"
        backButton.title = "‹ Back"
        backButton.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        backButton.widthAnchor.constraint(lessThanOrEqualToConstant: s(170)).isActive = true

        fileIcon.imageScaling = .scaleProportionallyDown
        fileIcon.contentTintColor = Theme.dimText
        fileIcon.setAccessibilityElement(false)
        fileIcon.widthAnchor.constraint(equalToConstant: s(14)).isActive = true
        fileIcon.heightAnchor.constraint(equalToConstant: s(14)).isActive = true

        pathLabel.font = .monospacedSystemFont(ofSize: s(11.5), weight: .medium)
        pathLabel.textColor = Theme.foreground
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        machinePill.font = .systemFont(ofSize: s(10), weight: .medium)
        machinePill.textColor = Theme.secondaryText
        machinePill.wantsLayer = true
        machinePill.layer?.cornerRadius = s(4)
        machinePill.isHidden = true
        machinePill.setContentHuggingPriority(.required, for: .horizontal)
        machinePill.setContentCompressionResistancePriority(.required, for: .horizontal)

        modeControl.controlSize = .small
        modeControl.segmentStyle = .rounded
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.isHidden = true
        modeControl.setContentHuggingPriority(.required, for: .horizontal)
        modeControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        for (btn, symbol, tip, sel) in [
            (findButton, "magnifyingglass", "Find in file (⌘F)", #selector(toggleFindBar)),
            (reloadButton, "arrow.clockwise", "Reload file (⌘R)", #selector(reloadTapped)),
            (openButton, "arrow.up.forward.app", "Open in default app", #selector(openExternalTapped)),
            (copyButton, "doc.on.doc", "Copy file path", #selector(copyPathTapped)),
        ] {
            btn.bezelStyle = .inline
            btn.isBordered = false
            btn.contentTintColor = Theme.accent
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: s(11.5), weight: .medium))
            btn.imagePosition = .imageOnly
            btn.toolTip = tip
            btn.setAccessibilityLabel(tip)
            btn.target = self
            btn.action = sel
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let header = NSStackView(views: [
            backButton, makeRule(vertical: true), fileIcon, pathLabel, machinePill,
            NSView(), modeControl, findButton, reloadButton, openButton, copyButton,
        ])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = s(8)
        header.edgeInsets = NSEdgeInsets(top: 0, left: s(10), bottom: 0, right: s(10))
        header.translatesAutoresizingMaskIntoConstraints = false

        let headerRule = makeRule(vertical: false)

        // Find bar (for code / source view)
        findBar.wantsLayer = true
        findBar.isHidden = true
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findField.placeholderString = "Find in file…"
        findField.font = .systemFont(ofSize: s(12))
        findField.delegate = self
        findField.translatesAutoresizingMaskIntoConstraints = false
        findCountLabel.font = .monospacedDigitSystemFont(ofSize: s(10.5), weight: .regular)
        findCountLabel.textColor = Theme.dimText
        findCountLabel.translatesAutoresizingMaskIntoConstraints = false
        let prevBtn = QuietButton(symbol: "chevron.up", label: "Previous Match", pointSize: s(10)) { [weak self] in self?.stepSearch(by: -1) }
        let nextBtn = QuietButton(symbol: "chevron.down", label: "Next Match", pointSize: s(10)) { [weak self] in self?.stepSearch(by: 1) }
        let closeFindBtn = QuietButton(symbol: "xmark", label: "Close Find", pointSize: s(10)) { [weak self] in self?.hideFindBar() }
        let findStack = NSStackView(views: [findField, findCountLabel, prevBtn, nextBtn, closeFindBtn])
        findStack.orientation = .horizontal
        findStack.alignment = .centerY
        findStack.spacing = s(6)
        findStack.edgeInsets = NSEdgeInsets(top: 0, left: s(10), bottom: 0, right: s(10))
        findStack.translatesAutoresizingMaskIntoConstraints = false
        findBar.addSubview(findStack)
        NSLayoutConstraint.activate([
            findStack.topAnchor.constraint(equalTo: findBar.topAnchor),
            findStack.bottomAnchor.constraint(equalTo: findBar.bottomAnchor),
            findStack.leadingAnchor.constraint(equalTo: findBar.leadingAnchor),
            findStack.trailingAnchor.constraint(equalTo: findBar.trailingAnchor),
            findField.widthAnchor.constraint(greaterThanOrEqualToConstant: s(200)),
        ])

        // Code / Source scroll view
        codeTextView.isEditable = false
        codeTextView.isSelectable = true
        codeTextView.drawsBackground = false
        codeTextView.isVerticallyResizable = true
        codeTextView.isHorizontallyResizable = true
        codeTextView.textContainerInset = NSSize(width: s(12), height: s(12))
        codeTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        codeTextView.textContainer?.widthTracksTextView = false
        codeTextView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        codeScroll.documentView = codeTextView
        codeScroll.hasVerticalScroller = true
        codeScroll.hasHorizontalScroller = true
        codeScroll.autohidesScrollers = true
        codeScroll.drawsBackground = false
        codeScroll.borderType = .noBorder

        // Image preview
        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter
        imageScroll.documentView = imageView
        imageScroll.hasVerticalScroller = true
        imageScroll.hasHorizontalScroller = true
        imageScroll.autohidesScrollers = true
        imageScroll.drawsBackground = false
        imageScroll.borderType = .noBorder

        // PDF preview
        pdfView.autoScales = true
        pdfView.displaysPageBreaks = true
        pdfView.backgroundColor = .clear

        // Loading / Error / Binary status view
        statusSpinner.style = .spinning
        statusSpinner.controlSize = .regular
        statusTitle.font = .systemFont(ofSize: s(14), weight: .semibold)
        statusTitle.textColor = Theme.foreground
        statusTitle.alignment = .center
        statusDetail.font = .systemFont(ofSize: s(12))
        statusDetail.textColor = Theme.secondaryText
        statusDetail.alignment = .center
        statusDetail.maximumNumberOfLines = 4
        statusActionButton.bezelStyle = .rounded
        statusActionButton.title = "Open in Default App"
        statusActionButton.target = self
        statusActionButton.action = #selector(openExternalTapped)
        let statusStack = NSStackView(views: [statusSpinner, statusTitle, statusDetail, statusActionButton])
        statusStack.orientation = .vertical
        statusStack.alignment = .centerX
        statusStack.spacing = s(8)
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusContainer.addSubview(statusStack)
        NSLayoutConstraint.activate([
            statusStack.centerXAnchor.constraint(equalTo: statusContainer.centerXAnchor),
            statusStack.centerYAnchor.constraint(equalTo: statusContainer.centerYAnchor),
            statusDetail.widthAnchor.constraint(lessThanOrEqualToConstant: s(420)),
        ])

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        for child in [webView!, codeScroll, imageScroll, pdfView, statusContainer] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            child.isHidden = true
            contentContainer.addSubview(child)
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                child.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
                child.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            ])
        }

        addSubview(header)
        addSubview(headerRule)
        addSubview(findBar)
        addSubview(contentContainer)
        findBarHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            headerRule.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1),
            findBar.topAnchor.constraint(equalTo: headerRule.bottomAnchor),
            findBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            findBarHeight,
            contentContainer.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func makeRule(vertical: Bool) -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 0
        box.fillColor = Theme.divider
        box.translatesAutoresizingMaskIntoConstraints = false
        if vertical {
            box.widthAnchor.constraint(equalToConstant: 1).isActive = true
            box.heightAnchor.constraint(equalToConstant: s(16)).isActive = true
        }
        return box
    }

    private func applyAppearance() {
        withAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            machinePill.layer?.backgroundColor = Theme.pill.cgColor
            findBar.layer?.backgroundColor = Theme.sidebar.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
        if currentData != nil {
            renderCurrentContent()
        }
    }

    override func layout() {
        super.layout()
        if !imageScroll.isHidden, let img = imageView.image {
            let boundsSize = imageScroll.contentView.bounds.size
            let fitW = max(boundsSize.width, min(img.size.width, boundsSize.width))
            let fitH = max(boundsSize.height, min(img.size.height, boundsSize.height))
            imageView.frame = NSRect(origin: .zero, size: NSSize(width: fitW, height: fitH))
        }
    }

    // MARK: Loading

    /// Loads and previews `path` from `backend` (works identically for local and remote machines).
    func load(machineKey: MachineKey, machineLabel: String, isLocal: Bool, path: String,
              line: Int?, repoRoot: String?, backend: FileBackend) {
        loadTask?.cancel()
        schemeHandler.cancelAll()
        hideFindBar()

        currentMachineKey = machineKey
        currentMachineLabel = machineLabel
        currentIsLocal = isLocal
        currentPath = path
        currentLine = line
        currentBackend = backend
        currentData = nil
        currentText = nil

        let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var roots = [parentDir]
        if let repoRoot, !repoRoot.isEmpty { roots.append(repoRoot) }
        currentRootDir = parentDir
        schemeHandler.backend = backend
        schemeHandler.allowedRoots = roots
        schemeHandler.preloaded = nil

        let lineSuffix = line.map { ":\($0)" } ?? ""
        pathLabel.stringValue = "\(path)\(lineSuffix)"
        pathLabel.toolTip = "\(path)\(lineSuffix)"
        if !isLocal {
            machinePill.stringValue = " \(machineLabel) "
            machinePill.isHidden = false
        } else {
            machinePill.isHidden = true
        }
        let guessKind = FilePreviewKind.classify(path: path)
        fileIcon.image = NSImage(systemSymbolName: iconSymbol(for: guessKind), accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: s(11.5), weight: .medium))
        modeControl.isHidden = true
        findButton.isHidden = true

        showStatus(loading: true, title: "Loading \(URL(fileURLWithPath: path).lastPathComponent)…",
                   detail: isLocal ? path : "\(machineLabel): \(path)", showOpenButton: false)

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let entry = try await backend.stat(path)
                guard !Task.isCancelled else { return }
                let prelimKind = FilePreviewKind.classify(path: path)
                let limit = (prelimKind == .image || prelimKind == .pdf) ? Self.maxMediaBytes : Self.maxTextBytes
                if entry.size > UInt64(limit) {
                    self.currentKind = .binary
                    let sizeText = ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file)
                    self.showStatus(loading: false, title: URL(fileURLWithPath: path).lastPathComponent,
                                    detail: "This file is \(sizeText) (larger than the inline preview limit).",
                                    showOpenButton: true)
                    return
                }
                let data = try await RemotePreviewSchemeHandler.readAll(path: path, from: backend, maxBytes: limit)
                guard !Task.isCancelled else { return }
                self.currentData = data
                self.currentKind = FilePreviewKind.classify(path: path, data: data)
                self.currentText = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
                self.mode = (line != nil && self.currentKind.supportsPreviewToggle) ? .source : .preview
                self.modeControl.selectedSegment = self.mode.rawValue
                self.modeControl.isHidden = !self.currentKind.supportsPreviewToggle
                self.fileIcon.image = NSImage(systemSymbolName: self.iconSymbol(for: self.currentKind), accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: s(11.5), weight: .medium))
                self.renderCurrentContent()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.showStatus(loading: false, title: "Couldn't preview file",
                                detail: error.localizedDescription, showOpenButton: true)
            }
        }
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        schemeHandler.cancelAll()
        webView.stopLoading()
    }

    private func iconSymbol(for kind: FilePreviewKind) -> String {
        switch kind {
        case .html: return "globe"
        case .markdown: return "doc.richtext"
        case .svg, .image: return "photo"
        case .pdf: return "doc.text.magnifyingglass"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .binary: return "doc"
        }
    }

    private func showOnly(_ target: NSView) {
        for view in [webView!, codeScroll, imageScroll, pdfView, statusContainer] as [NSView] {
            view.isHidden = view !== target
        }
    }

    private func showStatus(loading: Bool, title: String, detail: String, showOpenButton: Bool) {
        statusSpinner.isHidden = !loading
        if loading { statusSpinner.startAnimation(nil) } else { statusSpinner.stopAnimation(nil) }
        statusTitle.stringValue = title
        statusDetail.stringValue = detail
        statusActionButton.isHidden = !showOpenButton
        showOnly(statusContainer)
    }

    private func renderCurrentContent() {
        guard let path = currentPath, let data = currentData else { return }
        let showingSource = currentKind == .code || (currentKind.supportsPreviewToggle && mode == .source)
        findButton.isHidden = !showingSource
        if !showingSource { hideFindBar() }

        if showingSource {
            renderCode(text: currentText ?? "", path: path, highlightLine: currentLine)
            showOnly(codeScroll)
            return
        }

        switch currentKind {
        case .html:
            if currentIsLocal {
                let fileURL = URL(fileURLWithPath: path)
                let accessDir = fileURL.deletingLastPathComponent()
                webView.loadFileURL(fileURL, allowingReadAccessTo: accessDir)
            } else if let remoteURL = RemotePreviewSchemeHandler.url(forRemotePath: path) {
                schemeHandler.preloaded = (path, data, "text/html; charset=utf-8")
                webView.load(URLRequest(url: remoteURL))
            } else {
                webView.loadHTMLString(currentText ?? "", baseURL: nil)
            }
            showOnly(webView)

        case .markdown:
            let dark = effectiveAppearance.isDark
            let html = FilePreviewMarkdown.renderHTML(currentText ?? "", isDark: dark,
                                                      title: URL(fileURLWithPath: path).lastPathComponent)
            if currentIsLocal {
                let baseURL = URL(fileURLWithPath: path).deletingLastPathComponent()
                webView.loadHTMLString(html, baseURL: baseURL)
            } else if let baseURL = RemotePreviewSchemeHandler.url(forRemotePath: path) {
                webView.loadHTMLString(html, baseURL: baseURL)
            } else {
                webView.loadHTMLString(html, baseURL: nil)
            }
            showOnly(webView)

        case .svg:
            let svgText = currentText ?? ""
            let dark = effectiveAppearance.isDark
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><style>
            html,body{margin:0;height:100%;display:flex;align-items:center;justify-content:center;background:\(dark ? "#1a1c20" : "#f7f8fa");}
            svg{max-width:94vw;max-height:94vh;height:auto;width:auto;}
            </style></head><body>\(svgText)</body></html>
            """
            webView.loadHTMLString(html, baseURL: nil)
            showOnly(webView)

        case .image:
            if let img = NSImage(data: data) {
                imageView.image = img
                let boundsSize = imageScroll.contentView.bounds.size
                imageView.frame = NSRect(origin: .zero, size: NSSize(width: max(boundsSize.width, 1), height: max(boundsSize.height, 1)))
                showOnly(imageScroll)
            } else {
                showStatus(loading: false, title: "Couldn't decode image", detail: path, showOpenButton: true)
            }

        case .pdf:
            if let doc = PDFDocument(data: data) {
                pdfView.document = doc
                showOnly(pdfView)
            } else {
                showStatus(loading: false, title: "Couldn't open PDF", detail: path, showOpenButton: true)
            }

        case .code:
            renderCode(text: currentText ?? "", path: path, highlightLine: currentLine)
            showOnly(codeScroll)

        case .binary:
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
            showStatus(loading: false, title: URL(fileURLWithPath: path).lastPathComponent,
                       detail: "Binary file (\(sizeText)). Open in its default app to view.", showOpenButton: true)
        }
    }

    /// Renders syntax-highlighted code with a monospaced line-number gutter and optional `:line` highlight.
    private func renderCode(text: String, path: String, highlightLine: Int?) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let digits = max(3, String(lines.count).count)
        let font = NSFont.monospacedSystemFont(ofSize: s(12), weight: .regular)
        let gutterColor = Theme.faintText
        let fgColor = Theme.foreground
        let dark = effectiveAppearance.isDark
        let highlightBg = Theme.accent.withAlphaComponent(dark ? 0.22 : 0.16)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.5

        let out = NSMutableAttributedString()
        var targetCharRange: NSRange?

        for (idx, rawLine) in lines.enumerated() {
            let lineNum = idx + 1
            let safeLine = DiffText.display(rawLine)
            let isTarget = highlightLine == lineNum
            let lineStart = out.length

            let numStr = String(lineNum)
            let pad = String(repeating: " ", count: max(0, digits - numStr.count))
            let gutter = "\(pad)\(numStr)  "
            var gutterAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isTarget ? Theme.accent : gutterColor,
                .paragraphStyle: paragraph,
            ]
            if isTarget { gutterAttrs[.backgroundColor] = highlightBg }
            out.append(NSAttributedString(string: gutter, attributes: gutterAttrs))

            let codeStart = out.length
            var codeAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .paragraphStyle: paragraph,
            ]
            if isTarget { codeAttrs[.backgroundColor] = highlightBg }
            out.append(NSAttributedString(string: safeLine, attributes: codeAttrs))

            for span in DiffSyntaxTokenizer.tokenize(safeLine, path: path) {
                let loc = codeStart + span.range.location
                guard loc + span.range.length <= out.length else { continue }
                out.addAttribute(.foregroundColor, value: syntaxColor(span.kind), range: NSRange(location: loc, length: span.range.length))
            }

            if idx + 1 < lines.count {
                var nlAttrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph]
                if isTarget { nlAttrs[.backgroundColor] = highlightBg }
                out.append(NSAttributedString(string: "\n", attributes: nlAttrs))
            }
            if isTarget {
                targetCharRange = NSRange(location: lineStart, length: max(1, out.length - lineStart))
            }
        }

        codeTextView.textStorage?.setAttributedString(out)
        if let targetCharRange {
            DispatchQueue.main.async { [weak self] in
                self?.codeTextView.scrollRangeToVisible(targetCharRange)
            }
        } else {
            codeTextView.scroll(NSPoint.zero)
        }
    }

    private func syntaxColor(_ kind: DiffSyntaxTokenizer.TokenKind) -> NSColor {
        let dark = effectiveAppearance.isDark
        switch kind {
        case .comment: return Theme.dimText
        case .string: return dark ? NSColor(hex: 0x98c379) : NSColor(hex: 0x1a7f37)
        case .keyword: return dark ? NSColor(hex: 0xc678dd) : NSColor(hex: 0x8250df)
        case .number: return dark ? NSColor(hex: 0xd19a66) : NSColor(hex: 0x953800)
        case .type: return dark ? NSColor(hex: 0x61afef) : NSColor(hex: 0x0550ae)
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        let scheme = url.scheme?.lowercased() ?? ""

        // Initial page load (`other`) is allowed for our own preview URLs or about:blank.
        if navigationAction.navigationType != .linkActivated {
            if scheme == RemotePreviewSchemeHandler.scheme || scheme == "file" || scheme == "about" {
                return decisionHandler(.allow)
            }
            // Subframe or redirect to external web URL: never load arbitrary sites inside the preview.
            return decisionHandler(.cancel)
        }

        // User clicked a link inside the HTML / Markdown preview:
        if TerminalLinkDetector.allowedWebSchemes.contains(scheme) {
            onOpenWebURL?(url)
            return decisionHandler(.cancel)
        }
        if (scheme == RemotePreviewSchemeHandler.scheme || scheme == "file"),
           let machineKey = currentMachineKey {
            let targetPath = url.path
            var line: Int?
            if let frag = url.fragment {
                let stripped = frag.hasPrefix("L") || frag.hasPrefix("l") ? String(frag.dropFirst()) : frag
                line = Int(stripped.split(separator: "-", maxSplits: 1).first ?? "")
            }
            onNavigateRelativeFile?(machineKey, targetPath, line)
            return decisionHandler(.cancel)
        }
        decisionHandler(.cancel)
    }

    // MARK: Find in Code

    @objc private func toggleFindBar() {
        guard !findButton.isHidden else { return }
        if findBar.isHidden {
            findBar.isHidden = false
            findBarHeight.constant = s(32)
            window?.makeFirstResponder(findField)
        } else {
            hideFindBar()
        }
    }

    private func hideFindBar() {
        guard !findBar.isHidden else { return }
        findBar.isHidden = true
        findBarHeight.constant = 0
        searchMatches = []
        findCountLabel.stringValue = ""
        clearSearchHighlights()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard obj.object as? NSSearchField === findField else { return }
        runSearch(findField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            hideFindBar()
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            stepSearch(by: shift ? -1 : 1)
            return true
        }
        return false
    }

    private func clearSearchHighlights() {
        guard let storage = codeTextView.textStorage else { return }
        storage.removeAttribute(.underlineStyle, range: NSRange(location: 0, length: storage.length))
    }

    private func runSearch(_ query: String) {
        clearSearchHighlights()
        searchMatches = []
        searchMatchIndex = 0
        guard !query.isEmpty, let text = codeTextView.string as NSString? else {
            findCountLabel.stringValue = ""
            return
        }
        var searchRange = NSRange(location: 0, length: text.length)
        while searchRange.location < text.length {
            let found = text.range(of: query, options: [.caseInsensitive], range: searchRange)
            if found.location == NSNotFound { break }
            searchMatches.append(found)
            codeTextView.textStorage?.addAttribute(.underlineStyle, value: NSUnderlineStyle.thick.rawValue, range: found)
            let nextLoc = found.location + max(1, found.length)
            searchRange = NSRange(location: nextLoc, length: text.length - nextLoc)
        }
        if searchMatches.isEmpty {
            findCountLabel.stringValue = "0"
        } else {
            focusMatch(0)
        }
    }

    private func stepSearch(by delta: Int) {
        guard !searchMatches.isEmpty else { return }
        let next = (searchMatchIndex + delta + searchMatches.count) % searchMatches.count
        focusMatch(next)
    }

    private func focusMatch(_ index: Int) {
        searchMatchIndex = index
        let range = searchMatches[index]
        findCountLabel.stringValue = "\(index + 1)/\(searchMatches.count)"
        codeTextView.setSelectedRange(range)
        codeTextView.scrollRangeToVisible(range)
    }

    // MARK: Actions & Keyboard

    @objc private func closeTapped() { onClose?() }
    @objc private func modeChanged() {
        mode = Mode(rawValue: modeControl.selectedSegment) ?? .preview
        renderCurrentContent()
    }
    @objc private func reloadTapped() {
        guard let machineKey = currentMachineKey, let path = currentPath, let backend = currentBackend else { return }
        load(machineKey: machineKey, machineLabel: currentMachineLabel, isLocal: currentIsLocal,
             path: path, line: currentLine, repoRoot: currentRootDir, backend: backend)
    }
    @objc private func openExternalTapped() {
        guard let machineKey = currentMachineKey, let path = currentPath else { return }
        onOpenExternal?(machineKey, path)
    }
    @objc private func copyPathTapped() {
        guard let path = currentPath else { return }
        copy(path)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 { // Esc
            if !findBar.isHidden { hideFindBar(); return }
            onClose?()
            return
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            onClose?()
            return
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
            toggleFindBar()
            return
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "r" {
            reloadTapped()
            return
        }
        super.keyDown(with: event)
    }
}

extension AppDelegate {
    var isFilePreviewShown: Bool { filePreview?.isHidden == false }

    /// Builds the inline file preview view, hidden, over the pane area.
    func makeFilePreview() -> FilePreviewView {
        let preview = FilePreviewView()
        preview.isHidden = true
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.onClose = { [weak self] in self?.closeFilePreview() }
        preview.onOpenWebURL = { url in
            guard let scheme = url.scheme?.lowercased(),
                  TerminalLinkDetector.allowedWebSchemes.contains(scheme) else { return }
            NSWorkspace.shared.open(url)
        }
        preview.onOpenExternal = { [weak self] key, path in
            guard let self, let machine = connections[key]?.machine else { return NSSound.beep() }
            openFile(Location(machine: machine, path: path), size: nil, revealIfItRuns: true)
        }
        preview.onNavigateRelativeFile = { [weak self] key, path, line in
            guard let self, let conn = connections[key],
                  let backend = try? fileBackend(for: conn.machine) else { return }
            openFilePreview(machineKey: key, machine: conn.machine, path: path, line: line,
                            repoRoot: store.focusedPane?.git?.root, backend: backend)
        }
        container.addSubview(preview)
        filePreview = preview
        return preview
    }

    /// Opens `path` from `machine` (local or remote) inline over the pane area.
    func openFilePreview(machineKey: MachineKey, machine: Machine, path: String, line: Int?,
                         repoRoot: String?, backend: FileBackend) {
        guard let preview = filePreview else { return }
        closeChangesDiff()
        filePreviewOpened = (focusedMachine, store.state.focus)
        preview.tabTitle = store.focusedTab.map { store.displayTitle(of: $0) } ?? ""
        preview.isHidden = false
        updateCoveredAccessibility()
        preview.load(machineKey: machineKey, machineLabel: machine.label, isLocal: machine.isLocal,
                     path: path, line: line, repoRoot: repoRoot, backend: backend)
        window.makeFirstResponder(preview)
        log("preview: \(machineKey):\(path)\(line.map { ":\($0)" } ?? "")")
    }

    /// Closes the inline file preview and returns keyboard focus to the active terminal.
    func closeFilePreview() {
        guard isFilePreviewShown else { return }
        let hadKeyboard = filePreview.hasKeyboard
        filePreview.stop()
        filePreview.isHidden = true
        updateCoveredAccessibility()
        filePreviewOpened = nil
        if hadKeyboard { window.makeFirstResponder(activeTerminal) }
    }

    /// Closes the inline file preview if the user switches tabs, panes, or machines.
    func closeFilePreviewIfMoved() {
        guard isFilePreviewShown, let opened = filePreviewOpened else { return }
        if opened.machine != focusedMachine || opened.focus != store.state.focus {
            closeFilePreview()
        }
    }
}
