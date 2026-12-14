import ClothoKit
import SwiftUI

/// Extracts contextual choice chips for `QuickReplySheet`.
/// - When `AgentInfo.pendingChoices` (`AskUserQuestion`, clothod 0.1.34) is non-empty, returns those exact options.
/// - Else when waiting and the message/summary clearly presents numbered choices (`1.`/`2.` or `1)`/`2)`),
///   returns compact `1`, `2`, `3`, `Enter`, `Esc` chips.
/// - Otherwise returns empty — never clutters freeform questions or finished turns with bogus `1/2/3` buttons.
/// - Always empty for an agent that `holdsPickerQuestion`: a key or a label would pick whichever line its
///   picker highlights, and the question and its options aren't shown here.
enum QuickReplyChoices {
    struct Chip: Identifiable, Equatable {
        let id: String
        let label: String
        let text: String?
        let keys: [String]
    }

    /// Standard quick follow-up prompt chips shown above the composer.
    static let promptChips: [String] = ["/compact", "Continue", "Run tests"]

    static func extract(from info: AgentInfo) -> [Chip] {
        guard !info.holdsPickerQuestion else { return [] }
        let structured = info.pendingChoices.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !structured.isEmpty {
            return structured.enumerated().map { index, label in
                Chip(id: "choice-\(index)", label: label, text: label, keys: ["enter"])
            }
        }
        guard info.state == .waiting else { return [] }
        let corpus = [info.message, info.summary].compactMap { $0 }.joined(separator: "\n")
        guard hasNumberedOptions(in: corpus) else { return [] }
        return [
            Chip(id: "num-1", label: "1", text: nil, keys: ["1"]),
            Chip(id: "num-2", label: "2", text: nil, keys: ["2"]),
            Chip(id: "num-3", label: "3", text: nil, keys: ["3"]),
            Chip(id: "key-enter", label: "Enter", text: nil, keys: ["enter"]),
            Chip(id: "key-esc", label: "Esc", text: nil, keys: ["escape"]),
        ]
    }

    static func hasNumberedOptions(in text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let hasOne = text.range(of: #"(?:^|\s)1[.)]\s+\S"#, options: .regularExpression) != nil
        let hasTwo = text.range(of: #"(?:^|\s)2[.)]\s+\S"#, options: .regularExpression) != nil
        return hasOne && hasTwo
    }
}

/// Auto-focused quick reply sheet for BOTH `waiting` AND `done` coding agents: shows contextual choice chips
/// ONLY when choices exist (`AskUserQuestion` or numbered options), quick prompt chips (`/compact`, `Continue`,
/// `Run tests`), and an auto-focused bottom composer.
struct QuickReplySheet: View {
    let row: AgentRow
    let connection: MachineConnection
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    /// Why the last send didn't go through; the sheet stays open with it.
    @State private var failure: String?
    @State private var sending = false
    @FocusState private var focused: Bool

    private var choices: [QuickReplyChoices.Chip] {
        QuickReplyChoices.extract(from: row.info)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        AgentRowView(row: row)
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))

                        if !choices.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Choices")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                FlowChips(chips: choices) { chip in
                                    send(text: chip.text, keys: chip.keys)
                                }
                                .disabled(sending)
                            }
                            .accessibilityIdentifier("quickReplyChoices")
                        }
                    }
                    .padding(16)
                }

                Divider()

                // Quick prompt chips + auto-focused bottom composer.
                VStack(alignment: .leading, spacing: 8) {
                    if let failure {
                        Label(failure, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14)
                            .accessibilityIdentifier("quickReplyNote")
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(QuickReplyChoices.promptChips, id: \.self) { chip in
                                Button(chip) {
                                    text = chip
                                    focused = true
                                }
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                                .foregroundStyle(.primary)
                                .accessibilityIdentifier("promptChip-\(chip)")
                            }
                        }
                        .padding(.horizontal, 14)
                    }

                    HStack(alignment: .bottom, spacing: 8) {
                        TextField("Message", text: $text, axis: .vertical)
                            .focused($focused)
                            .lineLimit(1...5)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                            .accessibilityIdentifier("quickReplyField")

                        Button {
                            send(text: text, keys: ["enter"])
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 32))
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Send")
                        .accessibilityIdentifier("quickReplySend")
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }
                .padding(.top, 10)
                .background(Color(.systemBackground))
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Reply to \(row.info.shortKindName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .onAppear {
                focused = true
                // Reinforce focus after sheet transition settles so iOS raises the keyboard reliably.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focused = true }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Sends once and closes only when the daemon took it. A refusal (an agent that began asking with its
    /// picker answers `question_pending`) keeps the sheet, and what was typed, with the reason shown.
    private func send(text: String?, keys: [String]) {
        guard !sending else { return }
        sending = true
        Task { @MainActor in
            let refused = await connection.sendReply(to: row.pane, text: text, keys: keys)
            sending = false
            if let refused {
                failure = refused.message
            } else {
                dismiss()
            }
        }
    }
}

/// Compact wrapping/scrolling row of choice buttons with >=44pt touch height.
private struct FlowChips: View {
    let chips: [QuickReplyChoices.Chip]
    let tap: (QuickReplyChoices.Chip) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(chips) { chip in
                    Button { tap(chip) } label: {
                        Text(DiffText.display(chip.label))
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("quickReplyChip-\(chip.id)")
                }
            }
        }
    }
}
