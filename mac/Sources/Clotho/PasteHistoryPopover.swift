import AppKit
import ClothoKit

// Paste History Popover (`⇧⌘V`):
// Displays the recent 20 in-memory pastes from `PasteHistoryBuffer` with sanitized previews,
// byte/line metadata, keyboard navigation (↑/↓, Return = Paste inline, ⌥Return = Paste as File, Esc = close),
// and 1-click inline or as-file re-paste buttons.

@MainActor
final class PasteHistoryPopoverController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private(set) var items: [PasteHistoryItem]
    private var filtered: [PasteHistoryItem]
    let searchField = NSSearchField()
    let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "No recent pastes in this session.")

    var onPasteInline: ((PasteHistoryItem) -> Void)?
    var onPasteAsFile: ((PasteHistoryItem) -> Void)?
    var onClose: (() -> Void)?

    init(items: [PasteHistoryItem]) {
        self.items = items
        self.filtered = items
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 340))
        root.wantsLayer = true

        let title = NSTextField(labelWithString: "Paste History")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor

        let hint = NSTextField(labelWithString: "↩ inline · ⌥↩ as file")
        hint.font = .systemFont(ofSize: 10.5)
        hint.textColor = .secondaryLabelColor

        let header = NSStackView(views: [title, NSView(), hint])
        header.orientation = .horizontal
        header.alignment = .centerY

        searchField.placeholderString = "Filter recent pastes…"
        searchField.controlSize = .small
        searchField.delegate = self

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("paste"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 46
        tableView.selectionHighlightStyle = .regular
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(doubleClickedRow)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center

        for v in [header, searchField, scrollView, emptyLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            searchField.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
        ])

        self.view = root
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
        if !filtered.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    func update(items: [PasteHistoryItem]) {
        self.items = items
        applyFilter()
    }

    private func applyFilter() {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            filtered = items
        } else {
            filtered = items.filter { $0.text.lowercased().contains(q) || $0.preview.lowercased().contains(q) }
        }
        refresh()
    }

    private func refresh() {
        emptyLabel.isHidden = !filtered.isEmpty
        scrollView.isHidden = filtered.isEmpty
        tableView.reloadData()
        if !filtered.isEmpty, tableView.selectedRow < 0 {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    func selectedItem() -> PasteHistoryItem? {
        let row = tableView.selectedRow
        guard filtered.indices.contains(row) else { return filtered.first }
        return filtered[row]
    }

    @objc private func doubleClickedRow() {
        guard let item = selectedItem() else { return }
        onPasteInline?(item)
        onClose?()
    }

    func controlTextDidChange(_ obj: Notification) {
        applyFilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.moveDown(_:)) {
            guard !filtered.isEmpty else { return true }
            let next = min(filtered.count - 1, max(0, tableView.selectedRow + 1))
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return true
        }
        if selector == #selector(NSResponder.moveUp(_:)) {
            guard !filtered.isEmpty else { return true }
            let prev = max(0, tableView.selectedRow - 1)
            tableView.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            tableView.scrollRowToVisible(prev)
            return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            guard let item = selectedItem() else { return true }
            let optionHeld = NSApp.currentEvent?.modifierFlags.contains(.option) == true
            if optionHeld {
                onPasteAsFile?(item)
            } else {
                onPasteInline?(item)
            }
            onClose?()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            onClose?()
            return true
        }
        return false
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filtered.indices.contains(row) else { return nil }
        let item = filtered[row]

        let cell = NSView()
        let previewLabel = NSTextField(labelWithString: item.preview)
        previewLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        previewLabel.textColor = .labelColor
        previewLabel.lineBreakMode = .byTruncatingTail

        let sizeText = Self.formatBytes(item.byteCount)
        let linesText = item.lineCount == 1 ? "1 line" : "\(item.lineCount) lines"
        let metaLabel = NSTextField(labelWithString: "\(sizeText) · \(linesText)")
        metaLabel.font = .systemFont(ofSize: 10)
        metaLabel.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [previewLabel, metaLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let pasteBtn = NSButton(title: "Paste", target: nil, action: nil)
        pasteBtn.bezelStyle = .rounded
        pasteBtn.controlSize = .mini
        pasteBtn.onClick { [weak self] in
            self?.onPasteInline?(item)
            self?.onClose?()
        }

        let fileBtn = NSButton(title: "File", target: nil, action: nil)
        fileBtn.bezelStyle = .rounded
        fileBtn.controlSize = .mini
        fileBtn.toolTip = "Paste as File (⌥↩)"
        fileBtn.onClick { [weak self] in
            self?.onPasteAsFile?(item)
            self?.onClose?()
        }

        let rowStack = NSStackView(views: [textStack, NSView(), pasteBtn, fileBtn])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 6
        rowStack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: cell.topAnchor),
            rowStack.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
            rowStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            rowStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
        ])
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pasteBtn.setContentHuggingPriority(.required, for: .horizontal)
        fileBtn.setContentHuggingPriority(.required, for: .horizontal)
        return cell
    }

    static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }
}
