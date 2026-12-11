import Foundation

/// Foundation-only terminal text cleaning and code-block extraction shared by macOS and iOS.
public enum TerminalCopy {
    /// A fenced code block extracted from terminal or agent text.
    public struct CodeBlock: Equatable, Hashable, Sendable {
        public var language: String?
        public var code: String

        public init(language: String? = nil, code: String) {
            self.language = language
            self.code = code
        }
    }

    /// Cleans raw terminal selection text:
    /// - Normalizes `\r\n` / `\r` to `\n`.
    /// - Strips trailing whitespace from every line.
    /// - Optionally strips TUI box gutters (`│`, `┃`, `║`) and pure horizontal box borders
    ///   (`stripBoxGutters: true`).
    /// - Rejoins soft-wrapped prose lines while preserving blank lines, list items, headings,
    ///   indented code, fenced code blocks, blockquotes, tables, diffs, and shell prompts.
    public static func smartClean(_ raw: String, stripBoxGutters: Bool = false) -> String {
        guard !raw.isEmpty else { return "" }
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            trimTrailingSpaces(String(line))
        }

        if stripBoxGutters {
            lines = stripBoxDrawing(lines)
        }

        var output: [String] = []
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 0

        for line in lines {
            if let opener = parseFence(line) {
                if !inFence {
                    inFence = true
                    fenceChar = opener.char
                    fenceLen = opener.count
                    output.append(line)
                    continue
                } else if opener.char == fenceChar && opener.count >= fenceLen && opener.info.isEmpty {
                    inFence = false
                    output.append(line)
                    continue
                }
            }

            if inFence {
                output.append(line)
                continue
            }

            guard let previous = output.last else {
                output.append(line)
                continue
            }

            if shouldJoinSoftWrap(previous: previous, next: line) {
                let nextTrimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                let separator = shouldJoinWithoutSpace(previous: previous, next: nextTrimmed) ? "" : " "
                output[output.count - 1] = previous + separator + nextTrimmed
            } else {
                output.append(line)
            }
        }

