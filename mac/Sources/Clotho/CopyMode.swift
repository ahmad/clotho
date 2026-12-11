import AppKit
import ClothoKit
import SwiftTerm

// Vim Keyboard Copy Mode (`⇧⌘X`):
// Toggleable in-pane navigation & selection mode over the terminal scrollback buffer:
// - Motions: h/j/k/l (and arrows), 0/$, w/b, g/G, Ctrl-u/Ctrl-d
// - Search: / to enter query, Return to confirm, n/N for next/prev match
// - Visual selection: v (char-wise), V (line-wise)
// - Yank: y or Return copies selection (or current line) via TerminalCopy.smartClean, shows toast, and exits
// - Exit: Esc or q

/// Pure, unit-testable state machine for Vim Keyboard Copy Mode.
struct CopyModeEngine: Equatable {
    enum SelectionMode: Equatable {
        case none
        case character
        case line
    }

    struct Position: Equatable, Comparable {
        var row: Int
        var col: Int

        static func < (lhs: Position, rhs: Position) -> Bool {
            lhs.row != rhs.row ? lhs.row < rhs.row : lhs.col < rhs.col
        }
    }

    enum Action: Equatable {
        case none
        case yank(String)
        case exit
    }

    struct SearchMatch: Equatable {
        var row: Int
        var col: Int
        var length: Int
    }

    let lines: [String]
    let cols: Int
    let viewportRows: Int

    var cursor: Position
    var selectionMode: SelectionMode = .none
    var selectionAnchor: Position?
    var isSearching = false
    var searchQuery = ""
    var lastSearchQuery = ""
    var searchMatches: [SearchMatch] = []

    init(lines: [String], cols: Int, viewportRows: Int, startRow: Int? = nil, startCol: Int = 0) {
        self.lines = lines.isEmpty ? [""] : lines
        self.cols = max(1, cols)
        self.viewportRows = max(1, viewportRows)
        let row = min(max(0, startRow ?? (self.lines.count - 1)), self.lines.count - 1)
        self.cursor = Position(row: row, col: min(max(0, startCol), max(0, self.cols - 1)))
    }

    /// Status indicator label shown over the pane.
    var statusText: String {
        if isSearching { return "COPY MODE  /\(searchQuery)" }
        switch selectionMode {
        case .none:
            if !lastSearchQuery.isEmpty {
                return "COPY MODE  /\(lastSearchQuery) (\(searchMatches.count))"
            }
            return "COPY MODE"
        case .character: return "COPY MODE · VISUAL"
        case .line: return "COPY MODE · LINE"
        }
    }

    /// Normalized `(start, end)` inclusive selection range when visual selection is active.
    var selectionRange: (start: Position, end: Position)? {
        guard selectionMode != .none, let anchor = selectionAnchor else { return nil }
        return anchor <= cursor ? (anchor, cursor) : (cursor, anchor)
    }

