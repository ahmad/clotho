import AppKit
import ClothoKit
import SwiftTerm

// Semantic terminal links (⌘-hover underline + ⌘-click):
// - Strictly allows only `http` / `https` web URLs (rejecting `file://`, `javascript:`, `ssh:`, etc.).
// - Detects `file:line(:col)` and source/document file paths, respecting `OpenSafety` so executable
//   files are revealed in Finder instead of executed, and routing remote files through `RemoteEdits` /
//   `ChangesDiffView`.

/// The resolved semantic target under a terminal cell.
enum TerminalLinkTarget: Equatable, Sendable {
    case webURL(URL)
    case file(path: String, line: Int?, column: Int?)
}

/// One detected link match on a single terminal row.
struct TerminalLinkMatch: Equatable, Sendable {
    var target: TerminalLinkTarget
    /// Character offset range within the row's plain text string (0-based).
    var charRange: Range<Int>
    var matchedText: String
}

/// Pure, unit-testable detector & safe opener for terminal web URLs and `file:line(:col)` references.
enum TerminalLinkDetector {
    /// Schemes permitted for ⌘-click web opening. Every other scheme (`file`, `javascript`, `ssh`,
    /// `data`, `applescript`, `smb`, `mailto`, etc.) is strictly rejected.
    static let allowedWebSchemes: Set<String> = ["http", "https"]

    /// Recognised bare filenames without an extension (common in compiler / build / container output).
    static let knownExtensionlessNames: Set<String> = [
        "Makefile", "Dockerfile", "Jenkinsfile", "Procfile", "Gemfile", "Rakefile", "Brewfile",
        "Podfile", "Fastfile", "Vagrantfile", "Caddyfile", "Justfile", "Containerfile",
        "README", "LICENSE", "CHANGELOG", "CMakeLists.txt",
    ]

    /// Known file extensions eligible for bare `foo.ext` detection (paths with `/` accept any sane extension).
    static let bareFileExtensions: Set<String> = [
        "swift", "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "rb", "c", "cc", "cpp", "cxx",
        "h", "hh", "hpp", "m", "mm", "java", "kt", "kts", "cs", "php", "sh", "bash", "zsh", "fish",
        "json", "yaml", "yml", "toml", "xml", "plist", "html", "htm", "css", "scss", "less", "sql",
        "md", "markdown", "txt", "log", "csv", "env", "ini", "cfg", "conf", "lock", "diff", "patch",
        "zig", "lua", "ex", "exs", "erl", "hs", "ml", "mli", "nix", "tf", "tfvars", "proto", "graphql",
        "vue", "svelte", "astro", "gradle", "cmake", "mk", "entitlements", "xcconfig", "pbxproj",
    ]

