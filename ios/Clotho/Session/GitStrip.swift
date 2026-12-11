import ClothoKit
import SwiftUI
import UIKit

/// A pane in a git work tree (clothod's `git`, 0.1.23) gets a thin strip at the bottom of the terminal:
/// "repo · branch · worktree", compact diff count (`ChangeCountText.strip(git.changes)`), optional subtle page
/// dots for multi-Tab Workspaces, and its pull request, "PR #42 open". Supports one-handed horizontal swipe to
/// switch Tabs. Never in workspace or tab names (the user's rule, 2026-10-29).
struct GitStrip: View {
    let git: PaneGit
    var tabCount: Int = 1
    var tabIndex: Int = 0
    var onSwipeTab: ((Int) -> Void)? = nil
    var onTapChanges: (() -> Void)? = nil
    @Environment(\.openURL) private var openURL

    static let height: CGFloat = 24

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption2.weight(.medium)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(DiffText.display(git.summary))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("gitSummary")
                if let changes = ChangeCountText.strip(git.changes) {
                    Text("· \(changes)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(0.5)
                        .accessibilityLabel(ChangeCountText.spoken(git.changes) ?? changes)
                        .accessibilityIdentifier("gitChanges")
                }
                Spacer(minLength: 6)
            }
            .contentShape(Rectangle())
            .onTapGesture { onTapChanges?() }
            .accessibilityElement(children: .contain)
            .accessibilityAction { onTapChanges?() }
            .accessibilityHint(onTapChanges != nil ? "Opens git changes and diff" : "")
            if tabCount > 1 {
                TabPageDots(count: tabCount, current: tabIndex)
            }
            if let pr = git.pr {
                let url = Self.url(of: pr)
                Button { url.map { openURL($0) } } label: { Self.label(of: pr) }
                    .buttonStyle(.plain)
                    .disabled(url == nil)
                    .layoutPriority(1)
                    .accessibilityLabel(["Pull request \(pr.number)", Self.describe(pr.state).word, pr.title]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
                    .accessibilityIdentifier("gitPullRequest")
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 24).onEnded { value in
            guard let onSwipeTab, abs(value.translation.width) > abs(value.translation.height) else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            onSwipeTab(value.translation.width < 0 ? 1 : -1)
        })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gitStrip")
    }

    /// "PR #42" in the accent colour, then the state in GitHub's.
    static func label(of pr: PaneGit.PullRequest) -> Text {
        let (word, color) = describe(pr.state)
        let number = Text("PR #\(pr.number)").fontWeight(.medium).foregroundColor(.accentColor)
        return word.isEmpty ? number : number + Text("  \(word)").foregroundColor(color)
    }

    /// The state's word and colour, as GitHub shows them.
    static func describe(_ state: PaneGit.PullRequest.State?) -> (word: String, color: Color) {
        switch state {
        case .open: return ("open", .green)
        case .draft: return ("draft", .secondary)
        case .merged: return ("merged", .purple)
        case .closed: return ("closed", .red)
        case nil: return ("", .secondary)
        }
    }

    /// Only GitHub pages open (the daemon only sends those).
    static func url(of pr: PaneGit.PullRequest) -> URL? {
        guard let text = pr.url, let url = URL(string: text), url.scheme == "https", url.host == "github.com" else { return nil }
        return url
    }
}

/// Subtle page indicator dots for multi-Tab Workspaces.
struct TabPageDots: View {
    let count: Int
    let current: Int
    private static let maxDots = 7

    var body: some View {
        let visible = min(count, Self.maxDots)
        let activeDot: Int = {
            if count <= Self.maxDots { return min(max(0, current), visible - 1) }
            let ratio = Double(current) / Double(max(1, count - 1))
            return Int((ratio * Double(visible - 1)).rounded())
        }()
        HStack(spacing: 4) {
            ForEach(0..<visible, id: \.self) { idx in
                Circle()
                    .fill(idx == activeDot ? Color.selection : Color.secondary.opacity(0.35))
                    .frame(width: idx == activeDot ? 6 : 5, height: idx == activeDot ? 6 : 5)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tab \(current + 1) of \(count)")
        .accessibilityIdentifier("tabPageDots")
    }
}

/// Slim one-handed swipeable tab bar shown at the bottom of a multi-Tab Workspace when outside a git repository.
struct TabPagerStrip: View {
    let tabCount: Int
    let tabIndex: Int
    let onSwipeTab: (Int) -> Void

    var body: some View {
        HStack {
            Spacer()
            TabPageDots(count: tabCount, current: tabIndex)
            Spacer()
        }
        .frame(height: 22)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 24).onEnded { value in
            guard abs(value.translation.width) > abs(value.translation.height) else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            onSwipeTab(value.translation.width < 0 ? 1 : -1)
        })
        .accessibilityIdentifier("tabPagerStrip")
    }
}