    /// Handles a key event (characters + control flag + keyCode) and returns an action.
    mutating func handleKey(characters: String?, keyCode: UInt16, control: Bool) -> Action {
        if isSearching {
            if keyCode == 53 { // Esc cancels active search input
                isSearching = false
                searchQuery = ""
                return .none
            }
            if keyCode == 36 || keyCode == 76 { // Return commits search & jumps to match
                isSearching = false
                lastSearchQuery = searchQuery
                recomputeSearchMatches()
                jumpToSearchMatch(forward: true, includeCurrent: true)
                return .none
            }
            if keyCode == 51 { // Backspace
                if !searchQuery.isEmpty { searchQuery.removeLast() }
                recomputeSearchMatches()
                return .none
            }
            if let chars = characters, !control {
                for ch in chars where !ch.isNewline && !(ch.unicodeScalars.first?.properties.generalCategory == .control) {
                    searchQuery.append(ch)
                }
                recomputeSearchMatches()
            }
            return .none
        }

        // Esc or q exits Copy Mode.
        if keyCode == 53 { return .exit }

        if control, let ch = characters?.lowercased() {
            switch ch {
            case "u", "\u{15}":
                moveVertical(by: -max(1, viewportRows / 2))
                return .none
            case "d", "\u{04}":
                moveVertical(by: max(1, viewportRows / 2))
                return .none
            default:
                return .none
            }
        }

        // Arrow keys & Return
        switch keyCode {
        case 123: moveHorizontal(by: -1); return .none // Left
        case 124: moveHorizontal(by: 1); return .none  // Right
        case 125: moveVertical(by: 1); return .none    // Down
        case 126: moveVertical(by: -1); return .none   // Up
        case 36, 76:
            let yanked = extractYankedText()
            selectionMode = .none
            selectionAnchor = nil
            return .yank(yanked)
        default: break
        }

        guard let ch = characters?.first else { return .none }
        switch ch {
        case "q":
            return .exit
        case "h":
            moveHorizontal(by: -1)
        case "l":
            moveHorizontal(by: 1)
        case "j":
            moveVertical(by: 1)
        case "k":
            moveVertical(by: -1)
        case "0":
            cursor.col = 0
        case "$":
            cursor.col = max(0, lineLength(cursor.row) - 1)
        case "w":
            moveWordForward()
        case "b":
            moveWordBackward()
        case "g":
            cursor.row = 0
            clampCol()
        case "G":
            cursor.row = lines.count - 1
            clampCol()
        case "/":
            isSearching = true
            searchQuery = ""
        case "n":
            jumpToSearchMatch(forward: true, includeCurrent: false)
        case "N":
            jumpToSearchMatch(forward: false, includeCurrent: false)
        case "v":
            if selectionMode == .character {
                selectionMode = .none
                selectionAnchor = nil
            } else {
                selectionMode = .character
                if selectionAnchor == nil { selectionAnchor = cursor }
            }
        case "V":
            if selectionMode == .line {
                selectionMode = .none
                selectionAnchor = nil
            } else {
                selectionMode = .line
                if selectionAnchor == nil { selectionAnchor = cursor }
            }
        case "y":
            let yanked = extractYankedText()
            selectionMode = .none
            selectionAnchor = nil
            return .yank(yanked)
        default:
            break
        }
        return .none
    }

    private func lineChars(_ row: Int) -> [Character] {
        guard lines.indices.contains(row) else { return [] }
        return Array(lines[row])
    }

    private func lineLength(_ row: Int) -> Int {
        lineChars(row).count
    }

    private mutating func clampCol() {
        let maxCol = max(0, min(cols - 1, max(0, lineLength(cursor.row) - 1)))
        cursor.col = min(max(0, cursor.col), maxCol)
    }

    private mutating func moveHorizontal(by delta: Int) {
        let maxCol = max(0, min(cols - 1, max(0, lineLength(cursor.row) - 1)))
        cursor.col = min(max(0, cursor.col + delta), maxCol)
    }

