import ClothoKit
import UIKit
import UserNotifications
import WidgetKit

/// Carries out a notification action (Allow, Deny, Deny with Reason…, Reply, Resolve, Snooze 15m, Mute) on its
/// machine. iOS wakes the app in the background for it and gives it a short time: connect over SSH, send the
/// answer, clear the delivered alert & update badge/widget immediately, and close again. If the machine can't
/// be reached in time, a notification says so, so an answer never fails silently.
@MainActor
enum AlertActionRunner {
    /// How long to wait for the machine before giving up (iOS allows about 30 s for the whole action).
    static let connectTimeout: TimeInterval = 20

    static func run(_ action: AlertAction, machines: MachineList, connections: Connections) async {
        guard let machine = machines.machine(action.machine) else { return }
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        task = app.beginBackgroundTask(withName: "Clotho alert action") {
            app.endBackgroundTask(task)
            task = .invalid
        }
        defer { if task != .invalid { app.endBackgroundTask(task) } }

        let connection = connections.connection(for: machine)
        connection.answeringActions += 1
        defer { connection.answeringActions -= 1 }
        connection.connect()
        let deadline = Date().addingTimeInterval(connectTimeout)
        while !connection.store.isConnected || connection.store.isSaved, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        defer { if app.applicationState != .active { connection.suspend() } }
        guard connection.store.isConnected, !connection.store.isSaved else {
            return report(machine.displayName, "Clotho couldn't reach it in time. Open Clotho to answer.")
        }

        var succeeded = false
        switch action.kind {
        case .allow, .deny:
            guard let request = action.request else { return }
            guard connection.canDecide else {
                return report(machine.displayName, "Its clothod can't take answers from the phone yet. Open Clotho to answer.")
            }
            let decision: PermissionDecision
            let reason: String?
            if case .deny(let text) = action.kind {
                decision = .deny
                reason = text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            } else {
                decision = .allow
                reason = nil
            }
            switch await connection.decide(action.pane, request: request, decision: decision, message: reason) {
            case .done, .alreadyAnswered:
                succeeded = true
            case .failed(let message):
                // The machine may have applied it before the connection dropped: say so, and check there.
                report(machine.displayName, "Clotho couldn't confirm the answer (\(message)). Open Clotho to check.")
            }
        case .answerQuestion(let answers):
            guard let request = action.request, !answers.isEmpty else { return }
            guard connection.canDecide else {
                return report(machine.displayName, "Its clothod can't take answers from the phone yet. Open Clotho to answer.")
            }
            switch await connection.decide(action.pane, request: request, decision: .allow, message: nil, answers: answers) {
            case .done, .alreadyAnswered:
                succeeded = true
            case .failed(let message):
                report(machine.displayName, "Clotho couldn't confirm the answer (\(message)). Open Clotho to check.")
            }
        case .reply(let text):
            let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { return }
            guard connection.canReply else {
                return report(machine.displayName, "Its clothod can't take replies from the phone yet. Open Clotho to reply.")
            }
            do {
                try await connection.store.backend.sendKeys(action.pane, text: message, keys: ["enter"])
                succeeded = true
            } catch let error as BackendError where error.isQuestionPending {
                // An alert delivered before the question (or one without `qs`) can still carry Reply. The
                // daemon typed nothing; the question is answered in the Pane, never from a notification.
                report(machine.displayName, AgentAnswerFailure.questionPending.message)
            } catch {
                report(machine.displayName, "The reply didn't go through (\(error.localizedDescription)). Open Clotho to reply.")
            }
        case .resolve:
            do {
                try await connection.store.backend.ackAgent(action.pane)
                succeeded = true
            } catch {
                report(machine.displayName, "Couldn't resolve the alert (\(error.localizedDescription)). Open Clotho to resolve.")
            }
        case .mute:
            do {
                if connection.store.features.contains(.alertsV2) {
                    _ = try await connection.store.setNotifyPolicy(scope: .pane, id: action.pane, mode: .some(.muted))
                    succeeded = true
                } else if connection.canMute {
                    try await connection.store.backend.muteAgent(action.pane, muted: true)
                    succeeded = true
                } else {
                    report(machine.displayName, "Update clothod on \(machine.displayName) to mute from alerts.")
                }
            } catch {
                report(machine.displayName, "Couldn't mute this pane (\(error.localizedDescription)).")
            }
        case .snooze(let minutes):
            guard connection.store.features.contains(.alertsV2) else {
                return report(machine.displayName, "Update clothod on \(machine.displayName) to snooze alerts.")
            }
            let until = Date().timeIntervalSince1970 + Double(max(1, minutes) * 60)
            do {
                _ = try await connection.store.setNotifyPolicy(scope: .pane, id: action.pane, snoozeUntil: .some(until))
                succeeded = true
            } catch {
                report(machine.displayName, "Couldn't snooze this pane (\(error.localizedDescription)).")
            }
        }

        if succeeded {
            await clearLocalArtifacts(machine: machine, pane: action.pane)
        }
    }

    /// Immediately clears delivered notifications for `(machine, pane)`, prunes Keychain `AgentsSummary`,
    /// updates the app badge count, and reloads widgets.
    private static func clearLocalArtifacts(machine: Machine, pane: PaneID) async {
        let label = PushLabel.make(machine: machine.id, name: machine.displayName)
        await AgentNotifier.shared.removeDelivered(machine: machine.id, machineLabel: label, panes: [pane])
        let updated = AgentsSummary.load().removing(machine: machine.id, pane: pane, now: Date().timeIntervalSince1970)
        if updated.save() {
            WidgetCenter.shared.reloadAllTimelines()
        }
        AgentNotifier.shared.syncBadgeCount(updated.totalBadgeCount)
    }

    /// A plain local notification about an action that couldn't be done.
    private static func report(_ machine: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = "Couldn't answer on \(machine)"
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
