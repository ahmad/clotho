import Foundation

// Control/bidi-sanitized Markdown block & inline parser, Diff-to-Agent comment formatter,
// and safe post-`DiffText.display` syntax tokenizer & intra-line word diff — all Foundation-only
// so both Mac and iOS share identical rendering & security invariants.

public enum SafeMarkdown {
    public enum Inline: Equatable, Sendable {
        case text(String)
        case bold(String)
        case italic(String)
        case code(String)
        /// Only `http` / `https` URLs survive sanitization; unsafe schemes become `url == nil`.
        case link(label: String, url: URL?)
    }

    public struct OrderedItem: Equatable, Sendable {
        public var number: Int
        public var inlines: [Inline]

        public init(number: Int, inlines: [Inline]) {
            self.number = number
            self.inlines = inlines
        }
    }

    public enum Block: Equatable, Sendable {
        case heading(level: Int, inlines: [Inline])
        case paragraph([Inline])
        case codeBlock(language: String?, code: String)
        case bulletList([[Inline]])
        case orderedList([OrderedItem])
        case quote([Inline])
    }

    /// Strips C0/C1 control characters (preserving `\n` and `\t`), Unicode bidi overrides/isolates,
    /// line/paragraph separators, and private-use scalars. Always runs BEFORE any Markdown parsing.
    public static func sanitize(_ text: String, maxCharacters: Int = 16_384) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(text.unicodeScalars.count, maxCharacters))
        var count = 0
        for scalar in text.unicodeScalars {
            if count >= maxCharacters { break }
            if scalar == "\r" { continue }
            if scalar == "\n" || scalar == "\t" {
                out.append(scalar)
                count += 1
                continue
            }
            if isUnsafe(scalar) { continue }
            out.append(scalar)
            count += 1
        }
        return String(out)
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        // Bidi overrides, embeddings, isolates, and direction marks (CVE-2021-42574 "Trojan Source").
        if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
            || v == 0x200E || v == 0x200F || v == 0x061C {
            return true
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse:
            return true
        default:
            return false
        }
    }

    /// Untrusted/OSC text: never parsed as Markdown — sanitized literal paragraphs only.
    public static func plainTextBlocks(_ text: String) -> [Block] {
        let clean = sanitize(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        return [.paragraph([.text(clean)])]
    }

    /// Parses sanitized agent Markdown into structured blocks suitable for native AppKit/SwiftUI views.
    public static func parse(_ raw: String) -> [Block] {
        let clean = sanitize(raw)
        let lines = clean.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [Block] = []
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
                let langRaw = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                let lang = langRaw.isEmpty ? nil : String(langRaw.prefix(32))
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
                blocks.append(.codeBlock(language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Heading (# .. ######)
            if let heading = parseHeading(trimmed) {
                blocks.append(heading)
                i += 1
                continue
            }

            // Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    let body = t.dropFirst().trimmingCharacters(in: .whitespaces)
                    if !body.isEmpty { quoteLines.append(body) }
                    i += 1
                }
                if !quoteLines.isEmpty {
                    blocks.append(.quote(parseInlines(quoteLines.joined(separator: " "))))
                }
                continue
            }

            // Unordered list (- / * / •)
            if let firstItem = bulletBody(trimmed) {
                var items: [[Inline]] = [parseInlines(firstItem)]
                i += 1
                while i < lines.count, let item = bulletBody(lines[i].trimmingCharacters(in: .whitespaces)) {
                    items.append(parseInlines(item))
                    i += 1
                }
                blocks.append(.bulletList(items))
                continue
            }

            // Ordered list (1. / 2. ...)
            if let first = orderedBody(trimmed) {
                var items: [OrderedItem] = [OrderedItem(number: first.number, inlines: parseInlines(first.body))]
                i += 1
                while i < lines.count, let item = orderedBody(lines[i].trimmingCharacters(in: .whitespaces)) {
                    items.append(OrderedItem(number: item.number, inlines: parseInlines(item.body)))
                    i += 1
                }
                blocks.append(.orderedList(items))
                continue
            }

            // Paragraph until blank line or next block opener
            var paraLines: [String] = [trimmed]
            i += 1
            while i < lines.count {
                let next = lines[i].trimmingCharacters(in: .whitespaces)
                if next.isEmpty || next.hasPrefix("```") || next.hasPrefix("~~~")
                    || next.hasPrefix(">") || parseHeading(next) != nil
                    || bulletBody(next) != nil || orderedBody(next) != nil {
                    break
                }
                paraLines.append(next)
                i += 1
            }
            blocks.append(.paragraph(parseInlines(paraLines.joined(separator: " "))))
        }
        return blocks
    }

    /// Plain-text flattening of parsed blocks for clipboard copy or accessibility.
    public static func plainText(of blocks: [Block]) -> String {
        blocks.map { block in
            switch block {
            case let .heading(_, inlines), let .paragraph(inlines), let .quote(inlines):
                return plainText(of: inlines)
            case let .codeBlock(_, code):
                return code
            case let .bulletList(items):
                return items.map { "• " + plainText(of: $0) }.joined(separator: "\n")
            case let .orderedList(items):
                return items.map { "\($0.number). " + plainText(of: $0.inlines) }.joined(separator: "\n")
            }
        }.joined(separator: "\n\n")
    }

    public static func plainText(of inlines: [Inline]) -> String {
        inlines.map { inline in
            switch inline {
            case let .text(s), let .bold(s), let .italic(s), let .code(s): return s
            case let .link(label, _): return label
            }
        }.joined()
    }

    private static func parseHeading(_ line: String) -> Block? {
        var level = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == "#", level < 6 {
            level += 1
            idx = line.index(after: idx)
        }
        guard level > 0, idx < line.endIndex, line[idx] == " " else { return nil }
        let body = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        return .heading(level: level, inlines: parseInlines(body))
    }

    private static func bulletBody(_ line: String) -> String? {
        guard line.count >= 2 else { return nil }
        let first = line[line.startIndex]
        let second = line[line.index(after: line.startIndex)]
        guard (first == "-" || first == "*" || first == "•"), second == " " else { return nil }
        return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    private static func orderedBody(_ line: String) -> (number: Int, body: String)? {
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isASCII && line[idx].isNumber {
            idx = line.index(after: idx)
        }
        guard idx > line.startIndex, idx < line.endIndex, line[idx] == "." else { return nil }
        let afterDot = line.index(after: idx)
        guard afterDot < line.endIndex, line[afterDot] == " ",
              let num = Int(line[..<idx]) else { return nil }
        return (num, String(line[line.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces))
    }

    public static func parseInlines(_ text: String) -> [Inline] {
        var result: [Inline] = []
        var buffer = ""
        var i = text.startIndex

        func flush() {
            if !buffer.isEmpty {
                result.append(.text(buffer))
                buffer = ""
            }
        }

        while i < text.endIndex {
            // Inline code: `code`
            if text[i] == "`" {
                let start = text.index(after: i)
                if let end = text[start...].firstIndex(of: "`"), end > start {
                    flush()
                    result.append(.code(String(text[start..<end])))
                    i = text.index(after: end)
                    continue
                }
            }

            // Bold: **text**
            if text[i...].hasPrefix("**") {
                let start = text.index(i, offsetBy: 2)
                if let range = text[start...].range(of: "**"), range.lowerBound > start {
                    flush()
                    result.append(.bold(String(text[start..<range.lowerBound])))
                    i = range.upperBound
                    continue
                }
            }

            // Link: [label](url)
            if text[i] == "[" {
                let labelStart = text.index(after: i)
                if let labelEnd = text[labelStart...].firstIndex(of: "]"),
                   labelEnd > labelStart {
                    let afterBracket = text.index(after: labelEnd)
                    if afterBracket < text.endIndex, text[afterBracket] == "(" {
                        let urlStart = text.index(after: afterBracket)
                        if let urlEnd = text[urlStart...].firstIndex(of: ")") {
                            let label = String(text[labelStart..<labelEnd])
                            let rawURL = String(text[urlStart..<urlEnd]).trimmingCharacters(in: .whitespaces)
                            flush()
                            result.append(.link(label: label, url: safeWebURL(rawURL)))
                            i = text.index(after: urlEnd)
                            continue
                        }
                    }
                }
            }

            // Italic: *text* (not adjacent to spaces or another *)
            if text[i] == "*", !text[i...].hasPrefix("**") {
                let start = text.index(after: i)
                if start < text.endIndex, text[start] != " ",
                   let end = text[start...].firstIndex(of: "*"), end > start,
                   text[text.index(before: end)] != " " {
                    flush()
                    result.append(.italic(String(text[start..<end])))
                    i = text.index(after: end)
                    continue
                }
            }

            buffer.append(text[i])
            i = text.index(after: i)
        }
        flush()
        return result
    }

    private static func safeWebURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else { return nil }
        return url
    }
}

/// Shared Diff-to-Agent inline comment formatter (`@path:L42-L50: <note>`).
public enum DiffCommentFormatter {
    public static func format(path: String, startLine: Int?, endLine: Int? = nil, note: String) -> String {
        let cleanPath = DiffText.display(path).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNote = SafeMarkdown.sanitize(note, maxCharacters: 2000)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let location: String
        if let startLine, startLine > 0 {
            if let endLine, endLine > startLine {
                location = "@\(cleanPath):L\(startLine)-L\(endLine)"
            } else {
                location = "@\(cleanPath):L\(startLine)"
            }
        } else {
            location = "@\(cleanPath)"
        }
        guard !cleanNote.isEmpty else { return location }
        return "\(location): \(cleanNote)"
    }
}

/// Lightweight client-side syntax tokenizer for diff lines, strictly operating on already-sanitized
/// `DiffText.display(...)` text. Recognizes common keywords, strings, comments, numbers, and types
/// across Swift, Rust, TypeScript/JS, Python, Go, C/C++, Shell, and JSON.
public enum DiffSyntaxTokenizer {
    public enum TokenKind: Equatable, Sendable {
        case keyword
        case string
        case comment
        case number
        case type
    }

    public struct Span: Equatable, Sendable {
        /// UTF-16 range for direct `NSAttributedString` / `AttributedString` styling.
        public var range: NSRange
        public var kind: TokenKind

        public init(range: NSRange, kind: TokenKind) {
            self.range = range
            self.kind = kind
        }
    }

    private static let keywords: Set<String> = [
        // Swift / Rust / TS / Go / Python / C / Shell
        "func", "fn", "def", "function", "let", "var", "const", "mut", "static", "pub", "public",
        "private", "internal", "fileprivate", "open", "struct", "class", "enum", "protocol", "trait",
        "impl", "interface", "type", "extension", "import", "use", "from", "export", "package",
        "return", "if", "else", "guard", "switch", "match", "case", "default", "for", "while",
        "loop", "break", "continue", "in", "where", "async", "await", "try", "catch", "throw",
        "throws", "defer", "do", "self", "Self", "super", "nil", "null", "None", "true", "false",
        "True", "False", "and", "or", "not", "is", "as", "new", "mod", "crate", "ref", "move",
        "unsafe", "extern", "final", "override", "init", "deinit", "weak", "unowned", "some", "any",
        "select", "go", "chan", "range", "yield", "with", "lambda", "pass", "raise", "except", "finally",
    ]

    /// Tokenizes a single already-sanitized line of source code (`DiffText.display` is applied defensively).
    public static func tokenize(_ line: String, path: String? = nil) -> [Span] {
        let safe = DiffText.display(line)
        guard !safe.isEmpty, safe.utf16.count <= 2000 else { return [] }
        let ext = path.map { URL(fileURLWithPath: $0).pathExtension.lowercased() } ?? ""
        let hashComments = ["py", "sh", "bash", "zsh", "rb", "toml", "yaml", "yml", "mk", "cmake"].contains(ext)

        let scalars = Array(safe.unicodeScalars)
        // Precompute UTF-16 offsets per scalar index.
        var utf16Offsets: [Int] = []
        utf16Offsets.reserveCapacity(scalars.count + 1)
        var off = 0
        for s in scalars {
            utf16Offsets.append(off)
            off += s.utf16.count
        }
        utf16Offsets.append(off)

        var spans: [Span] = []
        var i = 0
        let n = scalars.count

        while i < n {
            let c = scalars[i]

            // Line comments: // or # (for hash-comment languages)
            if c == "/" && i + 1 < n && scalars[i + 1] == "/" {
                spans.append(Span(range: NSRange(location: utf16Offsets[i], length: utf16Offsets[n] - utf16Offsets[i]), kind: .comment))
                break
            }
            if hashComments && c == "#" {
                spans.append(Span(range: NSRange(location: utf16Offsets[i], length: utf16Offsets[n] - utf16Offsets[i]), kind: .comment))
                break
            }

            // Strings ("..." or '...')
            if c == "\"" || (c == "'" && ext != "rs") {
                let quote = c
                let start = i
                i += 1
                while i < n {
                    if scalars[i] == "\\" && i + 1 < n {
                        i += 2
                        continue
                    }
                    if scalars[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                spans.append(Span(range: NSRange(location: utf16Offsets[start], length: utf16Offsets[i] - utf16Offsets[start]), kind: .string))
                continue
            }

            // Numbers
            if isDigit(c) && (i == 0 || !isIdentContinue(scalars[i - 1])) {
                let start = i
                i += 1
                while i < n && (isIdentContinue(scalars[i]) || scalars[i] == ".") { i += 1 }
                spans.append(Span(range: NSRange(location: utf16Offsets[start], length: utf16Offsets[i] - utf16Offsets[start]), kind: .number))
                continue
            }

            // Identifiers -> keywords or PascalCase types
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < n && isIdentContinue(scalars[i]) { i += 1 }
                let word = String(String.UnicodeScalarView(scalars[start..<i]))
                if keywords.contains(word) {
                    spans.append(Span(range: NSRange(location: utf16Offsets[start], length: utf16Offsets[i] - utf16Offsets[start]), kind: .keyword))
                } else if word.count >= 2, let first = word.unicodeScalars.first,
                          (0x41...0x5A).contains(first.value),
                          word.unicodeScalars.dropFirst().contains(where: { (0x61...0x7A).contains($0.value) }) {
                    spans.append(Span(range: NSRange(location: utf16Offsets[start], length: utf16Offsets[i] - utf16Offsets[start]), kind: .type))
                }
                continue
            }

            i += 1
        }
        return spans
    }

    private static func isDigit(_ s: Unicode.Scalar) -> Bool { (0x30...0x39).contains(s.value) }
    private static func isIdentStart(_ s: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value) || s == "_"
    }
    private static func isIdentContinue(_ s: Unicode.Scalar) -> Bool { isIdentStart(s) || isDigit(s) }
}

/// Computes intra-line changed character spans between paired removed & added lines for crisp word-diff highlights.
public enum DiffWordDiff {
    public struct Pair: Equatable, Sendable {
        public var removedRange: NSRange?
        public var addedRange: NSRange?

        public init(removedRange: NSRange?, addedRange: NSRange?) {
            self.removedRange = removedRange
            self.addedRange = addedRange
        }
    }

    /// Finds the minimal changed middle slice (by common prefix + common suffix) in UTF-16 coordinates.
    /// Returns nil ranges when lines are identical or completely unrelated (< 25% shared characters).
    public static func highlight(removed oldLine: String, added newLine: String) -> Pair {
        let oldSafe = DiffText.display(oldLine)
        let newSafe = DiffText.display(newLine)
        let a = Array(oldSafe.utf16)
        let b = Array(newSafe.utf16)
        guard !a.isEmpty, !b.isEmpty, a != b else { return Pair(removedRange: nil, addedRange: nil) }

        var prefix = 0
        let minLen = min(a.count, b.count)
        while prefix < minLen && a[prefix] == b[prefix] { prefix += 1 }

        var suffix = 0
        while suffix < (minLen - prefix) && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }

        // Avoid lighting up the entire line when two paired lines share almost nothing.
        let shared = prefix + suffix
        guard shared * 4 >= max(a.count, b.count) else { return Pair(removedRange: nil, addedRange: nil) }

        let oldLen = a.count - prefix - suffix
        let newLen = b.count - prefix - suffix
        let rem = oldLen > 0 ? NSRange(location: prefix, length: oldLen) : nil
        let add = newLen > 0 ? NSRange(location: prefix, length: newLen) : nil
        return Pair(removedRange: rem, addedRange: add)
    }
}
