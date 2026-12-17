import AppKit
import ClothoKit
import PDFKit
import UniformTypeIdentifiers
import WebKit

// Inline file & browser preview shown over the pane area when the user clicks a file path or OSC 8
// file link in any terminal pane (Claude Code, Codex, Antigravity, or shell) on any machine (local
// or remote).
//
// Like `ChangesDiffView`, it creates no shell and nothing on the daemon; panes beneath keep their
// layout and size, and `‹ Back`, `Esc`, or `⌘W` return straight to the terminal.
// - HTML (`.html`, `.htm`): full embedded browser (`WKWebView` + `WKUIDelegate` + Web Inspector)
//   served via `clotho-file://` for BOTH local and remote machines so relative, parent (`../`),
//   absolute (`/path/img.png`), `file://`, `~/`, and HTTPS images, CSS, JS, ES modules, fonts,
//   media, and iframes render cleanly, with Back/Forward history, Zoom, Find in Page, and Source view.
// - Markdown (`.md`, `.markdown`, `.mdx`): full GitHub-Flavored Markdown renderer (frontmatter,
//   heading anchors, GFM tables with alignment, callout alerts, nested lists & task lists, syntax-
//   highlighted code blocks with Copy button, footnotes, reference links, safe inline/block HTML,
//   and local/remote image rendering via `clotho-file://` with click-to-zoom lightbox).
// - Code / text: line-numbered, syntax-highlighted (`DiffSyntaxTokenizer`) viewer with `:line` jump
//   and inline `⌘F` find.
// - Images & PDFs: native `NSImageView` and `PDFView` with zoom support.
// - Website URLs (`http`/`https`) clicked on the main frame open in the user's default browser.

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
        case "png", "jpg", "jpeg", "gif", "webp", "avif", "bmp", "tiff", "tif", "heic", "ico": return .image
        case "pdf": return .pdf
        default:
            if let data {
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
        case "json", "map": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "bmp": return "image/bmp"
        case "tiff", "tif": return "image/tiff"
        case "heic": return "image/heic"
        case "ico": return "image/x-icon"
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "mov": return "video/quicktime"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "m4a": return "audio/mp4"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "wasm": return "application/wasm"
        case "pdf": return "application/pdf"
        case "xml": return "application/xml; charset=utf-8"
        case "csv": return "text/csv; charset=utf-8"
        case "tsv": return "text/tab-separated-values; charset=utf-8"
        case "md", "markdown", "mdx", "txt": return "text/plain; charset=utf-8"
        default:
            if let ut = UTType(filenameExtension: ext), let mime = ut.preferredMIMEType {
                return mime
            }
            return "application/octet-stream"
        }
    }
}

/// Rewrites `file://` and `~/` local asset references in HTML and CSS into `clotho-file://<host>/...`
/// URLs so WebKit renders local and remote images, stylesheets, scripts, and media regardless of
/// whether the document came from the local Mac or a remote machine.
enum PreviewAssetRewriter {
    private static let htmlAttrRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(src|href|poster|data)\s*=\s*(?:"([^"]*)"|'([^']*)')"#
    )
    private static let srcsetRegex = try! NSRegularExpression(
        pattern: #"(?i)\bsrcset\s*=\s*(?:"([^"]*)"|'([^']*)')"#
    )
    private static let cssURLRegex = try! NSRegularExpression(
        pattern: #"(?i)url\(\s*(?:"([^"]*)"|'([^']*)'|([^)\s'"]+))\s*\)"#
    )

    /// Rewrites a single URL reference (`file://...` or `~/...`) into `clotho-file://<host>/...`.
    /// Returns the original string untouched for `http(s)`, `data:`, `blob:`, `#anchors`, and
    /// relative/root-relative paths (which WebKit already resolves against `clotho-file://<host>`).
    static func rewriteURL(_ raw: String, schemeHost: String, machineHome: String?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !TerminalLinkDetector.containsControlOrBidi(trimmed) else { return raw }
        let lower = trimmed.lowercased()

        if lower.hasPrefix("file://") {
            let afterScheme = String(trimmed.dropFirst("file://".count))
            var remainder: String
            if afterScheme.lowercased().hasPrefix("localhost/") {
                remainder = String(afterScheme.dropFirst("localhost".count))
            } else if afterScheme.hasPrefix("/") {
                remainder = afterScheme
            } else {
                return raw
            }
            return buildSchemeURL(host: schemeHost, pathWithQueryAndFragment: remainder) ?? raw
        }

        if let home = machineHome, !home.isEmpty, trimmed.hasPrefix("~/") {
            let cleanHome = home.hasSuffix("/") ? String(home.dropLast()) : home
            let rest = String(trimmed.dropFirst(1)) // keeps leading "/"
            return buildSchemeURL(host: schemeHost, pathWithQueryAndFragment: cleanHome + rest) ?? raw
        }

        return raw
    }

    private static func buildSchemeURL(host: String, pathWithQueryAndFragment: String) -> String? {
        // Split off #fragment and ?query without double-encoding existing %XX escapes.
        var pathPart = pathWithQueryAndFragment
        var fragmentPart = ""
        if let hashIdx = pathPart.firstIndex(of: "#") {
            fragmentPart = String(pathPart[hashIdx...])
            pathPart = String(pathPart[..<hashIdx])
        }
        var queryPart = ""
        if let qIdx = pathPart.firstIndex(of: "?") {
            queryPart = String(pathPart[qIdx...])
            pathPart = String(pathPart[..<qIdx])
        }
        let decodedPath = pathPart.removingPercentEncoding ?? pathPart
        var comps = URLComponents()
        comps.scheme = RemotePreviewSchemeHandler.scheme
        comps.host = host
        comps.path = decodedPath.hasPrefix("/") ? decodedPath : "/" + decodedPath
        guard let base = comps.url?.absoluteString else { return nil }
        return base + queryPart + fragmentPart
    }

    static func rewriteHTML(_ html: String, schemeHost: String, machineHome: String?) -> String {
        var result = rewriteAttributes(in: html, schemeHost: schemeHost, machineHome: machineHome)
        result = rewriteSrcset(in: result, schemeHost: schemeHost, machineHome: machineHome)
        result = rewriteCSSURLs(in: result, schemeHost: schemeHost, machineHome: machineHome)
        return result
    }

    static func rewriteCSS(_ css: String, schemeHost: String, machineHome: String?) -> String {
        rewriteCSSURLs(in: css, schemeHost: schemeHost, machineHome: machineHome)
    }

    private static func rewriteAttributes(in input: String, schemeHost: String, machineHome: String?) -> String {
        let ns = input as NSString
        let matches = htmlAttrRegex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        let out = NSMutableString(string: input)
        for match in matches.reversed() {
            let valRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
            guard valRange.location != NSNotFound else { continue }
            let original = ns.substring(with: valRange)
            let rewritten = rewriteURL(original, schemeHost: schemeHost, machineHome: machineHome)
            if rewritten != original {
                out.replaceCharacters(in: valRange, with: rewritten)
            }
        }
        return out as String
    }

    private static func rewriteSrcset(in input: String, schemeHost: String, machineHome: String?) -> String {
        let ns = input as NSString
        let matches = srcsetRegex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        let out = NSMutableString(string: input)
        for match in matches.reversed() {
            let valRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard valRange.location != NSNotFound else { continue }
            let original = ns.substring(with: valRange)
            let entries = original.split(separator: ",", omittingEmptySubsequences: false).map { entry -> String in
                let trimmed = entry.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                guard let first = parts.first else { return String(entry) }
                let rewritten = rewriteURL(String(first), schemeHost: schemeHost, machineHome: machineHome)
                if parts.count == 2 {
                    return "\(rewritten) \(parts[1])"
                }
                return rewritten
            }
            let joined = entries.joined(separator: ", ")
            if joined != original {
                out.replaceCharacters(in: valRange, with: joined)
            }
        }
        return out as String
    }

    private static func rewriteCSSURLs(in input: String, schemeHost: String, machineHome: String?) -> String {
        let ns = input as NSString
        let matches = cssURLRegex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        let out = NSMutableString(string: input)
        for match in matches.reversed() {
            let valRange: NSRange
            if match.range(at: 1).location != NSNotFound { valRange = match.range(at: 1) }
            else if match.range(at: 2).location != NSNotFound { valRange = match.range(at: 2) }
            else { valRange = match.range(at: 3) }
            guard valRange.location != NSNotFound else { continue }
            let original = ns.substring(with: valRange)
            let rewritten = rewriteURL(original, schemeHost: schemeHost, machineHome: machineHome)
            if rewritten != original {
                out.replaceCharacters(in: valRange, with: rewritten)
            }
        }
        return out as String
    }
}

/// Full GitHub-Flavored Markdown-to-HTML renderer for inline preview:
/// - YAML frontmatter rendered as a sleek metadata bar
/// - Heading anchor slugs (`id="..."`) for Table of Contents `#anchor` links
/// - GFM tables with column alignment and horizontal scroll
/// - GFM Alerts / Callouts (`[!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]`, `[!CAUTION]`)
/// - Nested unordered, ordered, and task lists
/// - Variable-length fenced code blocks with `DiffSyntaxTokenizer` syntax highlighting & Copy button
/// - Footnotes (`[^1]`), reference-style links (`[label][id]`), strikethrough, bold/italic, escapes
/// - Safe HTML pass-through (`<img>`, `<details>`, `<summary>`, `<table>`, `<kbd>`, `<figure>`, etc.)
///   with XSS stripping and `file://`/`~/` local image rewriting so local & remote images render!
/// - Click-to-zoom lightbox on images
enum FilePreviewMarkdown {
    private struct RefLink {
        let url: String
        let title: String?
    }

    private struct RenderContext {
        let schemeHost: String
        let machineHome: String?
        let isDark: Bool
        var refs: [String: RefLink] = [:]
        var footnotes: [String: String] = [:]
        var usedFootnotes: [String] = []
        var usedSlugs: [String: Int] = [:]

        mutating func nextSlug(for heading: String) -> String {
            let lower = heading.lowercased()
            var slug = ""
            var lastDash = false
            for ch in lower {
                if ch.isLetter || ch.isNumber {
                    slug.append(ch)
                    lastDash = false
                } else if (ch == " " || ch == "-" || ch == "_") && !slug.isEmpty && !lastDash {
                    slug.append("-")
                    lastDash = true
                }
            }
            while slug.hasSuffix("-") { slug.removeLast() }
            if slug.isEmpty { slug = "section" }
            let count = usedSlugs[slug, default: 0]
            usedSlugs[slug] = count + 1
            return count == 0 ? slug : "\(slug)-\(count)"
        }

