import ClothoKit
import UserNotifications
import WidgetKit

/// Decrypts an agent alert (docs/push.md) strictly once via ClothoKit's `PushEnvelope`, fills in its copy &
/// interruption level, reconciles stale delivered notifications & `AgentsSummary` from encrypted `ny`, and sets
/// `content.badge` to the total Tier-1 (`needsYou`) count across machines. If anything fails, iOS shows the
/// generic text the relay sent, which reveals nothing.
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var fallbackContent: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let center = UNUserNotificationCenter.current()

        lock.lock()
        self.contentHandler = contentHandler
        self.fallbackContent = request.content
        lock.unlock()

        // Single-decrypt invariant: open HPKE strictly once and reuse the decoded PushAlertPayload.
        let key = PushKey.privateKey(create: false)
        guard let decrypted = PushAlert.decryptWithPayload(request.content, key: key) else {
            finish(with: request.content)
            return
        }

        let content = decrypted.content
        let payload = decrypted.payload
        let target = decrypted.target

        // Update Keychain AgentsSummary (and reconcile stale panes from `ny` when present).
        let now = Date().timeIntervalSince1970
        let arrivingAgent: AgentsSummary.Agent?
        if ["waiting", "done", "error"].contains(payload.state) {
            let rawHeadline = content.body.trimmingCharacters(in: .whitespacesAndNewlines)
            let headline = rawHeadline.isEmpty ? nil : String(DiffText.display(rawHeadline).prefix(120))
            arrivingAgent = AgentsSummary.Agent(
                machine: target.machine,
                machineName: target.name,
                pane: payload.pane,
                workspace: payload.workspace,
                kind: payload.kind,
                state: payload.state,
                since: payload.timestamp > 0 ? payload.timestamp : now,
                needsUser: payload.needsUser,
                headline: headline,
                tabTitle: payload.tab,
                changes: payload.gitChanges
            )
        } else {
            arrivingAgent = nil
        }

        let updatedSummary = AgentsSummary.load().reconciling(
            machine: target.machine,
            needsYouPanes: payload.needsYouPanes,
            adding: arrivingAgent,
            now: now
        )
        if updatedSummary.save() {
            WidgetCenter.shared.reloadAllTimelines()
        }

        // Badge shows total Tier-1 (`needsYou`) count across machines (never plain Done).
        content.badge = NSNumber(value: updatedSummary.totalBadgeCount)

        // Store decrypted content as fallback in case the extension nears its time limit during async work.
        lock.lock()
        self.fallbackContent = content
        lock.unlock()

        let dynamicCategory = AlertActions.dynamicQuestionCategory(for: payload)

        // Register static + bounded dynamic pool categories without wiping active pool slots (zero UserDefaults).
        center.getNotificationCategories { [weak self] existing in
            let merged = AlertActions.mergedCategories(existing: existing, adding: dynamicCategory)
            center.setNotificationCategories(merged)

            // Piggyback reconciliation: remove stale delivered notifications for this machine not in `ny`.
            guard let ny = payload.needsYouPanes else {
                self?.finish(with: content)
                return
            }
            let keep = Set(ny)
            center.getDeliveredNotifications { [weak self] delivered in
                let items = delivered.map { ($0.request.identifier, $0.request.content.userInfo) }
                let stale = DeliveredAlertMatcher.staleIdentifiers(
                    delivered: items,
                    machine: target.machine,
                    keepPanes: keep,
                    exceptPane: payload.pane,
                    tier1Only: true
                )
                if !stale.isEmpty {
                    center.removeDeliveredNotifications(withIdentifiers: stale)
                }
                self?.finish(with: content)
            }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        lock.lock()
        let content = fallbackContent
        lock.unlock()
        if let content { finish(with: content) }
    }

    private func finish(with content: UNNotificationContent) {
        lock.lock()
        let handler = contentHandler
        contentHandler = nil
        lock.unlock()
        handler?(content)
    }
}
