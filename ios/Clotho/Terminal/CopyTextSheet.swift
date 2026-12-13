import ClothoKit
import SwiftTerm
import SwiftUI
import UIKit

/// Pure helpers for extracting scrollback + visible screen lines from SwiftTerm and deduplicating
/// extracted fenced code blocks across Last Reply, Last Output, and Screen.
enum TerminalBufferExtractor {
    static let defaultMaxLines = 2000

    /// Extracts scrollback + visible screen lines from `terminal`, capped to the last `maxLines` lines
    /// and trimmed of trailing blank rows.
    static func readAllText(from terminal: Terminal?, maxLines: Int = defaultMaxLines) -> String {
        guard let terminal else { return "" }
        let lines: [String] = terminal.terminalLock.withLock {
            let first = terminal.buffer.totalLinesTrimmed
            var low = first
            var high = first + max(1, terminal.rows)
            while terminal.getScrollInvariantLine(row: high) != nil {
                low = high
                high = first + (high - first) * 2
            }
            while high - low > 1 {
                let mid = (low + high) / 2
                if terminal.getScrollInvariantLine(row: mid) != nil { low = mid } else { high = mid }
            }
            let total = terminal.getScrollInvariantLine(row: low) == nil ? 0 : (low - first + 1)
            guard total > 0 else { return [] }
            let startOffset = max(0, total - max(1, maxLines))
            var out: [String] = []
            out.reserveCapacity(total - startOffset)
            for idx in startOffset..<total {
                if let bufLine = terminal.getScrollInvariantLine(row: first + idx) {
                    out.append(bufLine.translateToString(trimRight: true))
                } else {
                    out.append("")
                }
            }
            return out
        }
        return trimTrailingEmptyLines(lines).joined(separator: "\n")
    }

    static func trimTrailingEmptyLines(_ lines: [String]) -> [String] {
        var end = lines.count
        while end > 0 && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            end -= 1
        }
        return Array(lines.prefix(end))
    }
}

/// Deduplicated fenced code block extraction across Last Reply, Last Output, and Screen.
enum CopyTextCodeBlocks {
    struct BlockItem: Identifiable, Equatable, Sendable {
        let id: String
        let source: String
        let language: String?
        let code: String
    }

    static func extract(lastReply: String?, lastOutput: String?, screen: String) -> [BlockItem] {
        var seen = Set<String>()
        var result: [BlockItem] = []

        func collect(from text: String?, source: String) {
            guard let text, !text.isEmpty else { return }
            for (idx, block) in TerminalCopy.extractCodeBlocks(from: text).enumerated() {
                let key = block.code.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                result.append(BlockItem(
                    id: "\(source)-\(idx)-\(result.count)",
                    source: source,
                    language: block.language,
                    code: block.code
                ))
            }
        }

        collect(from: lastReply, source: "Last Reply")
        collect(from: lastOutput, source: "Last Output")
        collect(from: screen, source: "Screen")
        return result
    }
}

/// Native non-editable selectable `UITextView` wrapper with zero scroll/gesture fighting against SwiftTerm.
/// Disables automatic data detectors so untrusted terminal text never turns into arbitrary clickable links.
struct SelectableTextView: UIViewRepresentable {
    let text: String
    var accessibilityID: String = "selectableTextView"

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.dataDetectorTypes = []
        view.backgroundColor = .secondarySystemGroupedBackground
        view.textColor = .label
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textContainerInset = UIEdgeInsets(top: 14, left: 12, bottom: 20, right: 12)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.accessibilityIdentifier = accessibilityID
        view.text = text
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.accessibilityIdentifier != accessibilityID {
            uiView.accessibilityIdentifier = accessibilityID
        }
        // Only assign when text actually changed so active native selection handles are never wiped.
        if uiView.text != text {
            uiView.text = text
        }
    }
}

/// 1-Tap Select / Copy Text Sheet reachable from both the pane toolbar and `KeyBar`:
/// provides native `UITextView` selection across 4 tabs (**Screen**, **Last Reply**, **Last Output**,
/// **Code Blocks**) powered by `ClothoKit.TerminalCopy`.
struct CopyTextSheet: View {
    enum Tab: String, CaseIterable, Identifiable {
        case screen = "Screen"
        case lastReply = "Last Reply"
        case lastOutput = "Last Output"
        case codeBlocks = "Code Blocks"
        var id: String { rawValue }
    }

