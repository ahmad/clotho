import AppIntents
import Foundation
import WidgetKit

/// Inline `Resolve` (`agent.ack`) intent for `NeedsYouWidget`.
/// Zero `UserDefaults` usage (strictly Keychain `PendingWidgetResolve` + `AgentsSummary`) so `ClothoWidget`
/// stays 100% "Data Not Collected" compliant. Never performs plaintext Lock Screen `Allow`.
struct ResolveAgentWidgetIntent: AppIntent {
    static var title: LocalizedStringResource = "Resolve Agent"
    static var description = IntentDescription("Marks an agent alert as resolved in Clotho.")
    static var openAppWhenRun: Bool = true
    static var isDiscoverable: Bool = false

    @Parameter(title: "Machine ID")
    var machineID: String

    @Parameter(title: "Pane ID")
    var paneID: Int

    init() {
        self.machineID = ""
        self.paneID = 0
    }

    init(machine: UUID, pane: UInt64) {
        self.machineID = machine.uuidString
        self.paneID = Int(pane)
    }

    func perform() async throws -> some IntentResult {
        guard let machine = UUID(uuidString: machineID), paneID >= 0 else { return .result() }
        let pane = UInt64(paneID)
        PendingWidgetResolve.enqueue(machine: machine, pane: pane)
        let updated = AgentsSummary.load().removing(machine: machine, pane: pane, now: Date().timeIntervalSince1970)
        if updated.save() {
            WidgetCenter.shared.reloadAllTimelines()
        }
        NotificationCenter.default.post(
            name: Notification.Name("clotho.pendingWidgetResolve"),
            object: nil
        )
        return .result()
    }
}