    private mutating func moveVertical(by delta: Int) {
        cursor.row = min(max(0, cursor.row + delta), lines.count - 1)
        clampCol()
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private mutating func moveWordForward() {
        var row = cursor.row
        var col = cursor.col
        var chars = lineChars(row)

        if col < chars.count {
            let startIsWord = Self.isWordChar(chars[col])
            let startIsSpace = chars[col].isWhitespace
            if !startIsSpace {
                while col < chars.count && !chars[col].isWhitespace && Self.isWordChar(chars[col]) == startIsWord {
                    col += 1
                }
            }
            while col < chars.count && chars[col].isWhitespace {
                col += 1
            }
            if col < chars.count {
                cursor = Position(row: row, col: col)
                return
            }
        }
        // Advance to first non-space character on a subsequent line.
        row += 1
        while row < lines.count {
            chars = lineChars(row)
            if let idx = chars.firstIndex(where: { !$0.isWhitespace }) {
                cursor = Position(row: row, col: idx)
                return
            }
            row += 1
        }
        cursor = Position(row: lines.count - 1, col: max(0, lineLength(lines.count - 1) - 1))
    }

    private mutating func moveWordBackward() {
        var row = cursor.row
        var col = cursor.col - 1

        while row >= 0 {
            let chars = lineChars(row)
            if col >= chars.count { col = chars.count - 1 }
            while col >= 0 && chars[col].isWhitespace { col -= 1 }
            if col >= 0 {
                let isWord = Self.isWordChar(chars[col])
                while col > 0 && !chars[col - 1].isWhitespace && Self.isWordChar(chars[col - 1]) == isWord {
                    col -= 1
                }
                cursor = Position(row: row, col: col)
                return
            }
            row -= 1
            if row >= 0 { col = lineLength(row) - 1 }
        }
        cursor = Position(row: 0, col: 0)
    }

    private mutating func recomputeSearchMatches() {
        searchMatches.removeAll()
        let query = isSearching ? searchQuery : lastSearchQuery
        guard !query.isEmpty else { return }
        let lowerQuery = query.lowercased()
        let queryLen = query.count
        for (rowIdx, line) in lines.enumerated() {
            let lowerLine = line.lowercased()
            var start = lowerLine.startIndex
            while let range = lowerLine.range(of: lowerQuery, range: start..<lowerLine.endIndex) {
                let col = lowerLine.distance(from: lowerLine.startIndex, to: range.lowerBound)
                searchMatches.append(SearchMatch(row: rowIdx, col: col, length: queryLen))
                start = range.upperBound
            }
        }
    }

    private mutating func jumpToSearchMatch(forward: Bool, includeCurrent: Bool) {
        if searchMatches.isEmpty, !lastSearchQuery.isEmpty { recomputeSearchMatches() }
        guard !searchMatches.isEmpty else { return }
        if forward {
            let next = searchMatches.first { m in
                let p = Position(row: m.row, col: m.col)
                return includeCurrent ? p >= cursor : p > cursor
            } ?? searchMatches.first
            if let m = next { cursor = Position(row: m.row, col: m.col) }
        } else {
            let prev = searchMatches.last { m in
                let p = Position(row: m.row, col: m.col)
                return includeCurrent ? p <= cursor : p < cursor
            } ?? searchMatches.last
            if let m = prev { cursor = Position(row: m.row, col: m.col) }
        }
    }

    /// Extracts the selected text (or current line if no visual selection) and runs `TerminalCopy.smartClean`.
    func extractYankedText() -> String {
        guard let range = selectionRange else {
            let line = lines.indices.contains(cursor.row) ? lines[cursor.row] : ""
            return TerminalCopy.smartClean(line)
        }
        switch selectionMode {
        case .none:
            return ""
        case .line:
            let slice = (range.start.row...range.end.row).compactMap { lines.indices.contains($0) ? lines[$0] : nil }
            return TerminalCopy.smartClean(slice.joined(separator: "\n"))
        case .character:
            var parts: [String] = []
            for row in range.start.row...range.end.row {
                guard lines.indices.contains(row) else { continue }
                let chars = Array(lines[row])
                guard !chars.isEmpty else {
                    parts.append("")
                    continue
                }
                let startCol = (row == range.start.row) ? min(max(0, range.start.col), chars.count) : 0
                let endCol = (row == range.end.row) ? min(max(0, range.end.col), chars.count - 1) : (chars.count - 1)
                if startCol <= endCol && startCol < chars.count {
                    parts.append(String(chars[startCol...endCol]))
                } else {
                    parts.append("")
                }
            }
            return TerminalCopy.smartClean(parts.joined(separator: "\n"))
        }
    }
}

/// Overlay drawn over `PaneTerminalView` while Vim Keyboard Copy Mode is active.
final class CopyModeOverlayView: NSView {
    var cursorRect: NSRect = .zero
    var selectionRects: [NSRect] = []
    var matchRects: [NSRect] = []

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if !matchRects.isEmpty {
            Theme.warning.withAlphaComponent(0.30).setFill()
            for r in matchRects { NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill() }
        }
        if !selectionRects.isEmpty {
            Theme.accent.withAlphaComponent(0.35).setFill()
            for r in selectionRects { r.fill() }
        }
        if !cursorRect.isEmpty {
            Theme.caution.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: cursorRect, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}

/// Pill banner displayed at the top-right of the pane while Copy Mode is active.
final class CopyModeBadgeView: NSView {
    let label = NSTextField(labelWithString: "COPY MODE")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        label.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setText(_ text: String) {
        label.stringValue = DiffText.display(text)
    }