        return output.joined(separator: "\n")
    }

    /// Extracts all fenced code blocks (`` ``` `` or `~~~`) in order.
    public static func extractCodeBlocks(from text: String) -> [CodeBlock] {
        guard !text.isEmpty else { return [] }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var blocks: [CodeBlock] = []
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 0
        var language: String?
        var body: [String] = []

        for line in lines {
            if !inFence {
                if let opener = parseFence(line) {
                    inFence = true
                    fenceChar = opener.char
                    fenceLen = opener.count
                    let langToken = opener.info.split(whereSeparator: \.isWhitespace).first.map(String.init)
                    language = (langToken?.isEmpty == false) ? langToken : nil
                    body.removeAll(keepingCapacity: true)
                }
            } else {
                if let closer = parseFence(line),
                   closer.char == fenceChar,
                   closer.count >= fenceLen,
                   closer.info.isEmpty {
                    blocks.append(CodeBlock(language: language, code: body.joined(separator: "\n")))
                    inFence = false
                    language = nil
                    body.removeAll(keepingCapacity: true)
                } else {
                    body.append(trimTrailingSpaces(line))
                }
            }
        }

        // CommonMark closes an unclosed non-empty code fence at EOF.
        if inFence && !body.isEmpty {
            blocks.append(CodeBlock(language: language, code: body.joined(separator: "\n")))
        }

        return blocks
    }

    // MARK: Helpers

    private static func trimTrailingSpaces(_ line: String) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let prev = line.index(before: end)
            let ch = line[prev]
            if ch == " " || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(line[..<end])
    }

    private static let verticalGutters: Set<Character> = ["│", "┃", "║"]
    private static let boxBorderChars: Set<Character> = Set("─━═┌┐└┘├┤┬┴┼╭╮╰╯╔╗╚╝╠╣╦╩╬╞╡╟╢╤╧╪╫")

    private static func stripBoxDrawing(_ lines: [String]) -> [String] {
        var result: [String] = []
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if isPureBoxBorder(trimmed) {
                continue
            }
            var line = rawLine
            // Strip optional leading spaces + box gutter (`│`, `┃`, `║`) + optional single space.
            let leadingSkipped = line.drop(while: { $0 == " " || $0 == "\t" })
            if let first = leadingSkipped.first, verticalGutters.contains(first) {
                var after = leadingSkipped.dropFirst()
                if after.first == " " { after = after.dropFirst() }
                line = String(after)
            }
            // Strip trailing box gutter (`│`, `┃`, `║`) and trailing spaces.
            line = trimTrailingSpaces(line)
            if let last = line.last, verticalGutters.contains(last) {
                line = trimTrailingSpaces(String(line.dropLast()))
            }
            result.append(line)
        }
        return result
    }

    private static func isPureBoxBorder(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        var borderCount = 0
        for ch in trimmed {
            if boxBorderChars.contains(ch) {
                borderCount += 1
            } else if ch == " " || ch == "-" || ch == "+" || ch == "=" {
                continue
            } else {
                return false
            }
        }
        return borderCount >= 3
    }

    private static func parseFence(_ line: String) -> (char: Character, count: Int, info: String)? {
        // CommonMark allows up to 3 leading spaces before a fence.
        var idx = line.startIndex
        var spaces = 0
        while idx < line.endIndex && line[idx] == " " && spaces < 3 {
            idx = line.index(after: idx)
            spaces += 1
        }
        guard idx < line.endIndex else { return nil }
        let ch = line[idx]
        guard ch == "`" || ch == "~" else { return nil }
        var count = 0
        while idx < line.endIndex && line[idx] == ch {
            idx = line.index(after: idx)
            count += 1
        }
        guard count >= 3 else { return nil }
        let info = line[idx...].trimmingCharacters(in: .whitespaces)
        // Backtick info strings cannot contain backticks.
        if ch == "`" && info.contains("`") { return nil }
        return (ch, count, info)
    }

    private static func shouldJoinSoftWrap(previous: String, next: String) -> Bool {
        if previous.isEmpty || next.isEmpty { return false }
        if isStructuralLine(previous) { return false }
        if isIndentedCode(next) { return false }
        if isStructuralLine(next) || isListItem(next) { return false }

        // Preserve hard endings commonly seen in headings, labels, code, and shells.
        if let last = previous.last, [":", ";", "{", "}"].contains(last) {
            return false
        }

        let trimmedNext = next.drop(while: { $0 == " " || $0 == "\t" })
        guard let firstNext = trimmedNext.first else { return false }

        // Never join onto a line starting with a shell prompt.
        if isShellPrompt(String(trimmedNext)) { return false }

        // Long wrapped line (>= 58 chars) wraps even if the previous line happened to end a sentence.
        if previous.count >= 58 {
            return true
        }

        // Shorter wrapped lines (e.g. narrow split pane): join when the previous line did not end a
        // sentence and the next line continues mid-sentence (lowercase or continuation punctuation),
        // or the previous line is a reasonably full prose line (>= 40 chars) without terminal punctuation.
        let endsSentence = previous.last.map { ".!?…".contains($0) } ?? false
        if !endsSentence {
            if firstNext.isLowercase || ",;)]".contains(firstNext) {
                return true
            }
            if previous.count >= 40 {
                return true
            }
        }
        return false
    }

    private static func shouldJoinWithoutSpace(previous: String, next: Substring) -> Bool {
        // Rejoin a URL or filesystem path wrapped across terminal columns without inserting a space.
        if !previous.contains(" ") && !next.contains(" ") {
            if previous.hasPrefix("http://") || previous.hasPrefix("https://") || previous.hasPrefix("/") {
                return true
            }
        }
        return false
    }

    private static func isIndentedCode(_ line: String) -> Bool {
        line.hasPrefix("\t") || line.hasPrefix("  ")
    }

    private static func isStructuralLine(_ line: String) -> Bool {
        let trimmed = line.drop(while: { $0 == " " })
        guard let first = trimmed.first else { return true }
        // Markdown heading (`# Title`)
        if first == "#" {
            let afterHashes = trimmed.drop(while: { $0 == "#" })
            if afterHashes.first == " " || afterHashes.isEmpty { return true }
        }
        // Blockquote or Markdown table
        if first == ">" || first == "|" { return true }
        // Horizontal rule (`---`, `***`, `___`)
        if trimmed.count >= 3 && (first == "-" || first == "*" || first == "_") {
            if trimmed.allSatisfy({ $0 == first || $0 == " " }) { return true }
        }
        // Unified diff hunk headers
        if trimmed.hasPrefix("@@ ") || trimmed.hasPrefix("+++ ") || trimmed.hasPrefix("--- ") { return true }
        return false
    }

    private static func isListItem(_ line: String) -> Bool {
        let trimmed = line.drop(while: { $0 == " " })
        guard let first = trimmed.first else { return false }
        if ["-", "*", "+", "•", "◦", "▪"].contains(first) {
            let rest = trimmed.dropFirst()
            if rest.first == " " || rest.first == "\t" { return true }
        }
        // Ordered list (`1. `, `2) `)
        let digits = trimmed.prefix(while: \.isNumber)
        if !digits.isEmpty && digits.count <= 4 {
            let after = trimmed.dropFirst(digits.count)
            if (after.hasPrefix(". ") || after.hasPrefix(") ")) { return true }
        }
        return false
    }

    private static func isShellPrompt(_ line: String) -> Bool {
        line.hasPrefix("$ ") || line.hasPrefix("% ") || line.hasPrefix("❯ ") || line.hasPrefix(">>> ")
    }
}