        mutating func footnoteNumber(for id: String) -> Int? {
            guard footnotes[id] != nil else { return nil }
            if let existing = usedFootnotes.firstIndex(of: id) {
                return existing + 1
            }
            usedFootnotes.append(id)
            return usedFootnotes.count
        }
    }

    private enum ColumnAlign: String {
        case left, center, right
    }

    private static let safeHTMLTags: Set<String> = [
        "a", "abbr", "audio", "b", "blockquote", "br", "caption", "center", "cite", "code",
        "col", "colgroup", "dd", "del", "details", "dfn", "div", "dl", "dt", "em",
        "figcaption", "figure", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "i", "img", "ins",
        "kbd", "li", "mark", "ol", "p", "picture", "pre", "q", "s", "samp", "small", "source",
        "span", "strong", "sub", "summary", "sup", "table", "tbody", "td", "tfoot", "th",
        "thead", "time", "tr", "u", "ul", "var", "video", "wbr",
    ]
    private static let safeHTMLAttrs: Set<String> = [
        "align", "alt", "border", "cellpadding", "cellspacing", "class", "colspan", "controls",
        "datetime", "dir", "height", "href", "id", "lang", "loading", "loop", "media", "muted",
        "open", "playsinline", "poster", "rel", "rowspan", "sizes", "src", "srcset", "start",
        "target", "title", "type", "valign", "width",
    ]
    private static let htmlTagRegex = try! NSRegularExpression(
        pattern: #"</?([a-zA-Z][a-zA-Z0-9-]*)(\s+(?:[^>"']|"[^"]*"|'[^']*')*)?\s*/?>"#
    )
    private static let htmlAttrRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z][a-zA-Z0-9:-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?"#
    )
    private static let refDefRegex = try! NSRegularExpression(
        pattern: #"^\s{0,3}\[([^\]]+)\]:\s*<?([^\s>]+)>?(?:\s+(?:"([^"]*)"|'([^']*)'|\(([^)]*)\)))?\s*$"#
    )

    static func renderHTML(_ raw: String, isDark: Bool, title: String,
                           schemeHost: String = "local", machineHome: String? = nil) -> String {
        let clean = SafeMarkdown.sanitize(raw, maxCharacters: 1_024_000)
        var allLines = clean.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var ctx = RenderContext(schemeHost: schemeHost, machineHome: machineHome, isDark: isDark)

        // Extract optional YAML frontmatter (`---` ... `---` at line 0).
        var frontmatterHTML = ""
        if allLines.count >= 3, allLines[0].trimmingCharacters(in: .whitespaces) == "---" {
            let searchEnd = min(allLines.count, 50)
            if let closeIdx = (1..<searchEnd).first(where: {
                let t = allLines[$0].trimmingCharacters(in: .whitespaces)
                return t == "---" || t == "..."
            }) {
                let fmLines = Array(allLines[1..<closeIdx])
                let pairs = parseFrontmatter(fmLines)
                if !pairs.isEmpty {
                    frontmatterHTML = renderFrontmatter(pairs)
                    allLines.removeFirst(closeIdx + 1)
                }
            }
        }

        // Pre-pass: extract link reference definitions and footnote definitions outside code fences.
        var bodyLines: [String] = []
        var inFence: (char: Character, count: Int)?
        var lineIdx = 0
        while lineIdx < allLines.count {
            let line = allLines[lineIdx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let fence = inFence {
                if isClosingFence(trimmed, char: fence.char, minCount: fence.count) {
                    inFence = nil
                }
                bodyLines.append(line)
                lineIdx += 1
                continue
            }
            if let open = parseOpeningFence(trimmed) {
                inFence = (open.char, open.count)
                bodyLines.append(line)
                lineIdx += 1
                continue
            }
            // Footnote definition `[^id]: text`
            if trimmed.hasPrefix("[^"), let colonRange = trimmed.range(of: "]:") {
                let id = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<colonRange.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                if !id.isEmpty, !id.contains("]") {
                    var noteText = String(trimmed[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    lineIdx += 1
                    while lineIdx < allLines.count && (allLines[lineIdx].hasPrefix("  ") || allLines[lineIdx].hasPrefix("\t")) {
                        noteText += " " + allLines[lineIdx].trimmingCharacters(in: .whitespaces)
                        lineIdx += 1
                    }
                    ctx.footnotes[id] = noteText
                    continue
                }
            }
            // Reference link definition `[id]: url "title"`
            if let (key, def) = parseRefDefinition(line) {
                ctx.refs[key] = def
                lineIdx += 1
                continue
            }
            bodyLines.append(line)
            lineIdx += 1
        }

        var body = frontmatterHTML + renderBlocks(bodyLines, ctx: &ctx)

        // Append used footnotes footer
        if !ctx.usedFootnotes.isEmpty {
            body += "<section class=\"footnotes\"><hr><ol>\n"
            for (idx, id) in ctx.usedFootnotes.enumerated() {
                let num = idx + 1
                let note = ctx.footnotes[id] ?? ""
                body += "<li id=\"fn-\(escapeHTML(id))\">\(renderInline(note, ctx: &ctx)) <a class=\"fn-back\" href=\"#fnref-\(escapeHTML(id))\" title=\"Back to text\">↩</a></li>\n"
                _ = num
            }
            body += "</ol></section>\n"
        }

        return wrapDocument(body: body, isDark: isDark, title: title)
    }

    private static func parseFrontmatter(_ lines: [String]) -> [(String, String)] {
        var pairs: [(String, String)] = []
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            guard let colon = t.firstIndex(of: ":") else { return [] }
            let key = String(t[..<colon]).trimmingCharacters(in: .whitespaces)
            var val = String(t[t.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                if val.count >= 2 { val = String(val.dropFirst().dropLast()) }
            }
            if !key.isEmpty && !val.isEmpty {
                pairs.append((key, val))
            }
        }
        return pairs
    }

    private static func renderFrontmatter(_ pairs: [(String, String)]) -> String {
        var out = "<div class=\"frontmatter\">"
        for (k, v) in pairs {
            out += "<span class=\"fm-item\"><span class=\"fm-key\">\(escapeHTML(k))</span><span class=\"fm-val\">\(escapeHTML(v))</span></span>"
        }
        out += "</div>\n"
        return out
    }

    private static func renderBlocks(_ lines: [String], ctx: inout RenderContext) -> String {
        var body = ""
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block (3+ backticks or 3+ tildes)
            if let fence = parseOpeningFence(trimmed) {
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if isClosingFence(lines[i].trimmingCharacters(in: .whitespaces), char: fence.char, minCount: fence.count) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                body += renderCodeBlock(codeLines, language: fence.info)
                continue
            }

            // Horizontal rule
            if isHorizontalRule(trimmed) {
                body += "<hr>\n"
                i += 1
                continue
            }

            // ATX Heading (# .. ######)
            if let (level, text) = parseHeading(trimmed) {
                let slug = ctx.nextSlug(for: text)
                body += "<h\(level) id=\"\(escapeHTML(slug))\">\(renderInline(text, ctx: &ctx))</h\(level)>\n"
                i += 1
                continue
            }

            // Setext heading (underline === or ---)
            if i + 1 < lines.count, let level = parseSetextUnderline(lines[i + 1]),
               !trimmed.hasPrefix(">"), !isBullet(trimmed), parseOrderedItem(trimmed) == nil, !trimmed.hasPrefix("<") {
                let slug = ctx.nextSlug(for: trimmed)
                body += "<h\(level) id=\"\(escapeHTML(slug))\">\(renderInline(trimmed, ctx: &ctx))</h\(level)>\n"
                i += 2
                continue
            }

            // GFM Table (header row + separator row)
            if line.contains("|"), i + 1 < lines.count, let aligns = parseTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(line)
                i += 2
                body += "<div class=\"table-wrap\"><table><thead><tr>"
                for (colIdx, h) in headers.enumerated() {
                    let align = colIdx < aligns.count ? aligns[colIdx] : .left
                    body += "<th style=\"text-align:\(align.rawValue)\">\(renderInline(h, ctx: &ctx))</th>"
                }
                body += "</tr></thead><tbody>\n"
                while i < lines.count {
                    let rowLine = lines[i]
                    let rowTrim = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrim.isEmpty || !rowTrim.contains("|") { break }
                    let cols = splitTableRow(rowLine)
                    body += "<tr>"
                    for colIdx in 0..<max(headers.count, cols.count) {
                        let c = colIdx < cols.count ? cols[colIdx] : ""
                        let align = colIdx < aligns.count ? aligns[colIdx] : .left
                        body += "<td style=\"text-align:\(align.rawValue)\">\(renderInline(c, ctx: &ctx))</td>"
                    }
                    body += "</tr>\n"
                    i += 1
                }
                body += "</tbody></table></div>\n"
                continue
            }

            // Blockquote & GFM Alerts (> [!NOTE], [!TIP], [!IMPORTANT], [!WARNING], [!CAUTION])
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
                if let first = quoteLines.first, let alert = parseGFMAlert(first) {
                    let rest = Array(quoteLines.dropFirst())
                    let inner = renderBlocks(rest, ctx: &ctx)
                    body += "<div class=\"md-alert md-alert-\(alert.kind)\"><div class=\"md-alert-title\">\(alert.icon) \(alert.label)</div>\(inner)</div>\n"
                } else {
                    let inner = renderBlocks(quoteLines, ctx: &ctx)
                    body += "<blockquote>\(inner)</blockquote>\n"
                }
                continue
            }

            // Lists (unordered, ordered, task lists — with nesting!)
            if isBullet(trimmed) || parseOrderedItem(trimmed) != nil {
                let (html, consumed) = renderList(lines, start: i, baseIndent: leadingIndent(line), ctx: &ctx)
                body += html
                i = consumed
                continue
            }

            // Safe HTML block (e.g. <details>, <div>, <figure>, <table>, <p>, <img>, <center>)
            if let htmlBlockTag = parseBlockHTMLOpenTag(trimmed) {
                var htmlLines: [String] = []
                let closeMarker = "</\(htmlBlockTag)>"
                let selfClosing = trimmed.hasSuffix("/>") || ["img", "hr", "br", "source"].contains(htmlBlockTag)
                htmlLines.append(line)
                i += 1
                if !selfClosing && !trimmed.lowercased().contains(closeMarker) {
                    while i < lines.count {
                        let l = lines[i]
                        htmlLines.append(l)
                        i += 1
                        if l.lowercased().contains(closeMarker) { break }
                    }
                }
                let rawBlock = htmlLines.joined(separator: "\n")
                body += sanitizeHTML(rawBlock, schemeHost: ctx.schemeHost, machineHome: ctx.machineHome) + "\n"
                continue
            }

            // Paragraph
            var paraLines: [String] = []
            while i < lines.count {
                let l = lines[i]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || parseOpeningFence(t) != nil || t.hasPrefix(">")
                    || parseHeading(t) != nil || isBullet(t) || parseOrderedItem(t) != nil
                    || isHorizontalRule(t) || parseBlockHTMLOpenTag(t) != nil {
                    break
                }
                if l.contains("|"), i + 1 < lines.count, parseTableSeparator(lines[i + 1]) != nil { break }
                paraLines.append(l.hasSuffix("  ") ? String(t) + "\u{000B}" : t)
                i += 1
            }
            let joined = paraLines.joined(separator: " ")
            let rendered = renderInline(joined, ctx: &ctx).replacingOccurrences(of: "\u{000B} ", with: "<br>").replacingOccurrences(of: "\u{000B}", with: "<br>")
            body += "<p>\(rendered)</p>\n"
        }

        return body
    }

    private static func renderList(_ lines: [String], start: Int, baseIndent: Int, ctx: inout RenderContext) -> (String, Int) {
        let firstTrim = lines[start].trimmingCharacters(in: .whitespaces)
        let ordered = parseOrderedItem(firstTrim) != nil
        let tag = ordered ? "ol" : "ul"
        var out = "<\(tag)>\n"
        var i = start

        while i < lines.count {
            let rawLine = lines[i]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                // Peek ahead: if the next non-empty line continues this list at >= baseIndent, keep going.
                var peek = i + 1
                while peek < lines.count && lines[peek].trimmingCharacters(in: .whitespaces).isEmpty { peek += 1 }
                if peek < lines.count {
                    let nextIndent = leadingIndent(lines[peek])
                    let nextTrim = lines[peek].trimmingCharacters(in: .whitespaces)
                    let sameType = ordered ? (parseOrderedItem(nextTrim) != nil) : isBullet(nextTrim)
                    if nextIndent == baseIndent && sameType {
                        i = peek
                        continue
                    }
                }
                break
            }

            let indent = leadingIndent(rawLine)
            if indent < baseIndent { break }
            if indent > baseIndent {
                // Indented continuation or nested list handled by previous item; break back to parent.
                break
            }

            let itemContent: String
            if ordered {
                guard let parsed = parseOrderedItem(trimmed) else { break }
                itemContent = parsed
            } else {
                guard isBullet(trimmed) else { break }
                itemContent = String(trimmed.dropFirst(2))
            }

            i += 1

            // Gather continuation text and nested lists belonging to this list item.
            var continuationText = itemContent
            var nestedHTML = ""
            while i < lines.count {
                let nextLine = lines[i]
                let nextTrim = nextLine.trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty { break }
                let nextIndent = leadingIndent(nextLine)
                if nextIndent <= baseIndent { break }
                if isBullet(nextTrim) || parseOrderedItem(nextTrim) != nil {
                    let (sub, nextIdx) = renderList(lines, start: i, baseIndent: nextIndent, ctx: &ctx)
                    nestedHTML += sub
                    i = nextIdx
                } else {
                    continuationText += " " + nextTrim
                    i += 1
                }
            }

            if !ordered && (continuationText.hasPrefix("[x] ") || continuationText.hasPrefix("[X] ")) {
                let rest = String(continuationText.dropFirst(4))
                out += "<li class=\"task\"><input type=\"checkbox\" checked disabled><span>\(renderInline(rest, ctx: &ctx))</span>\(nestedHTML)</li>\n"
            } else if !ordered && continuationText.hasPrefix("[ ] ") {
                let rest = String(continuationText.dropFirst(4))
                out += "<li class=\"task\"><input type=\"checkbox\" disabled><span>\(renderInline(rest, ctx: &ctx))</span>\(nestedHTML)</li>\n"
            } else {
                out += "<li>\(renderInline(continuationText, ctx: &ctx))\(nestedHTML)</li>\n"
            }
        }

        out += "</\(tag)>\n"
        return (out, i)
    }

    private static func renderCodeBlock(_ codeLines: [String], language: String) -> String {
        let lang = language.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let fakePath = lang.isEmpty ? "code.txt" : "code.\(lang)"
        let highlighted = codeLines.map { line -> String in
            let spans = DiffSyntaxTokenizer.tokenize(line, path: fakePath)
            guard !spans.isEmpty else { return escapeHTML(line) }
            let ns = line as NSString
            var cursor = 0
            var out = ""
            for span in spans.sorted(by: { $0.range.location < $1.range.location }) {
                let loc = span.range.location
                let end = loc + span.range.length
                guard loc >= cursor, end <= ns.length else { continue }
                if loc > cursor {
                    out += escapeHTML(ns.substring(with: NSRange(location: cursor, length: loc - cursor)))
                }
                let cls: String
                switch span.kind {
                case .comment: cls = "tok-cm"
                case .string: cls = "tok-st"
                case .keyword: cls = "tok-kw"
                case .number: cls = "tok-nu"
                case .type: cls = "tok-ty"
                }
                out += "<span class=\"\(cls)\">\(escapeHTML(ns.substring(with: span.range)))</span>"
                cursor = end
            }
            if cursor < ns.length {
                out += escapeHTML(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
            }
            return out
        }.joined(separator: "\n")

        let langLabel = lang.isEmpty ? "" : "<span class=\"code-lang\">\(escapeHTML(lang))</span>"
        return """
        <div class="code-block">
          <div class="code-bar">\(langLabel)<button type="button" class="copy-btn" onclick="clothoCopyCode(this)">Copy</button></div>
          <pre><code>\(highlighted)</code></pre>
        </div>
        """
    }

    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func leadingIndent(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 4 }
            else { break }
        }
        return count
    }

    private static func parseOpeningFence(_ trimmed: String) -> (char: Character, count: Int, info: String)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let info = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") { return nil }
        return (first, count, info)
    }

    private static func isClosingFence(_ trimmed: String, char: Character, minCount: Int) -> Bool {
        guard trimmed.count >= minCount else { return false }
        return trimmed.allSatisfy { $0 == char }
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
        var text = trimmed[trimmed.index(after: idx)...].trimmingCharacters(in: .whitespaces)
        // Strip optional trailing closing `#` sequence
        while text.hasSuffix("#") {
            let dropped = text.dropLast()
            if dropped.isEmpty || dropped.last == " " || dropped.last == "#" {
                text = String(dropped)
            } else { break }
        }
        text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    private static func parseSetextUnderline(_ line: String) -> Int? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.count >= 3 else { return nil }
        if t.allSatisfy({ $0 == "=" }) { return 1 }
        if t.allSatisfy({ $0 == "-" }) { return 2 }
        return nil
    }

    private static func parseGFMAlert(_ firstLine: String) -> (kind: String, icon: String, label: String)? {
        switch firstLine.trimmingCharacters(in: .whitespaces).uppercased() {
        case "[!NOTE]": return ("note", "ℹ", "Note")
        case "[!TIP]": return ("tip", "✦", "Tip")
        case "[!IMPORTANT]": return ("important", "◈", "Important")
        case "[!WARNING]": return ("warning", "▲", "Warning")
        case "[!CAUTION]": return ("caution", "⊘", "Caution")
        default: return nil
        }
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

    private static func parseTableSeparator(_ line: String) -> [ColumnAlign]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return nil }
        let cells = splitTableRow(trimmed)
        guard !cells.isEmpty else { return nil }
        var aligns: [ColumnAlign] = []
        for cell in cells {
            let s = cell.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty, s.allSatisfy({ $0 == "-" || $0 == ":" }), s.contains("-") else { return nil }
            let left = s.hasPrefix(":")
            let right = s.hasSuffix(":")
            if left && right { aligns.append(.center) }
            else if right { aligns.append(.right) }
            else { aligns.append(.left) }
        }
        return aligns
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") && !s.hasSuffix("\\|") { s.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in s {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func parseRefDefinition(_ line: String) -> (String, RefLink)? {
        let ns = line as NSString
        guard let m = refDefRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let key = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces).lowercased()
        let url = ns.substring(with: m.range(at: 2))
        var title: String?
        for idx in 3...5 {
            let r = m.range(at: idx)
            if r.location != NSNotFound { title = ns.substring(with: r); break }
        }
        return key.isEmpty ? nil : (key, RefLink(url: url, title: title))
    }

    private static func parseBlockHTMLOpenTag(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix("<"), !trimmed.hasPrefix("</"), !trimmed.hasPrefix("<!"), !trimmed.hasPrefix("<http") else {
            return nil
        }
        let after = trimmed.dropFirst()
        var name = ""
        for ch in after {
            if ch.isLetter || ch.isNumber { name.append(ch) } else { break }
        }
        let lower = name.lowercased()
        let blockTags: Set<String> = ["details", "div", "figure", "table", "p", "img", "picture", "video", "audio", "center", "blockquote", "hr"]
        return blockTags.contains(lower) ? lower : nil
    }

    /// Sanitizes raw HTML embedded in Markdown: strips unsafe tags/events/JS URLs while keeping
    /// safe structural & media tags and rewriting `file://`/`~/` src/href to `clotho-file://`.
    static func sanitizeHTML(_ raw: String, schemeHost: String, machineHome: String?) -> String {
        // Strip script/style/iframe/object/embed elements including their bodies first.
        var stripped = raw
        for dangerous in ["script", "style", "iframe", "object", "embed", "form"] {
            if let rx = try? NSRegularExpression(pattern: "(?is)<\(dangerous)\\b[^>]*>.*?</\(dangerous)>") {
                stripped = rx.stringByReplacingMatches(in: stripped, range: NSRange(location: 0, length: (stripped as NSString).length), withTemplate: "")
            }
        }
        let ns = stripped as NSString
        let matches = htmlTagRegex.matches(in: stripped, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return stripped }

        let out = NSMutableString(string: stripped)
        for match in matches.reversed() {
            let full = ns.substring(with: match.range)
            let tagName = ns.substring(with: match.range(at: 1)).lowercased()
            guard safeHTMLTags.contains(tagName) else {
                out.replaceCharacters(in: match.range, with: "")
                continue
            }
            let isClosing = full.hasPrefix("</")
            if isClosing {
                out.replaceCharacters(in: match.range, with: "</\(tagName)>")
                continue
            }
            let isSelfClosing = full.hasSuffix("/>")
            var cleanAttrs: [String] = []
            let attrRange = match.range(at: 2)
            if attrRange.location != NSNotFound {
                let attrStr = ns.substring(with: attrRange)
                let attrNS = attrStr as NSString
                for am in htmlAttrRegex.matches(in: attrStr, range: NSRange(location: 0, length: attrNS.length)) {
                    let attrName = attrNS.substring(with: am.range(at: 1)).lowercased()
                    guard safeHTMLAttrs.contains(attrName), !attrName.hasPrefix("on") else { continue }
                    var rawVal: String?
                    for idx in 2...4 {
                        let r = am.range(at: idx)
                        if r.location != NSNotFound { rawVal = attrNS.substring(with: r); break }
                    }
                    if let rawVal {
                        if ["src", "href", "poster"].contains(attrName) {
                            guard let safe = safeHref(rawVal, allowRelative: true, schemeHost: schemeHost, machineHome: machineHome) else { continue }
                            cleanAttrs.append("\(attrName)=\"\(escapeHTML(safe))\"")
                        } else if attrName == "srcset" {
                            let rewritten = rawVal.split(separator: ",").compactMap { entry -> String? in
                                let parts = entry.trimmingCharacters(in: .whitespaces).split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                                guard let first = parts.first,
                                      let safe = safeHref(String(first), allowRelative: true, schemeHost: schemeHost, machineHome: machineHome) else { return nil }
                                return parts.count == 2 ? "\(safe) \(parts[1])" : safe
                            }.joined(separator: ", ")
                            if !rewritten.isEmpty { cleanAttrs.append("srcset=\"\(escapeHTML(rewritten))\"") }
                        } else {
                            cleanAttrs.append("\(attrName)=\"\(escapeHTML(rawVal))\"")
                        }
                    } else {
                        cleanAttrs.append(attrName)
                    }
                }
            }
            let attrText = cleanAttrs.isEmpty ? "" : " " + cleanAttrs.joined(separator: " ")
            out.replaceCharacters(in: match.range, with: "<\(tagName)\(attrText)\(isSelfClosing ? " /" : "")>")
        }
        return out as String
    }

    static func renderInline(_ text: String) -> String {
        var ctx = RenderContext(schemeHost: "local", machineHome: nil, isDark: true)
        return renderInline(text, ctx: &ctx)
    }

    private static func renderInline(_ text: String, ctx: inout RenderContext) -> String {
        let chars = Array(text)
        let n = chars.count
        var out = ""
        var i = 0

        while i < n {
            // Backslash escape for Markdown punctuation
            if chars[i] == "\\", i + 1 < n, #"\_*[]()<>`~#!|+-."#.contains(chars[i + 1]) {
                out += escapeHTML(String(chars[i + 1]))
                i += 2
                continue
            }

            // Inline code (supports single or multi-backtick spans: `a` or ``a ` b``)
            if chars[i] == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if let end = findClosingBackticks(chars, count: ticks, from: i + ticks) {
                    var content = String(chars[(i + ticks)..<end])
                    if content.hasPrefix(" ") && content.hasSuffix(" ") && content.count >= 2 && !content.allSatisfy({ $0 == " " }) {
                        content = String(content.dropFirst().dropLast())
                    }
                    out += "<code>\(escapeHTML(content))</code>"
                    i = end + ticks
                    continue
                }
            }

            // Image ![alt](src "title")
            if chars[i] == "!", i + 1 < n, chars[i + 1] == "[" {
                if let (label, target, title, after) = parseBracketLink(chars, from: i + 1) {
                    if let safeSrc = safeHref(target, allowRelative: true, schemeHost: ctx.schemeHost, machineHome: ctx.machineHome) {
                        let titleAttr = title.map { " title=\"\(escapeHTML($0))\"" } ?? ""
                        out += "<img src=\"\(escapeHTML(safeSrc))\" alt=\"\(escapeHTML(label))\"\(titleAttr)>"
                    } else {
                        out += escapeHTML(label)
                    }
                    i = after
                    continue
                }
            }

            // Footnote reference [^id]
            if chars[i] == "[", i + 1 < n, chars[i + 1] == "^" {
                if let close = ((i + 2)..<n).first(where: { chars[$0] == "]" }) {
                    let id = String(chars[(i + 2)..<close])
                    if let num = ctx.footnoteNumber(for: id) {
                        out += "<sup id=\"fnref-\(escapeHTML(id))\"><a class=\"fn-ref\" href=\"#fn-\(escapeHTML(id))\">[\(num)]</a></sup>"
                        i = close + 1
                        continue
                    }
                }
            }

            // Link [label](href "title") or reference link [label][ref]
            if chars[i] == "[" {
                if let (label, target, title, after) = parseBracketLink(chars, from: i) {
                    if let safe = safeHref(target, allowRelative: true, schemeHost: ctx.schemeHost, machineHome: ctx.machineHome) {
                        let titleAttr = title.map { " title=\"\(escapeHTML($0))\"" } ?? ""
                        out += "<a href=\"\(escapeHTML(safe))\"\(titleAttr)>\(renderInline(label, ctx: &ctx))</a>"
                    } else {
                        out += renderInline(label, ctx: &ctx)
                    }
                    i = after
                    continue
                }
                if let (label, refKey, after) = parseReferenceLink(chars, from: i),
                   let def = ctx.refs[refKey.lowercased()],
                   let safe = safeHref(def.url, allowRelative: true, schemeHost: ctx.schemeHost, machineHome: ctx.machineHome) {
                    let titleAttr = def.title.map { " title=\"\(escapeHTML($0))\"" } ?? ""
                    out += "<a href=\"\(escapeHTML(safe))\"\(titleAttr)>\(renderInline(label, ctx: &ctx))</a>"
                    i = after
                    continue
                }
            }

            // Autolink <https://...> or safe inline HTML tag (<img ...>, <kbd>, <br>, etc.)
            if chars[i] == "<" {
                if let close = ((i + 1)..<n).first(where: { chars[$0] == ">" }) {
                    let inside = String(chars[(i + 1)..<close])
                    let lower = inside.lowercased()
                    if lower.hasPrefix("https://") || lower.hasPrefix("http://"),
                       let safe = safeHref(inside, allowRelative: false, schemeHost: ctx.schemeHost, machineHome: ctx.machineHome) {
                        out += "<a href=\"\(escapeHTML(safe))\">\(escapeHTML(inside))</a>"
                        i = close + 1
                        continue
                    }
                    let rawTag = String(chars[i...close])
                    let tagName = extractTagName(inside)
                    if let tagName, safeHTMLTags.contains(tagName) {
                        out += sanitizeHTML(rawTag, schemeHost: ctx.schemeHost, machineHome: ctx.machineHome)
                        i = close + 1
                        continue
                    }
                }
            }

            // Strikethrough ~~...~~
            if chars[i] == "~", i + 1 < n, chars[i + 1] == "~" {
                if let end = findDouble(chars, char: "~", from: i + 2) {
                    out += "<del>\(renderInline(String(chars[(i + 2)..<end]), ctx: &ctx))</del>"
                    i = end + 2
                    continue
                }
            }

            // Bold+Italic ***...*** or ___...___
            if (chars[i] == "*" || chars[i] == "_"), i + 2 < n, chars[i + 1] == chars[i], chars[i + 2] == chars[i] {
                let marker = chars[i]
                if let end = findTriple(chars, char: marker, from: i + 3) {
                    out += "<strong><em>\(renderInline(String(chars[(i + 3)..<end]), ctx: &ctx))</em></strong>"
                    i = end + 3
                    continue
                }
            }

            // Bold **...** or __...__
            if (chars[i] == "*" || chars[i] == "_"), i + 1 < n, chars[i + 1] == chars[i] {
                let marker = chars[i]
                let prevIsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                if !(marker == "_" && prevIsWord), let end = findDouble(chars, char: marker, from: i + 2) {
                    out += "<strong>\(renderInline(String(chars[(i + 2)..<end]), ctx: &ctx))</strong>"
                    i = end + 2
                    continue
                }
            }

            // Italic *...* or _..._
            if chars[i] == "*" || chars[i] == "_" {
                let marker = chars[i]
                let prevIsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                if !(marker == "_" && prevIsWord),
                   let end = ((i + 1)..<n).first(where: { idx in
                       chars[idx] == marker && (idx + 1 >= n || chars[idx + 1] != marker)
                   }), end > i + 1, chars[i + 1] != " ", chars[end - 1] != " " {
                    out += "<em>\(renderInline(String(chars[(i + 1)..<end]), ctx: &ctx))</em>"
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
                    if let safe = safeHref(urlStr, allowRelative: false, schemeHost: ctx.schemeHost, machineHome: ctx.machineHome) {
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

    private static func extractTagName(_ inside: String) -> String? {
        var s = inside.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("/") { s.removeFirst() }
        var name = ""
        for ch in s {
            if ch.isLetter || ch.isNumber { name.append(ch) } else { break }
        }
        return name.isEmpty ? nil : name.lowercased()
    }

    private static func findClosingBackticks(_ chars: [Character], count: Int, from start: Int) -> Int? {
        var idx = start
        while idx < chars.count {
            if chars[idx] == "`" {
                var run = 0
                while idx + run < chars.count && chars[idx + run] == "`" { run += 1 }
                if run == count { return idx }
                idx += run
            } else {
                idx += 1
            }
        }
        return nil
    }

    private static func findDouble(_ chars: [Character], char: Character, from start: Int) -> Int? {
        var idx = start
        while idx + 1 < chars.count {
            if chars[idx] == char && chars[idx + 1] == char { return idx }
            idx += 1
        }
        return nil
    }

    private static func findTriple(_ chars: [Character], char: Character, from start: Int) -> Int? {
        var idx = start
        while idx + 2 < chars.count {
            if chars[idx] == char && chars[idx + 1] == char && chars[idx + 2] == char { return idx }
            idx += 1
        }
        return nil
    }

    /// Parses `[label](target "optional title")`, handling nested `[...]` (e.g. linked badges `[![img](a.svg)](url)`).
    private static func parseBracketLink(_ chars: [Character], from openBracket: Int) -> (String, String, String?, Int)? {
        let n = chars.count
        guard openBracket < n, chars[openBracket] == "[" else { return nil }
        var bracketDepth = 0
        var closeBracket = openBracket + 1
        while closeBracket < n {
            if chars[closeBracket] == "\\" { closeBracket += 2; continue }
            if chars[closeBracket] == "[" { bracketDepth += 1 }
            else if chars[closeBracket] == "]" {
                if bracketDepth == 0 { break }
                bracketDepth -= 1
            }
            closeBracket += 1
        }
        guard closeBracket + 1 < n, chars[closeBracket] == "]", chars[closeBracket + 1] == "(" else { return nil }
        var depth = 0
        var closeParen = closeBracket + 2
        while closeParen < n {
            if chars[closeParen] == "\\" { closeParen += 2; continue }
            if chars[closeParen] == "(" { depth += 1 }
            else if chars[closeParen] == ")" {
                if depth == 0 { break }
                depth -= 1
            }
            closeParen += 1
        }
        guard closeParen < n, chars[closeParen] == ")" else { return nil }
        let label = String(chars[(openBracket + 1)..<closeBracket])
        let rawInner = String(chars[(closeBracket + 2)..<closeParen]).trimmingCharacters(in: .whitespaces)
        let (target, title) = splitLinkTargetAndTitle(rawInner)
        return (label, target, title, closeParen + 1)
    }

    private static func splitLinkTargetAndTitle(_ raw: String) -> (String, String?) {
        if raw.hasPrefix("<"), let close = raw.firstIndex(of: ">") {
            let target = String(raw[raw.index(after: raw.startIndex)..<close])
            let rest = String(raw[raw.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            return (target, stripQuotes(rest))
        }
        if let spaceIdx = raw.firstIndex(where: { $0.isWhitespace }) {
            let rest = String(raw[spaceIdx...]).trimmingCharacters(in: .whitespaces)
            if (rest.hasPrefix("\"") && rest.hasSuffix("\"")) || (rest.hasPrefix("'") && rest.hasSuffix("'")) {
                return (String(raw[..<spaceIdx]), stripQuotes(rest))
            }
        }
        return (raw, nil)
    }

    private static func stripQuotes(_ s: String) -> String? {
        guard s.count >= 2, (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) else {
            return nil
        }
        return String(s.dropFirst().dropLast())
    }

    private static func parseReferenceLink(_ chars: [Character], from openBracket: Int) -> (String, String, Int)? {
        let n = chars.count
        guard openBracket < n, chars[openBracket] == "[" else { return nil }
        var close1 = openBracket + 1
        while close1 < n && chars[close1] != "]" { close1 += 1 }
        guard close1 + 1 < n, chars[close1 + 1] == "[" else { return nil }
        var close2 = close1 + 2
        while close2 < n && chars[close2] != "]" { close2 += 1 }
        guard close2 < n else { return nil }
        let label = String(chars[(openBracket + 1)..<close1])
        let ref = String(chars[(close1 + 2)..<close2])
        return (label, ref.isEmpty ? label : ref, close2 + 1)
    }

    private static func safeHref(_ raw: String, allowRelative: Bool, schemeHost: String, machineHome: String?) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !TerminalLinkDetector.containsControlOrBidi(trimmed) else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: trimmed)?.host?.isEmpty == false ? trimmed : nil
        }
        if lower.hasPrefix("file://") {
            return PreviewAssetRewriter.rewriteURL(trimmed, schemeHost: schemeHost, machineHome: machineHome)
        }
        if lower.hasPrefix("data:image/") {
            // Allow embedded PNG/JPEG/GIF/WebP/SVG data URLs in images (never data:text/html).
            return trimmed
        }
        if trimmed.hasPrefix("~/") {
            return PreviewAssetRewriter.rewriteURL(trimmed, schemeHost: schemeHost, machineHome: machineHome)
        }
        if allowRelative && !trimmed.contains(":") {
            return trimmed
        }
        return nil
    }

    private static func wrapDocument(body: String, isDark: Bool, title: String) -> String {
        let bg = isDark ? "#1a1c20" : "#ffffff"
        let fg = isDark ? "#e6e8ec" : "#1c1f24"
        let muted = isDark ? "#9aa1ad" : "#5c6470"
        let border = isDark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.12)"
        let codeBg = isDark ? "rgba(255,255,255,0.07)" : "rgba(0,0,0,0.05)"
        let preBg = isDark ? "#131519" : "#f6f8fa"
        let accent = isDark ? "#66aaff" : "#0969da"
        let tableStripe = isDark ? "rgba(255,255,255,0.03)" : "rgba(0,0,0,0.025)"
        let tokCm = isDark ? "#7c8594" : "#6a737d"
        let tokSt = isDark ? "#98c379" : "#1a7f37"
        let tokKw = isDark ? "#c678dd" : "#8250df"
        let tokNu = isDark ? "#d19a66" : "#953800"
        let tokTy = isDark ? "#61afef" : "#0550ae"

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escapeHTML(title))</title>
        <style>
          :root { color-scheme: \(isDark ? "dark" : "light"); }
          html { scroll-behavior: smooth; }
          * { box-sizing: border-box; }
          body {
            margin: 0; padding: 28px 36px 64px;
            background: \(bg); color: \(fg);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
            font-size: 14.5px; line-height: 1.65;
            max-width: 960px; margin-left: auto; margin-right: auto;
            word-wrap: break-word;
          }
          .frontmatter {
            display: flex; flex-wrap: wrap; gap: 6px 12px;
            padding: 10px 14px; margin-bottom: 20px;
            background: \(preBg); border: 1px solid \(border); border-radius: 8px;
            font-size: 12px;
          }
          .fm-item { display: inline-flex; gap: 6px; align-items: baseline; }
          .fm-key { color: \(muted); font-weight: 600; text-transform: uppercase; font-size: 10.5px; letter-spacing: 0.04em; }
          .fm-val { color: \(fg); }
          h1, h2, h3, h4, h5, h6 {
            margin-top: 1.55em; margin-bottom: 0.55em; font-weight: 600; line-height: 1.3;
          }
          h1 { font-size: 1.9em; padding-bottom: 0.3em; border-bottom: 1px solid \(border); margin-top: 0.2em; }
          h2 { font-size: 1.45em; padding-bottom: 0.25em; border-bottom: 1px solid \(border); }
          h3 { font-size: 1.2em; }
          p { margin: 0 0 1em; }
          a { color: \(accent); text-decoration: none; }
          a:hover { text-decoration: underline; }
          code {
            font-family: ui-monospace, "SF Mono", Menlo, monospace;
            font-size: 0.88em; background: \(codeBg);
            padding: 0.14em 0.38em; border-radius: 4px;
          }
          .code-block {
            position: relative; margin: 0 0 1.2em;
            background: \(preBg); border: 1px solid \(border); border-radius: 8px; overflow: hidden;
          }
          .code-bar {
            display: flex; align-items: center; justify-content: space-between;
            padding: 5px 10px 5px 14px; border-bottom: 1px solid \(border);
            font-size: 11px; color: \(muted); min-height: 28px;
          }
          .code-lang { font-family: ui-monospace, "SF Mono", Menlo, monospace; text-transform: lowercase; }
          .copy-btn {
            margin-left: auto; background: transparent; color: \(muted);
            border: 1px solid \(border); border-radius: 5px; padding: 2px 8px;
            font-size: 11px; cursor: pointer; font-family: inherit;
          }
          .copy-btn:hover { color: \(fg); border-color: \(accent); }
          pre {
            margin: 0; padding: 13px 16px; overflow-x: auto; background: transparent;
          }
          pre code { background: none; padding: 0; font-size: 12.5px; line-height: 1.55; }
          .tok-cm { color: \(tokCm); font-style: italic; }
          .tok-st { color: \(tokSt); }
          .tok-kw { color: \(tokKw); }
          .tok-nu { color: \(tokNu); }
          .tok-ty { color: \(tokTy); }
          blockquote {
            margin: 0 0 1em; padding: 6px 14px;
            border-left: 3px solid \(accent); color: \(muted);
          }
          blockquote > :last-child { margin-bottom: 0; }
          .md-alert {
            margin: 0 0 1.1em; padding: 10px 14px; border-radius: 8px;
            border: 1px solid \(border); border-left-width: 4px;
          }
          .md-alert > :last-child { margin-bottom: 0; }
          .md-alert-title { font-weight: 600; font-size: 12.5px; margin-bottom: 5px; display: flex; align-items: center; gap: 6px; }
          .md-alert-note { border-left-color: #3b82f6; background: \(isDark ? "rgba(59,130,246,0.10)" : "rgba(59,130,246,0.06)"); }
          .md-alert-note .md-alert-title { color: \(isDark ? "#60a5fa" : "#1d4ed8"); }
          .md-alert-tip { border-left-color: #22c55e; background: \(isDark ? "rgba(34,197,94,0.10)" : "rgba(34,197,94,0.06)"); }
          .md-alert-tip .md-alert-title { color: \(isDark ? "#4ade80" : "#15803d"); }
          .md-alert-important { border-left-color: #a855f7; background: \(isDark ? "rgba(168,85,247,0.10)" : "rgba(168,85,247,0.06)"); }
          .md-alert-important .md-alert-title { color: \(isDark ? "#c084fc" : "#7e22ce"); }
          .md-alert-warning { border-left-color: #f59e0b; background: \(isDark ? "rgba(245,158,11,0.11)" : "rgba(245,158,11,0.07)"); }
          .md-alert-warning .md-alert-title { color: \(isDark ? "#fbbf24" : "#b45309"); }
          .md-alert-caution { border-left-color: #ef4444; background: \(isDark ? "rgba(239,68,68,0.11)" : "rgba(239,68,68,0.07)"); }
          .md-alert-caution .md-alert-title { color: \(isDark ? "#f87171" : "#b91c1c"); }
          ul, ol { margin: 0 0 1em; padding-left: 1.6em; }
          ul ul, ul ol, ol ul, ol ol { margin-top: 0.25em; margin-bottom: 0.25em; }
          li { margin: 0.28em 0; }
          li.task { list-style: none; margin-left: -1.35em; display: flex; flex-wrap: wrap; align-items: baseline; gap: 6px; }
          li.task > ul, li.task > ol { flex-basis: 100%; }
          hr { border: 0; border-top: 1px solid \(border); margin: 1.6em 0; }
          .table-wrap { overflow-x: auto; margin: 0 0 1.2em; }
          table { border-collapse: collapse; width: 100%; font-size: 13px; }
          th, td { border: 1px solid \(border); padding: 7px 11px; text-align: left; }
          th { background: \(codeBg); font-weight: 600; }
          tr:nth-child(even) td { background: \(tableStripe); }
          details { border: 1px solid \(border); border-radius: 8px; padding: 8px 12px; margin: 0 0 1em; }
          summary { cursor: pointer; font-weight: 600; }
          kbd {
            font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 0.84em;
            padding: 1px 5px; border: 1px solid \(border); border-radius: 4px; background: \(codeBg);
          }
          img {
            max-width: 100%; height: auto; border-radius: 6px; border: 1px solid \(border);
            cursor: zoom-in;
          }
          figure { margin: 0 0 1.2em; text-align: center; }
          figcaption { font-size: 12px; color: \(muted); margin-top: 6px; }
          .footnotes { margin-top: 2em; font-size: 12.5px; color: \(muted); }
          .fn-ref, .fn-back { font-size: 11px; }
          #clotho-lightbox {
            display: none; position: fixed; inset: 0; z-index: 9999;
            background: rgba(0,0,0,0.84); align-items: center; justify-content: center;
            cursor: zoom-out; padding: 24px;
          }
          #clotho-lightbox.open { display: flex; }
          #clotho-lightbox img {
            max-width: 96vw; max-height: 94vh; border: none; border-radius: 6px;
            box-shadow: 0 12px 44px rgba(0,0,0,0.6); cursor: zoom-out;
          }
        </style>
        </head>
        <body>
        \(body)
        <div id="clotho-lightbox" onclick="this.classList.remove('open')"><img id="clotho-lb-img" alt=""></div>
        <script>
        function clothoCopyCode(btn) {
          var code = btn.closest('.code-block').querySelector('pre code');
          if (!code) return;
          var text = code.innerText;
          if (navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(text).then(function() {
              btn.textContent = 'Copied';
              setTimeout(function() { btn.textContent = 'Copy'; }, 1400);
            });
          }
        }
        document.addEventListener('click', function(e) {
          var img = e.target.closest('img');
          if (!img || img.closest('a') || img.closest('#clotho-lightbox')) return;
          var lb = document.getElementById('clotho-lightbox');
          var lbImg = document.getElementById('clotho-lb-img');
          lbImg.src = img.currentSrc || img.src;
          lbImg.alt = img.alt || '';
          lb.classList.add('open');
        });
        document.addEventListener('keydown', function(e) {
          if (e.key === 'Escape') {
            var lb = document.getElementById('clotho-lightbox');
            if (lb && lb.classList.contains('open')) {
              lb.classList.remove('open');
              e.stopPropagation();
            }
          }
        });
        </script>
        </body>
        </html>
        """
    }
}

/// Serves BOTH local and remote files (HTML, Markdown, CSS, JS, images, fonts, video/audio) to
/// `WKWebView` over `clotho-file://local/...` and `clotho-file://remote/...` via `FileBackend`.
///
/// Using a unified scheme handler solves macOS `WKWebView`'s strict `file://` sandbox restrictions
/// (where `loadHTMLString` blocks all local images and `loadFileURL` blocks sibling/absolute images),
/// emits proper `HTTPURLResponse` headers (CORS + Range requests for media), rewrites `file://` and
/// `~/` references in HTML/CSS, and guards against WebKit stopped-task exceptions.
@MainActor
final class RemotePreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "clotho-file"
    static let maxAssetBytes = 50 * 1024 * 1024

    /// Standard web/document/media extensions that may be loaded from any non-sensitive path on the
    /// machine (so `<img src="/abs/path/shot.png">` and `../assets/hero.png` always render).
    private static let allowedAssetExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "avif", "bmp", "ico", "tif", "tiff", "heic", "svg",
        "mp4", "m4v", "webm", "mov", "mp3", "wav", "ogg", "m4a",
        "woff", "woff2", "ttf", "otf",
        "css", "js", "mjs", "cjs", "map", "html", "htm", "pdf", "wasm",
    ]

    /// Sensitive credential directories/files that are NEVER served as web subresources.
    private static let blockedPathSegments: [String] = [
        "/.ssh/", "/.aws/", "/.gnupg/", "/.kube/", "/Library/Keychains/",
        "/.netrc", "/.docker/config.json", "/etc/shadow", "/etc/sudoers",
        "/.npmrc", "/.pypirc", "/.git-credentials",
    ]

    var backend: FileBackend?
    var isLocal: Bool = true
    var machineHome: String?
    /// Allowed directory prefixes that arbitrary same-project fetches (`fetch('./data.json')`, etc.) may read.
    var allowedRoots: [String] = []
    /// Pre-loaded main document bytes so the initial HTML/Markdown loads instantaneously without a second RPC.
    var preloaded: (path: String, data: Data, mime: String)?

    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    static func host(isLocal: Bool) -> String {
        isLocal ? "local" : "remote"
    }

    static func url(forRemotePath path: String) -> URL? {
        url(forPath: path, isLocal: false)
    }

    static func url(forPath path: String, isLocal: Bool) -> URL? {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host(isLocal: isLocal)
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
        let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range")

        // Instant hit for the main preloaded document.
        if let preloaded, preloaded.path == stdPath {
            deliver(data: preloaded.data, mime: preloaded.mime, url: url, rangeHeader: rangeHeader, to: urlSchemeTask)
            return
        }

        guard isPathAllowed(stdPath), let backend else {
            let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/plain; charset=utf-8"])!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(Data("Forbidden".utf8))
            urlSchemeTask.didFinish()
            return
        }

        let key = ObjectIdentifier(urlSchemeTask)
        let schemeHost = url.host ?? Self.host(isLocal: isLocal)
        let home = machineHome
        let task = Task { @MainActor [weak self] in
            do {
                var data = try await Self.readAll(path: stdPath, from: backend, maxBytes: Self.maxAssetBytes)
                guard !Task.isCancelled, let self, self.activeTasks.removeValue(forKey: key) != nil else { return }
                let ext = URL(fileURLWithPath: stdPath).pathExtension.lowercased()
                if ext == "html" || ext == "htm", let text = String(data: data, encoding: .utf8) {
                    data = Data(PreviewAssetRewriter.rewriteHTML(text, schemeHost: schemeHost, machineHome: home).utf8)
                } else if ext == "css", let text = String(data: data, encoding: .utf8) {
                    data = Data(PreviewAssetRewriter.rewriteCSS(text, schemeHost: schemeHost, machineHome: home).utf8)
                }
                let mime = FilePreviewKind.mimeType(for: stdPath)
                self.deliver(data: data, mime: mime, url: url, rangeHeader: rangeHeader, to: urlSchemeTask)
            } catch {
                guard !Task.isCancelled, let self, self.activeTasks.removeValue(forKey: key) != nil else { return }
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/plain; charset=utf-8"])!
                urlSchemeTask.didReceive(resp)
                urlSchemeTask.didReceive(Data("Not found".utf8))
                urlSchemeTask.didFinish()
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

    private func deliver(data: Data, mime: String, url: URL, rangeHeader: String?, to task: WKURLSchemeTask) {
        var headers: [String: String] = [
            "Content-Type": mime,
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
        ]

        // Support HTTP Range requests (`bytes=start-end`) so `<video>` / `<audio>` seek cleanly.
        if let rangeHeader, rangeHeader.hasPrefix("bytes="), !data.isEmpty {
            let spec = String(rangeHeader.dropFirst("bytes=".count)).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bounds.count == 2 {
                let total = data.count
                let start: Int
                let end: Int
                if let s = Int(bounds[0]) {
                    start = min(max(0, s), total - 1)
                    end = min(Int(bounds[1]) ?? (total - 1), total - 1)
                } else if let suffix = Int(bounds[1]), suffix > 0 {
                    start = max(0, total - suffix)
                    end = total - 1
                } else {
                    start = 0
                    end = total - 1
                }
                if start <= end {
                    let slice = data.subdata(in: start..<(end + 1))
                    headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                    headers["Content-Length"] = String(slice.count)
                    let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
                    task.didReceive(resp)
                    task.didReceive(slice)
                    task.didFinish()
                    return
                }
            }
        }

        headers["Content-Length"] = String(data.count)
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    func isPathAllowed(_ path: String) -> Bool {
        guard !TerminalLinkDetector.containsControlOrBidi(path) else { return false }
        let lower = path.lowercased()
        for blocked in Self.blockedPathSegments {
            if lower.contains(blocked.lowercased()) { return false }
        }
        if allowedRoots.contains(where: { root in
            path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }) {
            return true
        }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return Self.allowedAssetExtensions.contains(ext)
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

/// Inline file & browser preview panel displayed over the pane area for any local or remote file.
@MainActor
final class FilePreviewView: NSView, WKNavigationDelegate, WKUIDelegate, NSSearchFieldDelegate {
    enum Mode: Int { case preview = 0, source = 1 }

    struct HistoryEntry {
        let machineKey: MachineKey
        let machineLabel: String
        let isLocal: Bool
        let machineHome: String?
        let path: String
        let line: Int?
        let repoRoot: String?
        let backend: FileBackend
    }

    static var headerHeight: CGFloat { s(36) }
    static let maxTextBytes = 8 * 1024 * 1024
    static let maxMediaBytes = 50 * 1024 * 1024

    let backButton = NSButton()
    let navBackButton = NSButton()
    let navForwardButton = NSButton()
    let fileIcon = NSImageView()
    let pathLabel = NSTextField(labelWithString: "")
    let machinePill = NSTextField(labelWithString: "")
    let modeControl = NSSegmentedControl(labels: ["Preview", "Source"], trackingMode: .selectOne, target: nil, action: nil)
    let zoomButton = NSButton()
    let findButton = NSButton()
    let reloadButton = NSButton()
    let openButton = NSButton()
    let copyButton = NSButton()

    let findBar = NSView()
    let findField = NSSearchField()
    let findCountLabel = NSTextField(labelWithString: "")
    private var findBarHeight: NSLayoutConstraint!
    private let progressBar = NSView()
    private var progressWidth: NSLayoutConstraint!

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
    private(set) var currentMachineHome: String?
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
    private var history: [HistoryEntry] = []
    private var historyIndex: Int = -1
    private var webZoom: CGFloat = 1.0
    private var progressObs: NSKeyValueObservation?
    private var titleObs: NSKeyValueObservation?
    private var navRule: NSBox!

    var hasKeyboard: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    var canNavigateBack: Bool { historyIndex > 0 || (webView != nil && !webView.isHidden && webView.canGoBack) }
    var canNavigateForward: Bool { historyIndex + 1 < history.count || (webView != nil && !webView.isHidden && webView.canGoForward) }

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
        config.preferences.isElementFullscreenEnabled = true
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        webView.allowsBackForwardNavigationGestures = true
        webView.setValue(false, forKey: "drawsBackground")

        progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                self?.updateProgress(wv.estimatedProgress, loading: wv.isLoading)
            }
        }
        titleObs = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                guard let self, self.currentKind == .html, self.mode == .preview else { return }
                self.updateHeaderTitle(pageTitle: wv.title)
            }
        }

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

        for (btn, symbol, tip, sel) in [
            (navBackButton, "chevron.left", "Back (⌘[)", #selector(navigateBack)),
            (navForwardButton, "chevron.right", "Forward (⌘])", #selector(navigateForward)),
        ] {
            btn.bezelStyle = .inline
            btn.isBordered = false
            btn.contentTintColor = Theme.secondaryText
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: s(11), weight: .semibold))
            btn.imagePosition = .imageOnly
            btn.toolTip = tip
            btn.setAccessibilityLabel(tip)
            btn.target = self
            btn.action = sel
            btn.isEnabled = false
            btn.isHidden = true
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        navRule = makeRule(vertical: true)
        navRule.isHidden = true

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

        zoomButton.bezelStyle = .inline
        zoomButton.isBordered = false
        zoomButton.font = .monospacedDigitSystemFont(ofSize: s(10.5), weight: .medium)
        zoomButton.contentTintColor = Theme.secondaryText
        zoomButton.toolTip = "Reset zoom to 100% (⌘0)"
        zoomButton.target = self
        zoomButton.action = #selector(resetZoomTapped)
        zoomButton.isHidden = true
        zoomButton.setContentHuggingPriority(.required, for: .horizontal)
        zoomButton.setContentCompressionResistancePriority(.required, for: .horizontal)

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
            backButton, makeRule(vertical: true), navBackButton, navForwardButton, navRule,
            fileIcon, pathLabel, machinePill,
            NSView(), zoomButton, modeControl, findButton, reloadButton, openButton, copyButton,
        ])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = s(7)
        header.edgeInsets = NSEdgeInsets(top: 0, left: s(10), bottom: 0, right: s(10))
        header.translatesAutoresizingMaskIntoConstraints = false

        let headerRule = makeRule(vertical: false)

        progressBar.wantsLayer = true
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        // Find bar (for HTML, Markdown, AND code/source)
        findBar.wantsLayer = true
        findBar.isHidden = true
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findField.placeholderString = "Find in page…"
        findField.font = .systemFont(ofSize: s(12))
        findField.delegate = self
        findField.translatesAutoresizingMaskIntoConstraints = false
        findCountLabel.font = .monospacedDigitSystemFont(ofSize: s(10.5), weight: .regular)
        findCountLabel.textColor = Theme.dimText
        findCountLabel.translatesAutoresizingMaskIntoConstraints = false
        let prevBtn = QuietButton(symbol: "chevron.up", label: "Previous Match", pointSize: s(10)) { [weak self] in self?.findPrevious() }
        let nextBtn = QuietButton(symbol: "chevron.down", label: "Next Match", pointSize: s(10)) { [weak self] in self?.findNext() }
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
        addSubview(progressBar)
        addSubview(findBar)
        addSubview(contentContainer)
        findBarHeight = findBar.heightAnchor.constraint(equalToConstant: 0)
        progressWidth = progressBar.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            headerRule.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1),
            progressBar.bottomAnchor.constraint(equalTo: headerRule.bottomAnchor),
            progressBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),
            progressWidth,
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
            progressBar.layer?.backgroundColor = Theme.accent.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
        if currentData != nil && currentKind != .html {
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

    // MARK: Loading & History

    /// Loads and previews `path` from `backend` (works identically for local and remote machines).
    func load(machineKey: MachineKey, machineLabel: String, isLocal: Bool, path: String,
              line: Int?, repoRoot: String?, backend: FileBackend,
              machineHome: String? = nil, recordHistory: Bool = true) {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        if recordHistory {
            let entry = HistoryEntry(
                machineKey: machineKey, machineLabel: machineLabel, isLocal: isLocal,
                machineHome: machineHome, path: stdPath, line: line, repoRoot: repoRoot, backend: backend
            )
            let isSameAsCurrent = historyIndex >= 0 && historyIndex < history.count
                && history[historyIndex].machineKey == machineKey
                && history[historyIndex].path == stdPath
                && history[historyIndex].line == line
            if !isSameAsCurrent {
                if historyIndex + 1 < history.count {
                    history.removeSubrange((historyIndex + 1)...)
                }
                history.append(entry)
                historyIndex = history.count - 1
            }
        }
        updateNavButtons()

        loadTask?.cancel()
        schemeHandler.cancelAll()
        hideFindBar()

        currentMachineKey = machineKey
        currentMachineLabel = machineLabel
        currentIsLocal = isLocal
        currentMachineHome = machineHome ?? (isLocal ? NSHomeDirectory() : nil)
        currentPath = stdPath
        currentLine = line
        currentBackend = backend
        currentData = nil
        currentText = nil

        let parentDir = URL(fileURLWithPath: stdPath).deletingLastPathComponent().path
        var roots = [parentDir]
        if let repoRoot, !repoRoot.isEmpty { roots.append(repoRoot) }
        currentRootDir = parentDir
        schemeHandler.backend = backend
        schemeHandler.isLocal = isLocal
        schemeHandler.machineHome = currentMachineHome
        schemeHandler.allowedRoots = roots
        schemeHandler.preloaded = nil

        updateHeaderTitle(pageTitle: nil)
        if !isLocal {
            machinePill.stringValue = " \(machineLabel) "
            machinePill.isHidden = false
        } else {
            machinePill.isHidden = true
        }
        let guessKind = FilePreviewKind.classify(path: stdPath)
        fileIcon.image = NSImage(systemSymbolName: iconSymbol(for: guessKind), accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: s(11.5), weight: .medium))
        modeControl.isHidden = true
        findButton.isHidden = true

        showStatus(loading: true, title: "Loading \(URL(fileURLWithPath: stdPath).lastPathComponent)…",
                   detail: isLocal ? stdPath : "\(machineLabel): \(stdPath)", showOpenButton: false)

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let entry = try await backend.stat(stdPath)
                guard !Task.isCancelled else { return }
                let prelimKind = FilePreviewKind.classify(path: stdPath)
                let limit = (prelimKind == .image || prelimKind == .pdf) ? Self.maxMediaBytes : Self.maxTextBytes
                if entry.size > UInt64(limit) {
                    self.currentKind = .binary
                    let sizeText = ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file)
                    self.showStatus(loading: false, title: URL(fileURLWithPath: stdPath).lastPathComponent,
                                    detail: "This file is \(sizeText) (larger than the inline preview limit).",
                                    showOpenButton: true)
                    return
                }
                let data = try await RemotePreviewSchemeHandler.readAll(path: stdPath, from: backend, maxBytes: limit)
                guard !Task.isCancelled else { return }
                self.currentData = data
                self.currentKind = FilePreviewKind.classify(path: stdPath, data: data)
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

    func resetHistory() {
        history.removeAll()
        historyIndex = -1
        updateNavButtons()
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        schemeHandler.cancelAll()
        webView.stopLoading()
        progressBar.isHidden = true
    }

    @objc func navigateBack() {
        if !webView.isHidden && webView.canGoBack {
            webView.goBack()
            updateNavButtons()
            return
        }
        guard historyIndex > 0 else { return }
        historyIndex -= 1
        let e = history[historyIndex]
        load(machineKey: e.machineKey, machineLabel: e.machineLabel, isLocal: e.isLocal,
             path: e.path, line: e.line, repoRoot: e.repoRoot, backend: e.backend,
             machineHome: e.machineHome, recordHistory: false)
    }

    @objc func navigateForward() {
        if !webView.isHidden && webView.canGoForward {
            webView.goForward()
            updateNavButtons()
            return
        }
        guard historyIndex + 1 < history.count else { return }
        historyIndex += 1
        let e = history[historyIndex]
        load(machineKey: e.machineKey, machineLabel: e.machineLabel, isLocal: e.isLocal,
             path: e.path, line: e.line, repoRoot: e.repoRoot, backend: e.backend,
             machineHome: e.machineHome, recordHistory: false)
    }

    private func updateNavButtons() {
        let showNav = history.count > 1 || (webView != nil && (webView.canGoBack || webView.canGoForward))
        navBackButton.isHidden = !showNav
        navForwardButton.isHidden = !showNav
        navRule.isHidden = !showNav
        navBackButton.isEnabled = canNavigateBack
        navForwardButton.isEnabled = canNavigateForward
    }

    private func updateHeaderTitle(pageTitle: String?) {
        guard let path = currentPath else { return }
        let lineSuffix = currentLine.map { ":\($0)" } ?? ""
        let fullPath = "\(path)\(lineSuffix)"
        pathLabel.toolTip = fullPath
        if let title = pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
           title != URL(fileURLWithPath: path).lastPathComponent {
            pathLabel.stringValue = "\(title) — \(URL(fileURLWithPath: path).lastPathComponent)"
        } else {
            pathLabel.stringValue = fullPath
        }
    }

    private func updateProgress(_ progress: Double, loading: Bool) {
        if !loading || progress >= 1.0 {
            progressBar.isHidden = true
            progressWidth.constant = 0
            return
        }
        progressBar.isHidden = false
        progressWidth.constant = max(s(12), bounds.width * CGFloat(progress))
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
        let supportsFind = showingSource || currentKind == .html || currentKind == .markdown || currentKind == .svg
        findButton.isHidden = !supportsFind
        if !supportsFind { hideFindBar() }

        if showingSource {
            updateHeaderTitle(pageTitle: nil)
            renderCode(text: currentText ?? "", path: path, highlightLine: currentLine)
            showOnly(codeScroll)
            return
        }

        let schemeHost = RemotePreviewSchemeHandler.host(isLocal: currentIsLocal)
        webView.pageZoom = webZoom
        updateZoomBadge()

        switch currentKind {
        case .html:
            // Standard browser white default background so plain HTML pages without explicit CSS
            // background colors never render dark text over Clotho's dark chrome.
            webView.setValue(true, forKey: "drawsBackground")
            let rawHTML = currentText ?? ""
            let rewritten = PreviewAssetRewriter.rewriteHTML(rawHTML, schemeHost: schemeHost, machineHome: currentMachineHome)
            if let docURL = RemotePreviewSchemeHandler.url(forPath: path, isLocal: currentIsLocal) {
                schemeHandler.preloaded = (path, Data(rewritten.utf8), "text/html; charset=utf-8")
                webView.load(URLRequest(url: docURL))
            } else {
                webView.loadHTMLString(rewritten, baseURL: nil)
            }
            showOnly(webView)

        case .markdown:
            webView.setValue(false, forKey: "drawsBackground")
            let dark = effectiveAppearance.isDark
            let html = FilePreviewMarkdown.renderHTML(
                currentText ?? "", isDark: dark,
                title: URL(fileURLWithPath: path).lastPathComponent,
                schemeHost: schemeHost, machineHome: currentMachineHome
            )
            // Serve Markdown via `clotho-file://` too so ALL relative, parent, absolute, `file://`,
            // and `~/` images render identically on both local and remote machines!
            if let docURL = RemotePreviewSchemeHandler.url(forPath: path, isLocal: currentIsLocal) {
                schemeHandler.preloaded = (path, Data(html.utf8), "text/html; charset=utf-8")
                webView.load(URLRequest(url: docURL))
            } else {
                webView.loadHTMLString(html, baseURL: nil)
            }
            showOnly(webView)

        case .svg:
            webView.setValue(false, forKey: "drawsBackground")
            let svgText = PreviewAssetRewriter.rewriteHTML(currentText ?? "", schemeHost: schemeHost, machineHome: currentMachineHome)
            let dark = effectiveAppearance.isDark
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><style>
            html,body{margin:0;height:100%;display:flex;align-items:center;justify-content:center;background:\(dark ? "#1a1c20" : "#f7f8fa");}
            svg{max-width:94vw;max-height:94vh;height:auto;width:auto;}
            </style></head><body>\(svgText)</body></html>
            """
            if let docURL = RemotePreviewSchemeHandler.url(forPath: path, isLocal: currentIsLocal) {
                schemeHandler.preloaded = (path, Data(html.utf8), "text/html; charset=utf-8")
                webView.load(URLRequest(url: docURL))
            } else {
                webView.loadHTMLString(html, baseURL: nil)
            }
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

    // MARK: Zoom

    func zoomIn() {
        if !webView.isHidden {
            webZoom = min(3.0, (webZoom + 0.1).rounded(toPlaces: 2))
            webView.pageZoom = webZoom
            updateZoomBadge()
        } else if !pdfView.isHidden {
            pdfView.zoomIn(nil)
        }
    }

    func zoomOut() {
        if !webView.isHidden {
            webZoom = max(0.5, (webZoom - 0.1).rounded(toPlaces: 2))
            webView.pageZoom = webZoom
            updateZoomBadge()
        } else if !pdfView.isHidden {
            pdfView.zoomOut(nil)
        }
    }

    func resetZoom() {
        if !webView.isHidden {
            webZoom = 1.0
            webView.pageZoom = 1.0
            updateZoomBadge()
        } else if !pdfView.isHidden {
            pdfView.autoScales = true
        }
    }

    @objc private func resetZoomTapped() { resetZoom() }

    private func updateZoomBadge() {
        let pct = Int((webZoom * 100).rounded())
        zoomButton.isHidden = webView.isHidden || pct == 100
        zoomButton.title = "\(pct)%"
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateNavButtons()
        if currentKind == .html && mode == .preview {
            updateHeaderTitle(pageTitle: webView.title)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        let scheme = url.scheme?.lowercased() ?? ""
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true

        // Allow iframes / subframes inside HTML pages (local files, HTTPS embeds, data/blob/about).
        if !isMainFrame {
            if scheme == RemotePreviewSchemeHandler.scheme || scheme == "http" || scheme == "https"
                || scheme == "about" || scheme == "data" || scheme == "blob" {
                return decisionHandler(.allow)
            }
            return decisionHandler(.cancel)
        }

        // Non-link loads on the main frame (initial load, JS hash change, history back/forward).
        if navigationAction.navigationType != .linkActivated {
            if scheme == RemotePreviewSchemeHandler.scheme || scheme == "file" || scheme == "about" || scheme == "blob" || scheme == "data" {
                return decisionHandler(.allow)
            }
            // Main-frame JS redirect to external web URL: open in default browser rather than silently dropping.
            if TerminalLinkDetector.allowedWebSchemes.contains(scheme) {
                onOpenWebURL?(url)
            }
            return decisionHandler(.cancel)
        }

        // User clicked a link on the main frame:
        if TerminalLinkDetector.allowedWebSchemes.contains(scheme) {
            onOpenWebURL?(url)
            return decisionHandler(.cancel)
        }

        if scheme == RemotePreviewSchemeHandler.scheme || scheme == "file" {
            let targetPath = URL(fileURLWithPath: url.path).standardizedFileURL.path
            // Same-document `#anchor` jump (TOC, footnotes, HTML fragment links): let WebKit scroll!
            if let currentPath, targetPath == currentPath, url.fragment != nil {
                return decisionHandler(.allow)
            }
            if let machineKey = currentMachineKey {
                var line: Int?
                if let frag = url.fragment {
                    let stripped = frag.hasPrefix("L") || frag.hasPrefix("l") ? String(frag.dropFirst()) : frag
                    line = Int(stripped.split(separator: "-", maxSplits: 1).first ?? "")
                }
                onNavigateRelativeFile?(machineKey, targetPath, line)
            }
            return decisionHandler(.cancel)
        }

        decisionHandler(.cancel)
    }

    // MARK: WKUIDelegate (full browser interactions: target=_blank, alert/confirm/prompt, file picker)

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        if TerminalLinkDetector.allowedWebSchemes.contains(scheme) {
            onOpenWebURL?(url)
        } else if (scheme == RemotePreviewSchemeHandler.scheme || scheme == "file"),
                  let machineKey = currentMachineKey {
            let targetPath = URL(fileURLWithPath: url.path).standardizedFileURL.path
            onNavigateRelativeFile?(machineKey, targetPath, nil)
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = currentPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Page Alert"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if let window {
            alert.beginSheetModal(for: window) { _ in completionHandler() }
        } else {
            alert.runModal()
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = currentPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Confirm"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        if let window {
            alert.beginSheetModal(for: window) { resp in completionHandler(resp == .alertFirstButtonReturn) }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = defaultText ?? ""
        alert.accessoryView = input
        if let window {
            alert.beginSheetModal(for: window) { resp in
                completionHandler(resp == .alertFirstButtonReturn ? input.stringValue : nil)
            }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn ? input.stringValue : nil)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let window {
            panel.beginSheetModal(for: window) { resp in
                completionHandler(resp == .OK ? panel.urls : nil)
            }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    // MARK: Find in Page (WebView + Code)

    func showFind() {
        guard !findButton.isHidden else { return }
        if findBar.isHidden {
            findBar.isHidden = false
            findBarHeight.constant = s(32)
        }
        window?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    @objc private func toggleFindBar() {
        guard !findButton.isHidden else { return }
        if findBar.isHidden {
            showFind()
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
        if !webView.isHidden {
            let clearCfg = WKFindConfiguration()
            webView.find("", configuration: clearCfg) { _ in }
        }
    }

    func findNext() {
        if !webView.isHidden {
            findInWebView(findField.stringValue, backwards: false)
        } else {
            stepSearch(by: 1)
        }
    }

    func findPrevious() {
        if !webView.isHidden {
            findInWebView(findField.stringValue, backwards: true)
        } else {
            stepSearch(by: -1)
        }
    }

    private func findInWebView(_ query: String, backwards: Bool) {
        guard !query.isEmpty else {
            findCountLabel.stringValue = ""
            webView.find("", configuration: WKFindConfiguration()) { _ in }
            return
        }
        let cfg = WKFindConfiguration()
        cfg.backwards = backwards
        cfg.caseSensitive = false
        cfg.wraps = true
        webView.find(query, configuration: cfg) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.findCountLabel.stringValue = result.matchFound ? "Found" : "0"
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard obj.object as? NSSearchField === findField else { return }
        if !webView.isHidden {
            findInWebView(findField.stringValue, backwards: false)
        } else {
            runSearch(findField.stringValue)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            hideFindBar()
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            if shift { findPrevious() } else { findNext() }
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

    func reload() {
        guard let machineKey = currentMachineKey, let path = currentPath, let backend = currentBackend else { return }
        load(machineKey: machineKey, machineLabel: currentMachineLabel, isLocal: currentIsLocal,
             path: path, line: currentLine, repoRoot: currentRootDir, backend: backend,
             machineHome: currentMachineHome, recordHistory: false)
    }

    @objc private func reloadTapped() { reload() }

    @objc private func openExternalTapped() {
        guard let machineKey = currentMachineKey, let path = currentPath else { return }
        onOpenExternal?(machineKey, path)
    }

    @objc private func copyPathTapped() {
        guard let path = currentPath else { return }
        copy(path)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHidden, hasKeyboard else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "[":
                navigateBack()
                return true
            case "]":
                navigateForward()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53 { // Esc
            if !findBar.isHidden { hideFindBar(); return }
            onClose?()
            return
        }
        if mods == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w": onClose?(); return
            case "f": showFind(); return
            case "r": reload(); return
            case "[": navigateBack(); return
            case "]": navigateForward(); return
            case "=", "+": zoomIn(); return
            case "-": zoomOut(); return
            case "0": resetZoom(); return
            default: break
            }
        }
        super.keyDown(with: event)
    }
}

private extension CGFloat {
    func rounded(toPlaces places: Int) -> CGFloat {
        let factor = pow(10.0, CGFloat(places))
        return (self * factor).rounded() / factor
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
            let home = conn.store.hello?.machine?.home ?? (conn.machine.isLocal ? NSHomeDirectory() : nil)
            openFilePreview(machineKey: key, machine: conn.machine, path: path, line: line,
                            repoRoot: store.focusedPane?.git?.root, backend: backend,
                            machineHome: home, resetHistory: false)
        }
        container.addSubview(preview)
        filePreview = preview
        return preview
    }

    /// Opens `path` from `machine` (local or remote) inline over the pane area.
    func openFilePreview(machineKey: MachineKey, machine: Machine, path: String, line: Int?,
                         repoRoot: String?, backend: FileBackend,
                         machineHome: String? = nil, resetHistory: Bool = true) {
        guard let preview = filePreview else { return }
        closeChangesDiff()
        if resetHistory {
            preview.resetHistory()
        }
        let resolvedHome = machineHome ?? connections[machineKey]?.store.hello?.machine?.home
            ?? (machine.isLocal ? NSHomeDirectory() : nil)
        filePreviewOpened = (focusedMachine, store.state.focus)
        preview.tabTitle = store.focusedTab.map { store.displayTitle(of: $0) } ?? ""
        preview.isHidden = false
        updateCoveredAccessibility()
        preview.load(machineKey: machineKey, machineLabel: machine.label, isLocal: machine.isLocal,
                     path: path, line: line, repoRoot: repoRoot, backend: backend,
                     machineHome: resolvedHome, recordHistory: true)
        window.makeFirstResponder(preview)
        log("preview: \(machineKey):\(path)\(line.map { ":\($0)" } ?? "")")
    }

    /// Closes the inline file preview and returns keyboard focus to the active terminal.
    func closeFilePreview() {
        guard isFilePreviewShown else { return }
        let hadKeyboard = filePreview.hasKeyboard
        filePreview.stop()
        filePreview.resetHistory()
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