    @ObservedObject var connection: MachineConnection
    let paneID: PaneID
    let initialScreenText: String
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: Tab = .screen
    @State private var cleanTUI = false
    @State private var rawScreenText: String
    @State private var rawLastReply: String?
    /// Whether `rawLastReply` is copied as typed (see `lastReply(turns:agent:)`).
    @State private var lastReplyIsPlain = false
    @State private var loadingReply = false
    @State private var rawLastOutput: String?
    @State private var lastOutputCommand: String?
    @State private var loadingOutput = false
    @State private var copiedBlockID: String?
    @State private var toast: String?

    init(connection: MachineConnection, paneID: PaneID, initialScreenText: String) {
        self.connection = connection
        self.paneID = paneID
        self.initialScreenText = initialScreenText
        _rawScreenText = State(initialValue: initialScreenText)
    }

    private var store: ModelStore { connection.store }
    private var pane: Pane? { store.state.pane(paneID) }

    private var cleanedScreen: String {
        TerminalCopy.smartClean(rawScreenText, stripBoxGutters: cleanTUI)
    }

    private var cleanedLastReply: String {
        guard let rawLastReply, !rawLastReply.isEmpty else { return "" }
        return Self.cleanLastReply(rawLastReply, plain: lastReplyIsPlain)
    }

    /// The Last Reply and whether it is copied as typed. From `agent.turns`, the newest finished turn with a
    /// reply (its full reply, or its summary when that is empty): it comes from the agent's hooks, so it is
    /// plain only for an osc-sourced agent. Else the turn in progress, whose summary the daemon fills with the
    /// agent's current summary, or with no turns the agent's own message or summary: those are plain when the
    /// daemon flags them (`plain_text` covers exactly the agent's message and summary) or the agent is osc-sourced.
    static func lastReply(turns: AgentTurnsResult?, agent: AgentInfo?) -> (text: String?, plain: Bool) {
        func text(_ turn: AgentTurn?) -> String? {
            [turn?.fullReply, turn?.summary].compactMap { $0 }.first { !$0.isEmpty }
        }
        if let reply = turns?.turns.reversed().lazy.compactMap(text).first { return (reply, agent?.isOscSourced == true) }
        let current = agent?.drawsPlainText == true
        if let now = text(turns?.active) { return (now, current) }
        return (agent?.message ?? agent?.summary, current)
    }

    /// The reply as it is shown and copied: as typed (control characters made safe, line by line) when plain,
    /// else cleaned as terminal text.
    static func cleanLastReply(_ raw: String, plain: Bool) -> String {
        guard plain else { return TerminalCopy.smartClean(raw) }
        return raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { DiffText.display(String($0)) }
            .joined(separator: "\n")
    }

    private var cleanedLastOutput: String {
        guard let rawLastOutput, !rawLastOutput.isEmpty else { return "" }
        return TerminalCopy.smartClean(rawLastOutput)
    }

