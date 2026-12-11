import ClothoKit
import SwiftUI
import UIKit

/// Sticky bottom prompt composer used in `PaneBriefingView`: contextual `AskUserQuestion` choices (when
/// present), quick follow-up chips (`/compact`, `Continue`, `Run tests`), photo attachment (`PhotosPicker`
/// -> `ImagePaste`), expandable text field (with native iOS keyboard dictation), and send button.
struct PromptComposerBar: View {
    let paneID: PaneID
    let agent: AgentInfo?
    @ObservedObject var connection: MachineConnection
    var onPastePhoto: (() -> Void)? = nil
    var onResolve: (() -> Void)? = nil

    @State private var text = ""
    @FocusState private var focused: Bool

    private var choices: [QuickReplyChoices.Chip] {
        guard let agent else { return [] }
        return QuickReplyChoices.extract(from: agent)
    }

    private var canSend: Bool {
        connection.canReply && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !choices.isEmpty && connection.canReply {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(choices) { chip in
                            Button(DiffText.display(chip.label)) {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                connection.reply(to: paneID, text: chip.text, keys: chip.keys)
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                            .accessibilityIdentifier("briefingChoice-\(chip.id)")
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }

            // Quick prompt chips + optional Resolve pill when agent attention is up
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let onResolve, agent?.needsAttention == true {
                        Button(action: onResolve) {
                            Label("Resolve", systemImage: "checkmark")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .background(Color.green.opacity(0.16), in: Capsule())
                                .foregroundStyle(.green)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("briefingResolve")
                    }
                    ForEach(QuickReplyChoices.promptChips, id: \.self) { chip in
                        Button(chip) {
                            text = chip
                            focused = true
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 11)
                        .frame(minHeight: 34)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("briefingChip-\(chip)")
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                if let onPastePhoto {
                    Button(action: onPastePhoto) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 40, minHeight: 40)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Attach photo")
                    .accessibilityIdentifier("briefingAttachPhoto")
                }

                TextField(
                    connection.canReply ? "Message \(agent?.shortKindName ?? "agent")…" : "Update clothod to reply",
                    text: $text,
                    axis: .vertical
                )
                .focused($focused)
                .disabled(!connection.canReply)
                .lineLimit(1...5)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                .accessibilityIdentifier("briefingComposerField")

                Button {
                    sendCurrentText()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                        .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(!canSend)
                .accessibilityLabel("Send message")
                .accessibilityIdentifier("briefingComposerSend")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .padding(.top, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("promptComposerBar")
    }

    private func sendCurrentText() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, connection.canReply else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connection.reply(to: paneID, text: trimmed, keys: ["enter"])
        text = ""
        focused = false
    }
}