    func applyColors() {
        withAppearance {
            layer?.backgroundColor = Theme.caution.withAlphaComponent(0.22).cgColor
            layer?.borderColor = Theme.caution.withAlphaComponent(0.7).cgColor
            label.textColor = Theme.foreground
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}

/// Manages active Vim Keyboard Copy Mode on a single `PaneHostView`.
@MainActor
final class PaneCopyModeController {
    private weak var host: PaneHostView?
    private(set) var engine: CopyModeEngine
    let overlay = CopyModeOverlayView()
    let badge = CopyModeBadgeView()
    var onExit: (() -> Void)?
    var onYank: ((String) -> Void)?

    init(host: PaneHostView) {
        self.host = host
        let snapshot = host.terminal.readAllBufferLines()
        let startRow = snapshot.top + max(0, snapshot.rows - 1)
        self.engine = CopyModeEngine(
            lines: snapshot.lines,
            cols: snapshot.cols,
            viewportRows: snapshot.rows,
            startRow: min(startRow, max(0, snapshot.lines.count - 1)),
            startCol: 0
        )
        overlay.frame = host.terminal.frame
        badge.translatesAutoresizingMaskIntoConstraints = false
        render()
    }

    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // Let Command shortcuts (except copy mode toggle which AppKit handles) pass or cancel cleanly.
        if mods.contains(.command) { return false }
        let isControl = mods.contains(.control)
        let action = engine.handleKey(
            characters: isControl ? event.charactersIgnoringModifiers : event.characters,
            keyCode: event.keyCode,
            control: isControl
        )
        switch action {
        case .none:
            ensureCursorVisible()
            render()
            return true
        case .yank(let text):
            onYank?(text)
            onExit?()
            return true
        case .exit:
            onExit?()
            return true
        }
    }

    private func ensureCursorVisible() {
        guard let host, let geom = host.terminal.bufferGeometry else { return }
        let row = engine.cursor.row
        if row < geom.top {
            host.terminal.scrollTo(row: row)
        } else if row >= geom.top + geom.rows {
            host.terminal.scrollTo(row: max(0, row - geom.rows + 1))
        }
    }

    func render() {
        guard let host else { return }
        overlay.frame = host.terminal.frame
        badge.setText(engine.statusText)

        let geom = host.terminal.bufferGeometry
        let top = geom?.top ?? max(0, engine.lines.count - engine.viewportRows)
        let rows = geom?.rows ?? engine.viewportRows
        let cols = geom?.cols ?? engine.cols
        let cell = host.cellSize

        if engine.cursor.row >= top && engine.cursor.row < top + rows {
            overlay.cursorRect = NSRect(
                x: CGFloat(engine.cursor.col) * cell.width,
                y: CGFloat(engine.cursor.row - top) * cell.height,
                width: max(2, cell.width),
                height: cell.height
            )
        } else {
            overlay.cursorRect = .zero
        }

        var selRects: [NSRect] = []
        if let range = engine.selectionRange {
            for r in range.start.row...range.end.row where r >= top && r < top + rows {
                let c0: Int
                let c1: Int
                if engine.selectionMode == .line {
                    c0 = 0
                    c1 = cols - 1
                } else {
                    c0 = (r == range.start.row) ? range.start.col : 0
                    c1 = (r == range.end.row) ? range.end.col : (cols - 1)
                }
                if c0 <= c1 {
                    selRects.append(NSRect(
                        x: CGFloat(c0) * cell.width,
                        y: CGFloat(r - top) * cell.height,
                        width: CGFloat(c1 - c0 + 1) * cell.width,
                        height: cell.height
                    ))
                }
            }
        }
        overlay.selectionRects = selRects

        var matches: [NSRect] = []
        for m in engine.searchMatches where m.row >= top && m.row < top + rows {
            matches.append(NSRect(
                x: CGFloat(m.col) * cell.width,
                y: CGFloat(m.row - top) * cell.height,
                width: CGFloat(max(1, m.length)) * cell.width,
                height: cell.height
            ))
        }
        overlay.matchRects = matches
        overlay.needsDisplay = true
    }
}

extension PaneTerminalView {
    /// Reads all lines currently stored in SwiftTerm's scrollback + screen buffer as plain strings.
    func readAllBufferLines() -> (lines: [String], cols: Int, rows: Int, top: Int) {
        guard let term = swiftTermTerminal else {
            let dims = terminalDimensions
            return ([""], max(1, dims.cols), max(1, dims.rows), 0)
        }
        let geom = bufferGeometry
        return term.terminalLock.withLock {
            let first = term.buffer.totalLinesTrimmed
            let count = max(geom?.lineCount ?? term.rows, term.rows)
            var result: [String] = []
            result.reserveCapacity(count)
            for idx in 0..<count {
                if let bufLine = term.getScrollInvariantLine(row: first + idx) {
                    result.append(bufLine.translateToString(trimRight: true))
                } else {
                    result.append("")
                }
            }
            return (result, max(1, term.cols), max(1, term.rows), geom?.top ?? 0)
        }
    }

    /// Reads the currently visible screen rows as a single newline-joined string (for LaunchCache).
    func visibleScreenText() -> String {
        let dims = terminalDimensions
        guard dims.rows > 0 else { return "" }
        var lines: [String] = []
        lines.reserveCapacity(dims.rows)
        for r in 0..<dims.rows {
            if let rowData = visibleRowText(row: r) {
                lines.append(rowData.text.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression))
            }
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}
