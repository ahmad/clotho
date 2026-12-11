import AppIntents
import ClothoKit
import SwiftUI
import WidgetKit
// Compiled into the tests too, to render the widget's sizes (where AgentsSummary comes from the app).
#if WIDGET_PREVIEW_TEST
@testable import Clotho
#endif

/// One entry of the "Needs you" widget's timeline.
struct NeedsYouEntry: TimelineEntry {
    var date: Date
    var summary: AgentsSummary
}

/// The widget's content for every supported size: Lock Screen (`accessoryInline`, `accessoryCircular`,
/// `accessoryRectangular`) and Home Screen (`systemSmall`, `systemMedium`, `systemLarge` fleet board).
/// Displays `.privacySensitive()` 1-line headlines and inline `Resolve` (`agent.ack`) buttons without ever
/// exposing plaintext `Allow` actions on the Lock Screen or touching `UserDefaults`.
struct NeedsYouView: View {
    var entry: NeedsYouEntry
    var family: WidgetFamily

    private var agents: [AgentsSummary.Agent] { entry.summary.agents }
    /// Every number counts only the agents that need the user; plain Done agents list after them.
    private var count: Int { entry.summary.needingYou }

    var body: some View {
        switch family {
        case .accessoryInline:
            if let first = agents.first {
                Text(Self.inlineTicker(first, totalNeeding: count))
                    .privacySensitive()
                    .widgetURL(Self.url(first))
            } else {
                Text("No agents need you")
                    .widgetURL(URL(string: "clotho://agents"))
            }

        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Text("\(count)").font(.title2.weight(.semibold))
                    Image(systemName: "hand.raised").font(.caption2)
                }
            }
            .widgetURL(URL(string: "clotho://agents"))

        case .accessoryRectangular:
            if let first = agents.first {
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.heading(count)).font(.headline)
                    if let headline = Self.safeHeadline(first) {
                        Text("\(AgentInfo.shortName(ofKind: first.kind)): \(headline)")
                            .font(.caption)
                            .lineLimit(1)
                            .privacySensitive()
                    } else {
                        Text(Self.what(first)).font(.caption).lineLimit(1)
                    }
                    Text(Self.where(first, at: entry.date)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                .widgetURL(Self.url(first))
            } else {
                Text("No agents need you").font(.caption)
            }

        case .systemLarge:
            fleetBoard