    private var codeBlocks: [CopyTextCodeBlocks.BlockItem] {
        CopyTextCodeBlocks.extract(lastReply: rawLastReply, lastOutput: rawLastOutput, screen: rawScreenText)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Copy Source", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
                .overlay(alignment: .bottom) { Divider() }
                .accessibilityIdentifier("copyTextTabPicker")

                tabBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.accentColor, in: Capsule())
                        .padding(.bottom, 20)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .accessibilityIdentifier("copyTextToast")
                }
            }
            .navigationTitle("Copy Text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("copyTextDone")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("copyTextSheet")
            .task {
                await loadRemoteSources()
            }
        }
        .presentationDetents([.large, .medium])
    }

    @ViewBuilder
    private var tabBody: some View {
        switch selectedTab {
        case .screen:
            screenTab
        case .lastReply:
            lastReplyTab
        case .lastOutput:
            lastOutputTab
        case .codeBlocks:
            codeBlocksTab
        }
    }

    private var screenTab: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Toggle("Clean TUI", isOn: $cleanTUI)
                    .toggleStyle(.switch)
                    .fixedSize()
                    .font(.subheadline)
                    .accessibilityIdentifier("cleanTUIToggle")
                Spacer()
                Button {
                    copy(cleanedScreen, label: "Copied screen")
                } label: {
                    Label("Copy All", systemImage: "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(cleanedScreen.isEmpty)
                .accessibilityIdentifier("copyAllScreenButton")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemGroupedBackground))
            .overlay(alignment: .bottom) { Divider() }

            if cleanedScreen.isEmpty {
                ContentUnavailableView("No Screen Text", systemImage: "text.alignleft",
                                       description: Text("Terminal output will appear here once the pane has text."))
            } else {
                SelectableTextView(text: cleanedScreen, accessibilityID: "copyTextScreenView")
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(10)
            }
        }
    }

    private var lastReplyTab: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agent's latest response")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copy(cleanedLastReply, label: "Copied last reply")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(cleanedLastReply.isEmpty)
                .accessibilityIdentifier("copyLastReplyButton")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemGroupedBackground))
            .overlay(alignment: .bottom) { Divider() }

            if loadingReply && cleanedLastReply.isEmpty {
                ProgressView("Loading last reply…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if cleanedLastReply.isEmpty {
                ContentUnavailableView("No Agent Reply", systemImage: "text.bubble",
                                       description: Text("No agent reply has been recorded for this pane yet."))
            } else {
                SelectableTextView(text: cleanedLastReply, accessibilityID: "copyTextReplyView")
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(10)
            }
        }
    }

    private var lastOutputTab: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let cmd = lastOutputCommand, !cmd.isEmpty {
                    Text(DiffText.display(cmd))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("Last shell command output")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    copy(cleanedLastOutput, label: "Copied last output")
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(cleanedLastOutput.isEmpty)
                .accessibilityIdentifier("copyLastOutputButton")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemGroupedBackground))
            .overlay(alignment: .bottom) { Divider() }

            if loadingOutput && cleanedLastOutput.isEmpty {
                ProgressView("Loading command output…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if cleanedLastOutput.isEmpty {
                ContentUnavailableView(
                    "No Command Output",
                    systemImage: "terminal",
                    description: Text(store.features.contains(.paneCommands)
                                      ? "Run a shell command with OSC 133 integration to copy its output here."
                                      : "Update clothod on \(connection.machine.displayName) to copy command output.")
                )
            } else {
                SelectableTextView(text: cleanedLastOutput, accessibilityID: "copyTextOutputView")
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(10)
            }
        }
    }

    private var codeBlocksTab: some View {
        Group {
            if codeBlocks.isEmpty {
                ContentUnavailableView("No Code Blocks", systemImage: "chevron.left.forwardslash.chevron.right",
                                       description: Text("Fenced code blocks from the last reply, command output, or screen will appear here."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(codeBlocks.enumerated()), id: \.element.id) { idx, block in
                            codeBlockCard(block, index: idx)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func codeBlockCard(_ block: CopyTextCodeBlocks.BlockItem, index: Int) -> some View {
        let copied = copiedBlockID == block.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(DiffText.display(block.language ?? "code"))
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                Text(block.source)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copy(block.code, label: block.language.map { "Copied \(DiffText.display($0)) block" } ?? "Copied code block")
                    copiedBlockID = block.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copiedBlockID == block.id { copiedBlockID = nil }
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(copied ? .green : Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("copyCodeBlock-\(index)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemFill).opacity(0.65))

            ScrollView(.horizontal, showsIndicators: true) {
                Text(sanitizeMultiline(block.code))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }

    private func sanitizeMultiline(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { DiffText.display(String($0)) }
            .joined(separator: "\n")
    }

    private func loadRemoteSources() async {
        guard store.isConnected, !store.isSaved else {
            if rawLastReply == nil {
                (rawLastReply, lastReplyIsPlain) = Self.lastReply(turns: nil, agent: pane?.agent)
            }
            return
        }

        // If local SwiftTerm buffer was empty (e.g. opened from Briefing mode), fetch visible screen via pane.text.
        if rawScreenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let text = try? await store.backend.paneText(paneID) {
            rawScreenText = TerminalBufferExtractor.trimTrailingEmptyLines(text.lines).joined(separator: "\n")
        }

        // Last Reply (`agent.turns` with fallback to `pane.agent.message`/`summary`).
        loadingReply = true
        var fetched: AgentTurnsResult?
        if store.features.contains(.agentTurns) { fetched = try? await store.agentTurns(paneID, limit: 10) }
        (rawLastReply, lastReplyIsPlain) = Self.lastReply(turns: fetched, agent: pane?.agent)
        loadingReply = false

        // Last Output (`pane.command_output`).
        if store.features.contains(.paneCommands) {
            loadingOutput = true
            if let out = try? await store.paneCommandOutput(paneID, index: nil) {
                rawLastOutput = out.output
                lastOutputCommand = out.command
            }
            loadingOutput = false
        }
    }

    private func copy(_ text: String, label: String) {
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        UIAccessibility.post(notification: .announcement, argument: label)
        withAnimation(.easeInOut(duration: 0.15)) { toast = label }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if toast == label { toast = nil }
            }
        }
    }
}
