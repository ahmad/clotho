import AppIntents
import ClothoKit
import Foundation

/// Action routed from Siri / Action Button `AppIntents` or `clotho://` URLs into `RootView`.
enum ClothoAppAction: Equatable, Sendable {
    case checkAgents
    case openPinnedAgent
    case openPane(machine: UUID, pane: UInt64)
    case resolveAgent(machine: UUID, pane: UInt64)
    case pair(PairingInvite)

    /// Parses `clotho://` deep links (`pane/<machine>/<pane>`, `resolve/<machine>/<pane>`, `pair?...`, `agents`, `pinned`).
    static func parse(url: URL) -> ClothoAppAction? {
        guard url.scheme?.lowercased() == "clotho" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        switch url.host?.lowercased() {
        case "pane":
            guard parts.count == 2, let machine = UUID(uuidString: parts[0]), let pane = UInt64(parts[1]) else { return nil }
            return .openPane(machine: machine, pane: pane)
        case "resolve":
            guard parts.count == 2, let machine = UUID(uuidString: parts[0]), let pane = UInt64(parts[1]) else { return nil }
            return .resolveAgent(machine: machine, pane: pane)
        case "pair":
            guard let invite = try? PairingInvite(url: url) else { return nil }
            return .pair(invite)
        case "agents", "home":
            return .checkAgents
        case "pinned":
            return .openPinnedAgent
        default:
            return nil
        }
    }
}

/// Main-actor inbox bridging `AppIntents` (Action Button / Siri) into `RootView` even if triggered at cold launch.
@MainActor
final class ClothoIntentRouter: ObservableObject {
    static let shared = ClothoIntentRouter()
    @Published private(set) var pending: ClothoAppAction?

    func dispatch(_ action: ClothoAppAction) {
        pending = action
    }

    func consume() -> ClothoAppAction? {
        defer { pending = nil }
        return pending
    }
}

/// Action Button & Siri shortcut: opens Clotho directly to the Agents Inbox ("Needs you").
struct CheckAgentsIntent: AppIntent {
    static var title: LocalizedStringResource = "Check Agents"
    static var description = IntentDescription("Opens Clotho directly to your Agents Inbox.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            ClothoIntentRouter.shared.dispatch(.checkAgents)
        }
        return .result()
    }
}

/// Action Button & Siri shortcut: opens the top pinned agent (or highest-priority agent needing you).
struct OpenPinnedAgentIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Pinned Agent"
    static var description = IntentDescription("Jumps straight to your top pinned agent, or the top agent needing you.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            ClothoIntentRouter.shared.dispatch(.openPinnedAgent)
        }
        return .result()
    }
}

/// Exposes Clotho's Action Button & Siri shortcuts natively in iOS Shortcuts.
struct ClothoShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CheckAgentsIntent(),
            phrases: [
                "Check agents in \(.applicationName)",
                "Show my agents in \(.applicationName)",
                "Who needs me in \(.applicationName)",
            ],
            shortTitle: "Check Agents",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: OpenPinnedAgentIntent(),
            phrases: [
                "Open pinned agent in \(.applicationName)",
                "Jump to pinned agent in \(.applicationName)",
            ],
            shortTitle: "Open Pinned Agent",
            systemImageName: "pin.fill"
        )
    }
}