        default:
            compactBoard
        }
    }

    private var compactBoard: some View {
        let showResolve = family == .systemMedium
        let maxRows = family == .systemSmall ? 2 : 3
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Needs you").font(.headline)
                Spacer()
                Text("\(count)").font(.headline.monospacedDigit()).foregroundStyle(count == 0 ? .secondary : Color.orange)
            }
            if agents.isEmpty {
                Spacer()
                Text("No agents need you.").font(.callout).foregroundStyle(.secondary)
                Spacer()
            } else {
                ForEach(agents.prefix(maxRows)) { agent in
                    HStack(alignment: .center, spacing: 6) {
                        Link(destination: Self.url(agent)) {
                            // Plain text colours: a Link would otherwise take the tint.
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Image(systemName: Self.symbol(agent)).font(.caption).foregroundStyle(.secondary)
                                    .frame(width: 16).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(Self.what(agent)).font(.caption.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                                        if showResolve, let changes = agent.changes, !changes.isEmpty {
                                            Text(DiffText.display(changes))
                                                .font(.system(size: 10).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    if let headline = Self.safeHeadline(agent) {
                                        Text(headline)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .privacySensitive()
                                    } else {
                                        Text(Self.where(agent, at: entry.date))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .tint(Color.primary)

                        if showResolve {
                            Button(intent: ResolveAgentWidgetIntent(machine: agent.machine, pane: agent.pane)) {
                                Image(systemName: "checkmark.circle")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Resolve \(Self.what(agent))")
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .widgetURL(URL(string: "clotho://agents"))
    }

    private var fleetBoard: some View {
        let doneCount = max(0, agents.count - count)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Agent Fleet").font(.headline)
                    Text(doneCount > 0 ? "\(count) needing you · \(doneCount) done" : Self.heading(count))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(count)")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(count == 0 ? .secondary : Color.orange)
            }

            Divider()

            if agents.isEmpty {
                Spacer()
                VStack(alignment: .leading, spacing: 4) {
                    Text("All agents clear").font(.callout.weight(.medium))
                    Text("Permission requests, questions, and finished turns appear here across every machine.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                ForEach(agents.prefix(6)) { agent in
                    HStack(alignment: .center, spacing: 8) {
                        Link(destination: Self.url(agent)) {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: Self.symbol(agent))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(agent.needsYou ? Color.orange : Color.green)
                                    .frame(width: 16, height: 18)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(Self.fleetTitle(agent))
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer(minLength: 2)
                                        if let changes = agent.changes, !changes.isEmpty {
                                            Text(DiffText.display(changes))
                                                .font(.system(size: 10).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    if let headline = Self.safeHeadline(agent) {
                                        Text(headline)
                                            .font(.caption2)
                                            .foregroundStyle(.primary.opacity(0.85))
                                            .lineLimit(1)
                                            .privacySensitive()
                                    }
                                    Text(Self.where(agent, at: entry.date))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .tint(Color.primary)

                        Button(intent: ResolveAgentWidgetIntent(machine: agent.machine, pane: agent.pane)) {
                            Image(systemName: "checkmark.circle")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Resolve \(Self.what(agent))")
                    }
                    if agent.id != agents.prefix(6).last?.id {
                        Divider()
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .widgetURL(URL(string: "clotho://agents"))
    }

    /// Lock Screen inline ticker: `"✋ Claude: cargo test --release"` (with extra count when 2+ need you).
    static func inlineTicker(_ agent: AgentsSummary.Agent, totalNeeding: Int) -> String {
        let short = AgentInfo.shortName(ofKind: agent.kind)
        let prefix = agent.needsYou ? "✋" : "✓"
        if let headline = safeHeadline(agent) {
            let clipped = String(headline.prefix(28))
            let suffix = totalNeeding > 1 ? " (+\(totalNeeding - 1))" : ""
            return "\(prefix) \(short): \(clipped)\(suffix)"
        }
        let base = "\(prefix) \(what(agent))"
        return totalNeeding > 1 ? "\(base) (+\(totalNeeding - 1))" : base
    }

    static func fleetTitle(_ agent: AgentsSummary.Agent) -> String {
        if let tab = agent.tabTitle, !tab.isEmpty {
            return "\(AgentInfo.shortName(ofKind: agent.kind)) · \(DiffText.display(tab))"
        }
        return what(agent)
    }

    static func safeHeadline(_ agent: AgentsSummary.Agent) -> String? {
        guard let raw = agent.headline?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return DiffText.display(raw)
    }

    /// "Platform · devbox · 2m": where it is and how long it has waited.
    static func `where`(_ agent: AgentsSummary.Agent, at date: Date) -> String {
        [agent.workspace, agent.machineName, age(agent, at: date)].compactMap { $0 }.joined(separator: " · ")
    }

    /// "1 needs you", "3 need you"; "No agents need you" when only plain Done agents are listed.
    static func heading(_ count: Int) -> String {
        count == 0 ? "No agents need you" : "\(count) need\(count == 1 ? "s" : "") you"
    }

    /// "Claude needs you", "Claude is done"; without `needsUser` (an older daemon, app or extension) by the
    /// state: "Claude is waiting", "Claude finished", "Claude hit an error". ClothoKit's wording.
    static func what(_ agent: AgentsSummary.Agent) -> String {
        let state = AgentInfo.State(rawValue: agent.state) ?? .unknown
        return "\(AgentInfo.shortName(ofKind: agent.kind)) \(state.alertVerb(needsUser: agent.needsUser))"
    }

    /// The kind's SF Symbol, from ClothoKit's table: a fixed name per known kind and the generic one for
    /// every other, never a name made from the kind's text.
    static func symbol(_ agent: AgentsSummary.Agent) -> String { AgentKind.of(agent.kind).symbolName }

    /// "now", "4m", "2h", "earlier" (older than 12 hours).
    static func age(_ agent: AgentsSummary.Agent, at date: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince1970 - agent.since))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(seconds / 60)m"
        case ..<43200: return "\(seconds / 3600)h"
        default: return "earlier"
        }
    }

    static func url(_ agent: AgentsSummary.Agent) -> URL {
        URL(string: "clotho://pane/\(agent.machine.uuidString)/\(agent.pane)")!
    }
}