    /// Rejects C0 controls, DEL, C1 controls (0x80...0x9F), and Trojan Source bidi overrides/isolates
    /// so visually spoofed URLs or file extensions can never become clickable terminal links.
    static func containsControlOrBidi(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            let v = s.value
            return v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
                || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
                || v == 0x200E || v == 0x200F || v == 0x061C
        }
    }

    /// Returns the semantic link covering `column` (0-based character index in `line`), if any.
    static func detect(in line: String, at column: Int) -> TerminalLinkMatch? {
        guard column >= 0 else { return nil }
        return allMatches(in: line).first { $0.charRange.contains(column) }
    }

    /// Finds every non-overlapping safe web URL and `file:line(:col)` match on `line`, left to right.
    static func allMatches(in line: String) -> [TerminalLinkMatch] {
        guard !line.isEmpty else { return [] }
        let chars = Array(line)
        var matches: [TerminalLinkMatch] = []
        var i = 0
        let n = chars.count

        while i < n {
            if chars[i] == " " || chars[i] == "\t" {
                i += 1
                continue
            }
            let tokenStart = i
            while i < n && chars[i] != " " && chars[i] != "\t" { i += 1 }
            let tokenEnd = i

            if let match = classifyToken(chars: chars, start: tokenStart, end: tokenEnd) {
                matches.append(match)
            }
        }
        return matches
    }

    private static func classifyToken(chars: [Character], start: Int, end: Int) -> TerminalLinkMatch? {
        var lo = start
        let hi = end

        // Strip common leading wrappers (`(`, `[`, `<`, `{`, quotes, backticks).
        let leadingWrappers: Set<Character> = ["(", "[", "<", "{", "\"", "'", "`"]
        while lo < hi && leadingWrappers.contains(chars[lo]) { lo += 1 }
        guard lo < hi else { return nil }

        // Strip trailing punctuation while preserving balanced `)` inside URLs (e.g. Wikipedia links).
        func trimTrailing(forURL: Bool) -> Int {
            var endIdx = hi
            while endIdx > lo {
                let last = chars[endIdx - 1]
                if "\"'`>,;.".contains(last) {
                    endIdx -= 1
                    continue
                }
                if last == ":" && forURL {
                    endIdx -= 1
                    continue
                }
                if last == ":" && !forURL {
                    // Trim trailing bare colon after path or line number (e.g. `src/main.rs:42:`).
                    endIdx -= 1
                    continue
                }
                if last == ")" {
                    let slice = chars[lo..<endIdx]
                    let opens = slice.filter { $0 == "(" }.count
                    let closes = slice.filter { $0 == ")" }.count
                    if closes > opens {
                        endIdx -= 1
                        continue
                    }
                }
                if last == "]" {
                    let slice = chars[lo..<endIdx]
                    let opens = slice.filter { $0 == "[" }.count
                    let closes = slice.filter { $0 == "]" }.count
                    if closes > opens {
                        endIdx -= 1
                        continue
                    }
                }
                if last == "}" {
                    let slice = chars[lo..<endIdx]
                    let opens = slice.filter { $0 == "{" }.count
                    let closes = slice.filter { $0 == "}" }.count
                    if closes > opens {
                        endIdx -= 1
                        continue
                    }
                }
                break
            }
            return endIdx
        }

        let rawSlice = String(chars[lo..<hi])
        // Reject C0/DEL/C1 controls and Trojan Source bidi overrides across BOTH web URLs and file paths.
        guard !containsControlOrBidi(rawSlice) else { return nil }
        // Check for any explicit URI scheme (`scheme:...`).
        if let schemeRange = rawSlice.range(of: "://") {
            let scheme = rawSlice[..<schemeRange.lowerBound].lowercased()
            let urlEnd = trimTrailing(forURL: true)
            guard urlEnd > lo else { return nil }
            let candidate = String(chars[lo..<urlEnd])
            guard allowedWebSchemes.contains(scheme),
                  let url = URL(string: candidate),
                  let host = url.host, !host.isEmpty else {
                // Explicitly reject non-http/https schemes (`file://`, `ssh://`, `smb://`, etc.)
                // AND do not fall through to treat them as file paths!
                return nil
            }
            return TerminalLinkMatch(target: .webURL(url), charRange: lo..<urlEnd, matchedText: candidate)
        }
        // Reject dangerous schemeless-authority URIs (`javascript:`, `data:`, `mailto:`, `applescript:`).
        let lowerRaw = rawSlice.lowercased()
        for blocked in ["javascript:", "data:", "vbscript:", "mailto:", "tel:", "applescript:", "ssh:", "file:"] {
            if lowerRaw.hasPrefix(blocked) { return nil }
        }

        // Otherwise inspect for `file:line(:col)` or source file path.
        let fileEnd = trimTrailing(forURL: false)
        guard fileEnd > lo else { return nil }
        let candidate = String(chars[lo..<fileEnd])
        guard let parsed = parseFileReference(candidate) else { return nil }
        return TerminalLinkMatch(
            target: .file(path: parsed.path, line: parsed.line, column: parsed.column),
            charRange: lo..<fileEnd,
            matchedText: candidate
        )
    }

    private static func parseFileReference(_ token: String) -> (path: String, line: Int?, column: Int?)? {
        guard !token.isEmpty, token.count <= 512 else { return nil }
        // Reject C0/DEL/C1 control characters and Trojan Source bidi overrides.
        guard !containsControlOrBidi(token) else { return nil }

        // Support compiler formats:
        //   path/file.swift:42:10
        //   path/file.swift:42
        //   path/file.swift(42,10)
        //   path/file.swift#L42
        var pathPart = token
        var line: Int?
        var column: Int?

        if let hashIdx = token.range(of: "#L") {
            let numStr = String(token[hashIdx.upperBound...])
            if let l = Int(numStr), l > 0 {
                pathPart = String(token[..<hashIdx.lowerBound])
                line = l
            }
        } else if token.hasSuffix(")"), let openParen = token.lastIndex(of: "(") {
            let inside = String(token[token.index(after: openParen)..<token.index(before: token.endIndex)])
            let parts = inside.split(separator: ",")
            if parts.count == 1, let l = Int(parts[0]), l > 0 {
                pathPart = String(token[..<openParen])
                line = l
            } else if parts.count == 2, let l = Int(parts[0]), let c = Int(parts[1]), l > 0, c > 0 {
                pathPart = String(token[..<openParen])
                line = l
                column = c
            }
        } else {
            let parts = token.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 3,
               let c = Int(parts[parts.count - 1]), c > 0,
               let l = Int(parts[parts.count - 2]), l > 0 {
                pathPart = parts.dropLast(2).joined(separator: ":")
                line = l
                column = c
            } else if parts.count >= 2, let l = Int(parts[parts.count - 1]), l > 0 {
                pathPart = parts.dropLast().joined(separator: ":")
                line = l
            }
        }

        // Trim optional git diff `a/` or `b/` prefixes only if nothing else breaks; keep standard paths intact.
        guard !pathPart.isEmpty, !pathPart.hasPrefix("-") else { return nil }
        // Reject pure numbers/timestamps like `12:34:56` (where pathPart would be `"12"`).
        if pathPart.allSatisfy({ $0.isNumber || $0 == "." }) { return nil }
        // Reject obvious non-file punctuation-only tokens.
        if !pathPart.contains(where: { $0.isLetter || $0.isNumber }) { return nil }

        let nsPath = pathPart as NSString
        let lastComponent = nsPath.lastPathComponent
        let ext = nsPath.pathExtension.lowercased()

        let hasSlash = pathPart.contains("/")
        let isExplicitPath = pathPart.hasPrefix("/") || pathPart.hasPrefix("./") || pathPart.hasPrefix("../") || pathPart.hasPrefix("~/")

        if isExplicitPath {
            // Require at least one non-empty path component after prefix.
            guard !lastComponent.isEmpty, lastComponent != ".", lastComponent != ".." else { return nil }
            return (pathPart, line, column)
        }
        if hasSlash {
            // Relative path like `mac/Sources/Clotho/PaneView.swift` or `src/main.rs:10`.
            guard !lastComponent.isEmpty,
                  (!ext.isEmpty && ext.count <= 12 && ext.allSatisfy { $0.isLetter || $0.isNumber })
                    || knownExtensionlessNames.contains(lastComponent)
                    || line != nil else {
                return nil
            }
            return (pathPart, line, column)
        }
        // Bare filename without slash: require a known extension or known filename (and avoid matching domain names unless line present or clearly a code file).
        if knownExtensionlessNames.contains(lastComponent) {
            return (pathPart, line, column)
        }
        if !ext.isEmpty && bareFileExtensions.contains(ext) {
            return (pathPart, line, column)
        }
        return nil
    }

    /// Resolves `rawPath` (tilde, absolute, or relative) against `cwd`, `home`, and `repoRoot`.
    /// Returns a clean standardized POSIX path, or nil if invalid.
    static func resolvePath(_ rawPath: String, cwd: String?, home: String?, repoRoot: String?) -> String? {
        guard !rawPath.isEmpty, !containsControlOrBidi(rawPath) else {
            return nil
        }
        let expanded: String
        if rawPath == "~" {
            guard let home, !home.isEmpty else { return nil }
            expanded = home
        } else if rawPath.hasPrefix("~/") {
            guard let home, !home.isEmpty else { return nil }
            expanded = (home as NSString).appendingPathComponent(String(rawPath.dropFirst(2)))
        } else if rawPath.hasPrefix("/") {
            expanded = rawPath
        } else if let cwd, !cwd.isEmpty {
            expanded = (cwd as NSString).appendingPathComponent(rawPath)
        } else if let repoRoot, !repoRoot.isEmpty {
            expanded = (repoRoot as NSString).appendingPathComponent(rawPath)
        } else {
            return nil
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// Resolves a local file checking `cwd` first, then `repoRoot`, returning the first existing file (if any).
    static func resolveExistingLocalPath(_ rawPath: String, cwd: String?, home: String?, repoRoot: String?) -> String? {
        let fm = FileManager.default
        if let primary = resolvePath(rawPath, cwd: cwd, home: home, repoRoot: nil), fm.fileExists(atPath: primary) {
            return primary
        }
        if let repoRoot, !rawPath.hasPrefix("/"), !rawPath.hasPrefix("~") {
            if let fromRepo = resolvePath(rawPath, cwd: repoRoot, home: home, repoRoot: nil), fm.fileExists(atPath: fromRepo) {
                return fromRepo
            }
            // Strip git diff `a/` or `b/` prefixes if the user clicked a diff header line.
            if rawPath.hasPrefix("a/") || rawPath.hasPrefix("b/") {
                let stripped = String(rawPath.dropFirst(2))
                if let fromRepo = resolvePath(stripped, cwd: repoRoot, home: home, repoRoot: nil), fm.fileExists(atPath: fromRepo) {
                    return fromRepo
                }
            }
        }
        return nil
    }

    /// Opens a local file safely: executable/script/app files are revealed in Finder via `OpenSafety`;
    /// normal text/code files open at `line:column` in known editors (or default app otherwise).
    @MainActor
    static func openLocalFile(path: String, line: Int?, column: Int?) {
        let url = URL(fileURLWithPath: path)
        if OpenSafety.runsWhenOpened(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        if let line, let defaultAppURL = NSWorkspace.shared.urlForApplication(toOpen: url),
           let bundleID = Bundle(url: defaultAppURL)?.bundleIdentifier?.lowercased() {
            if openInEditorAtLine(bundleID: bundleID, appURL: defaultAppURL, path: path, line: line, column: column) {
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    /// Attempts to open `path` directly at `line:column` using the default editor's bundled CLI helper.
    @MainActor
    private static func openInEditorAtLine(bundleID: String, appURL: URL, path: String, line: Int, column: Int?) -> Bool {
        let location = column.map { "\(path):\(line):\($0)" } ?? "\(path):\(line)"
        let helper: (relPath: String, args: [String])?
        switch bundleID {
        case "com.microsoft.vscode", "com.microsoft.vscodeinsiders":
            helper = ("Contents/Resources/app/bin/code", ["--goto", location])
        case "com.todesktop.230313mzl4w4u92": // Cursor
            helper = ("Contents/Resources/app/bin/cursor", ["--goto", location])
        case "com.exafunction.windsurf": // Windsurf
            helper = ("Contents/Resources/app/bin/windsurf", ["--goto", location])
        case "dev.zed.zed", "dev.zed.zed-preview":
            helper = ("Contents/MacOS/cli", [location])
        case "com.sublimetext.4", "com.sublimetext.3":
            helper = ("Contents/SharedSupport/bin/subl", [location])
        default:
            helper = nil
        }
        guard let helper else { return false }
        let cliURL = appURL.appendingPathComponent(helper.relPath)
        guard FileManager.default.isExecutableFile(atPath: cliURL.path) else { return false }
        let proc = Process()
        proc.executableURL = cliURL
        proc.arguments = helper.args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            return true
        } catch {
            return false
        }
    }
}

// MARK: - PaneTerminalView Semantic Link Hover & Click

extension PaneTerminalView {
    /// Reads one visible row (`0..<rows`) of the terminal screen as a plain string and maps
    /// each string character offset back to its terminal column index.
    func visibleRowText(row: Int) -> (text: String, offsetToCol: [Int], colToOffset: [Int])? {
        guard let terminal = swiftTermTerminal else { return nil }
        return terminal.terminalLock.withLock {
            guard row >= 0, row < terminal.rows, terminal.cols > 0 else { return nil }
            var chars: [Character] = []
            var offsetToCol: [Int] = []
            var colToOffset = Array(repeating: 0, count: terminal.cols)
            var skipNext = false
            for col in 0..<terminal.cols {
                colToOffset[col] = chars.count
                guard let cell = terminal.getCharData(col: col, row: row) else {
                    chars.append(" ")
                    offsetToCol.append(col)
                    continue
                }
                if skipNext || cell.width == 0 {
                    skipNext = false
                    continue
                }
                skipNext = cell.width > 1
                let ch = terminal.getCharacter(for: cell)
                chars.append(ch == "\u{0}" ? " " : ch)
                offsetToCol.append(col)
            }
            return (String(chars), offsetToCol, colToOffset)
        }
    }

    /// Maps a point in `PaneTerminalView` coordinates to a `(visibleRow, col)` cell coordinate.
    func cellCoordinates(at pointInView: NSPoint) -> (row: Int, col: Int, cellSize: CGSize)? {
        guard let host = superview as? PaneHostView else { return nil }
        let cell = host.cellSize
        guard cell.width > 0, cell.height > 0, bounds.contains(pointInView) else { return nil }
        let col = Int(floor(pointInView.x / cell.width))
        // `PaneTerminalView` is NOT flipped (NSView default: y=0 at bottom, y=bounds.height at top).
        let yFromTop = isFlipped ? pointInView.y : (bounds.height - pointInView.y)
        let row = Int(floor(yFromTop / cell.height))
        let dims = terminalDimensions
        guard row >= 0, row < dims.rows, col >= 0, col < dims.cols else { return nil }
        return (row, col, cell)
    }

    /// Detects any semantic link at `pointInView`, returning its visible row, column span, and target.
    func semanticLink(at pointInView: NSPoint) -> (row: Int, colRange: Range<Int>, match: TerminalLinkMatch, cellSize: CGSize)? {
        guard let coords = cellCoordinates(at: pointInView),
              let rowData = visibleRowText(row: coords.row),
              coords.col < rowData.colToOffset.count else { return nil }
        let offset = rowData.colToOffset[coords.col]
        guard let match = TerminalLinkDetector.detect(in: rowData.text, at: offset),
              match.charRange.lowerBound < rowData.offsetToCol.count,
              match.charRange.upperBound - 1 < rowData.offsetToCol.count else { return nil }
        let startCol = rowData.offsetToCol[match.charRange.lowerBound]
        let endCol = rowData.offsetToCol[match.charRange.upperBound - 1] + 1
        return (coords.row, startCol..<endCol, match, coords.cellSize)
    }
}
