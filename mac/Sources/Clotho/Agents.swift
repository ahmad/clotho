import AppKit
import ClothoKit
import QuartzCore
import UserNotifications

// Coding agents (Claude Code, Codex, …) on every machine: the sidebar's inbox, marks on
// workspaces and tabs, notifications when one needs the user, and the dock badge. Agent state comes from
// each daemon's pane `agent` field; every connected machine keeps an event subscription, which is cheap
// (no pane output flows for panes that aren't on screen).

/// One agent, wherever it runs.
struct AgentEntry {
    let machine: MachineKey
    let machineName: String
    let pane: PaneID
    let workspace: Workspace?
    let tab: Tab?
    let paneTitle: String?
    /// The tab's name as the tab bar shows it.
    let tabTitle: String?
    let info: AgentInfo
    /// The machine's daemon can type for us (`pane.keys`), so quick replies are offered.
    let canReply: Bool
    /// The machine's daemon can mute agents (`agent.mute`).
    var canMute = false

    /// Quick replies only when a coding agent itself (through its hooks) says it's waiting for the user.
    /// Detected or idle agents aren't asking anything, and a script's report or a program's terminal
    /// notification (`source: "osc"`) has nobody to answer.
    var offersReplies: Bool { canReply && info.state == .waiting && info.needsAttention && info.acceptsReplies }

    /// Needing the user first (waiting, then failed, then a finished turn that asks something, then one
    /// that only finished), then running, then the rest.
    var rank: Int { info.urgency }

    /// Most urgent first, and the most recent change first within a rank.
    static func sorted(_ entries: [AgentEntry]) -> [AgentEntry] {
        entries.sorted {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return ($0.info.since ?? 0) > ($1.info.since ?? 0)
        }
    }

    var place: String {
        [workspace?.name, tabTitle].compactMap { $0 }.joined(separator: " › ")
    }
}

extension AgentInfo.State {
    var color: NSColor {
        switch self {
        case .waiting: return Theme.caution
        case .running: return Theme.accent
        case .starting, .unknown: return Theme.dimText
        case .done: return Theme.success
        case .error: return Theme.danger
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "hand.raised.fill"
        case .running: return "circle.dashed"
        case .starting: return "hourglass"
        case .done: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    var label: String {
        switch self {
        case .waiting: return "Waiting for you"
        case .running: return "Running"
        case .starting: return "Starting"
        case .done: return "Done"
        case .error: return "Error"
        case .unknown: return "Unknown"
        }
    }
}

extension AgentInfo {
    /// The kind's SF Symbol as an image (ClothoKit's `AgentKind` table), for a chip, a row or a card. The
    /// name is always one of the table's literals; should the system not have it, the generic one.
    func kindImage(pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let image = NSImage(systemSymbolName: kindSymbolName, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: AgentKind.genericSymbol, accessibilityDescription: nil)
        return image?.withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
    }

    /// The agent's last message for a sheet or a window: Markdown made plain, except one the daemon marks
    /// plain text (`plain_text`, or an osc agent's on an older daemon), which is a program's output and
    /// stays as it was sent (no Markdown, no links).
    var plainMessage: String? {
        let text = message.map { drawsPlainText ? AgentNotice.plainLine($0) : PlainText.fromMarkdown($0) }
        return text.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A finished turn that asks the user something (clothod 0.1.31's `needs_user`), not yet seen: it
    /// reads "Needs you", where a turn that only finished reads "Done".
    var asksUser: Bool { state == .done && needsUser == true && needsAttention }

    /// The state as shown: an agent that reads as idle (a quiet "waiting", or one the daemon reports idle:
    /// its program runs with nothing going on) shows the moon and "Idle", and a finished turn that asks
    /// something reads "Needs you", with the waiting hand, so the icon alone tells it from a plain Done. A
    /// settling agent shows as done.
    var shownState: (symbol: String, color: NSColor, label: String) {
        if readsAsIdle { return ("moon.zzz", Theme.dimText, AgentStatusGroup.idleTitle) }
        if asksUser { return (State.waiting.symbol, State.waiting.color, AgentStatusGroup.needsYou.title) }
        return (state.symbol, state.color, state.label)
    }

    /// How much the agent wants the user, most urgent lowest: waiting, failed, a finished turn that asks
    /// something, a turn that only finished; then, with no attention, running and the rest.
    var urgency: Int {
        if needsAttention {
            switch state {
            case .waiting: return 0
            case .error: return 1
            default: return asksUser ? 2 : 3
            }
        }
        switch state {
        case .running, .starting: return 4
        default: return 5
        }
    }

    /// Which of the Agents menu's switches a notification about this agent follows: a finished turn that
    /// asks something goes with "Notify When Waiting for You", any other by its state.
    var notifySwitch: State { state == .done && needsUser == true ? .waiting : state }
}

extension AppDelegate {
    // MARK: Collecting

    /// Whether a machine's agents show at all: in the sidebar, the Overview, the menu bar and ⌘P, in the
    /// Dock badge and in notifications. The one gate; `agentEntries()` reads it.
    func monitorsAgents(_ key: MachineKey) -> Bool {
        UserDefaults.standard.object(forKey: "MonitorAgents.\(key)") as? Bool ?? true
    }

    func setMonitorsAgents(_ key: MachineKey, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "MonitorAgents.\(key)")
        sync()
    }

    /// Every agent on every machine whose "monitor agents" switch is on, most urgent first. Every surface
    /// that lists or counts agents reads this, so they all agree.
    func agentEntries() -> [AgentEntry] {
        var entries: [AgentEntry] = []
        for (key, session) in connections where monitorsAgents(key) {
            let state = session.store.state
            for pane in state.panes where pane.exited == nil {
                guard let info = pane.agent else { continue }
                let location = state.location(of: pane.id)
                entries.append(AgentEntry(machine: key, machineName: session.title, pane: pane.id, workspace: location?.workspace,
                                          tab: location?.tab, paneTitle: pane.displayTitle,
                                          tabTitle: location.map { session.store.displayTitle(of: $0.tab) }, info: info,
                                          canReply: session.store.hello?.features.contains(.paneKeys) == true,
                                          canMute: session.store.hello?.features.contains(.agentMute) == true))
            }
        }
        return AgentEntry.sorted(entries)
    }

    // MARK: Opening

    /// Shows the agent's pane (its machine, workspace, tab and pane). Looking doesn't resolve it: the
    /// checkmark does, or typing into the pane (the daemon clears attention on input).
    ///
    /// Every way here is the user asking (an inbox row, its menu, the command bar, a notification), so the
    /// focus that follows is theirs: the pane gets its `pane.focus`, which also drops a held phone push. A
    /// notification click has to say so itself: it reaches the app with no key or mouse event, and with
    /// Clotho already in front nothing comes forward either.
    func openAgent(machine: MachineKey, pane: PaneID) {
        guard connections[machine] != nil else { return }
        // The pane comes into view: not under the Overview (a notification click, the command bar).
        uncoverWindow()
        UserAction.acted()
        if Self.openingAgentBringsAppForward {
            if NSApp.isHidden || !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        }
        if focusUnifiedPane(machine: machine, pane: pane) {
            focusNow(.pane(pane), on: machine, trace: "agent \(pane)")
            paneFocusReporter?.userActed()
            return
        }
        if Self.openingAgentBringsAppForward {
            window.makeKeyAndOrderFront(nil)
        }
        focusNow(.pane(pane), on: machine, trace: "agent \(pane)")
        // The pane already had the keyboard, taken quietly: nothing changes above, and it's owed its focus.
        paneFocusReporter?.userActed()
    }

    /// Tests turn this off: a test run must not come in front of what's on the screen.
    static var openingAgentBringsAppForward = true

    /// Whether the machine's clothod can mute agents.
    func canMute(_ machine: MachineKey) -> Bool {
        connections[machine]?.store.hello?.features.contains(.agentMute) == true
    }

    /// Mute (bell.slash) or Unmute: in the daemon, so on every device. A muted agent stays in Quiet,
    /// never notifies and never counts in the dock badge, until unmuted or its session ends.
    func muteAgent(machine: MachineKey, pane: PaneID, muted: Bool) {
        guard let backend = connections[machine]?.store.backend else { return }
        log("agent \(machine)/\(pane): \(muted ? "muted" : "unmuted")")
        Task { @MainActor in
            do { try await backend.muteAgent(pane, muted: muted) } catch { log("muting \(machine)/\(pane) failed: \(error.localizedDescription)") }
        }
    }

    /// The checkmark: clears the agent's attention in its daemon (`agent.ack`), so it's resolved on every
    /// device. It comes back on its own when the agent needs the user again.
    func resolveAgent(machine: MachineKey, pane: PaneID) {
        guard let backend = connections[machine]?.store.backend else { return }
        log("agent \(machine)/\(pane): resolved")
        Task { @MainActor in
            do { try await backend.ackAgent(pane) } catch { log("resolving \(machine)/\(pane) failed: \(error.localizedDescription)") }
        }
    }

    // MARK: Quick replies

    /// Answers an agent without switching to its pane: `text` (pasted) and then `keys`, encoded by the
    /// machine's daemon for the agent's terminal modes (`pane.keys`). It doesn't resolve the agent: the
    /// answer sets it running, which clears its attention in the daemon. Only the checkmark and Resolve
    /// acknowledge (resolveAgent); viewing never does.
    ///
    /// Never to an agent that asks with its picker (`holdsPickerQuestion`, an Antigravity with
    /// `questions`): text would land on whichever line the picker highlights (the daemon refuses it with
    /// `question_pending`), and a bare key ("1", Return, Esc) would pick or skip a line with none of
    /// `agent.answer`'s checks. Nothing is sent then, and the user is told where they acted
    /// (`showQuestionPending`); it is not a failure and is never retried. Returns whether anything was
    /// handed to the daemon.
    @discardableResult
    func reply(machine: MachineKey, pane: PaneID, text: String? = nil, keys: [String]) -> Bool {
        guard let session = connections[machine], session.store.hello?.features.contains(.paneKeys) == true else {
            log("reply to \(machine)/\(pane): this clothod can't send keys")
            return false
        }
        if session.store.state.pane(pane)?.agent?.holdsPickerQuestion == true {
            log("reply to \(machine)/\(pane): not sent, the agent is asking a question")
            showQuestionPending(machine: machine, pane: pane)
            return false
        }
        let backend = session.store.backend
        log("reply to \(machine)/\(pane): \(text.map { "text (\($0.count) chars) + " } ?? "")\(keys)")
        Task { @MainActor [weak self] in
            do {
                try await backend.sendKeys(pane, text: text, keys: keys)
            } catch let error as BackendError where error.isQuestionPending {
                // The agent began asking between the press and the send. Nothing was typed.
                log("reply to \(machine)/\(pane): not sent, the agent is asking a question")
                self?.showQuestionPending(machine: machine, pane: pane)
            } catch {
                log("reply to \(machine)/\(pane) failed: \(error.localizedDescription)")
            }
        }
        return true
    }

    /// What a typed reply that didn't go says: the agent is asking a question, answered in its Pane.
    static func questionPendingText(agent: AgentInfo?) -> String {
        "\(agent.map { DiffText.display($0.shortKindName) } ?? "The agent") is asking a question. Answer it in the Pane."
    }

    /// Tells the user, where they acted, that a typed reply didn't go because the Pane's agent asks with
    /// its picker: a toast on the Pane (in whichever window shows it), and the menu bar's card and the
    /// sidebar drawn again, so they show the question's own controls.
    func showQuestionPending(machine: MachineKey, pane: PaneID) {
        let key = PaneKey(machine: machine, pane: pane)
        let text = Self.questionPendingText(agent: connections[machine]?.store.state.pane(pane)?.agent)
        lastQuestionPendingNotice = (key, text)
        // On the Pane where it is in sight; under the tab bar, with a way there, where it isn't (the reply
        // came from the diff's comment box, which covers the Panes, or the Pane is in another Tab).
        var hosts = isPaneAreaCovered ? [] : [paneHosts[key]]
        hosts += secondaryWindows.map { $0.paneHosts[key] }
        let inSight = hosts.compactMap { $0 }.filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
        inSight.forEach { $0.showToast(text, duration: 3) }
        if inSight.isEmpty {
            showNotice(text, detail: nil, action: "Open Pane") { [weak self] in
                self?.hideNotice()
                self?.openAgent(machine: machine, pane: pane)
            }
        }
        sync()
    }

    /// Answers one permission, question, or plan request (`agent.decide`), optionally passing a `message`
    /// on deny or structured `answers` on `AskUserQuestion` allow.
    /// Already answered (in the terminal, or by another device) is fine: it's said in the log, never retried.
    func decide(machine: MachineKey, pane: PaneID, request: String, _ decision: PermissionDecision,
                message: String? = nil, answers: [String: String]? = nil) {
        guard let backend = connections[machine]?.store.backend else { return }
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = (decision == .deny && trimmed?.isEmpty == false) ? trimmed : nil
        let cleanAnswers = (answers?.isEmpty == false) ? answers : nil
        log("decide \(machine)/\(pane) request \(request): \(decision.rawValue)\(reason != nil ? " (with reason)" : "")\(cleanAnswers != nil ? " (\(cleanAnswers!.count) answer(s))" : "")")
        Task { @MainActor in
            do {
                try await backend.decide(pane: pane, request: request, decision: decision, message: reason, answers: cleanAnswers)
            } catch let error as BackendError where error.isStale {
                log("decide \(machine)/\(pane) request \(request): already answered")
            } catch {
                log("decide \(machine)/\(pane) request \(request) failed: \(error.localizedDescription)")
            }
        }
    }

    /// Updates notification policy (`notify.set`, clothod 0.1.34) for a machine, workspace, or pane.
    func setNotifyPolicy(scope: NotifyScope, id: UInt64? = nil, on machine: MachineKey,
                         mode: NotifyMode?? = nil, watchOnce: Bool? = nil, snoozeUntil: Double?? = nil) {
        guard let store = connections[machine]?.store, store.features.contains(.alertsV2) else { return }
        log("notify.set \(scope.rawValue) \(id.map(String.init) ?? "-") on \(machine)")
        Task { @MainActor in
            do {
                _ = try await store.setNotifyPolicy(scope: scope, id: id, mode: mode, watchOnce: watchOnce, snoozeUntil: snoozeUntil)
            } catch {
                log("notify.set on \(machine) failed: \(error.localizedDescription)")
            }
        }
    }

    func snoozeNotify(scope: NotifyScope, id: UInt64? = nil, on machine: MachineKey, minutes: Int) {
        let until = Date().addingTimeInterval(TimeInterval(minutes * 60)).timeIntervalSince1970
        setNotifyPolicy(scope: scope, id: id, on: machine, snoozeUntil: .some(until))
    }

    /// Builds a Notifications submenu (`Smart (Default)` / `Action Only` / `Notify on Done` / `Muted`,
    /// `Watch Until Done`, and `Snooze 15m` / `1h` / `Resume`) when the machine supports `alerts.v2`.
    func notificationsMenuItem(scope: NotifyScope, id: UInt64?, on machine: MachineKey) -> NSMenuItem? {
        guard let store = connections[machine]?.store, store.features.contains(.alertsV2) else { return nil }
        let currentMode: NotifyMode?
        let watchOnce: Bool
        let snoozed: Bool
        let now = Date()
        switch scope {
        case .pane:
            guard let pane = id.flatMap({ store.state.pane($0) }) else { return nil }
            currentMode = pane.notifyMode
            watchOnce = pane.isWatchOnce
            snoozed = pane.isSnoozed(at: now)
        case .workspace:
            guard let ws = id.flatMap({ store.state.workspace($0) }) else { return nil }
            currentMode = ws.notifyMode
            watchOnce = ws.isWatchOnce
            snoozed = ws.isSnoozed(at: now)
        case .machine:
            currentMode = store.settings?.notifyMode ?? .smart
            watchOnce = store.settings?.watchOnce == true
            snoozed = store.settings?.snoozeUntil.map { $0 > now.timeIntervalSince1970 } ?? false
        }

        let submenu = NSMenu(title: "Notifications")
        if scope != .machine {
            let inherit = ClosureMenuItem(title: "Inherit Default") { [weak self] in
                self?.setNotifyPolicy(scope: scope, id: id, on: machine, mode: .some(nil))
            }
            inherit.state = currentMode == nil ? .on : .off
            submenu.addItem(inherit)
            submenu.addItem(.separator())
        }
        for mode in NotifyMode.allCases {
            let item = ClosureMenuItem(title: mode.title) { [weak self] in
                self?.setNotifyPolicy(scope: scope, id: id, on: machine, mode: .some(mode))
            }
            item.state = currentMode == mode ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let watch = ClosureMenuItem(title: "Watch Until Done") { [weak self] in
            self?.setNotifyPolicy(scope: scope, id: id, on: machine, watchOnce: !watchOnce)
        }
        watch.state = watchOnce ? .on : .off
        submenu.addItem(watch)
        submenu.addItem(.separator())
        if snoozed {
            submenu.addItem(ClosureMenuItem(title: "Resume Notifications") { [weak self] in
                self?.setNotifyPolicy(scope: scope, id: id, on: machine, snoozeUntil: .some(nil))
            })
        }
        submenu.addItem(ClosureMenuItem(title: "Snooze 15 Minutes") { [weak self] in
            self?.snoozeNotify(scope: scope, id: id, on: machine, minutes: 15)
        })
        submenu.addItem(ClosureMenuItem(title: "Snooze 1 Hour") { [weak self] in
            self?.snoozeNotify(scope: scope, id: id, on: machine, minutes: 60)
        })

        let item = NSMenuItem(title: "Notifications", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// Opens the non-modal inline Quick-Reply Bar at the bottom of `(machine, pane)` (retiring the
    /// window-blocking modal `NSAlert`).
    func promptReply(machine: MachineKey, pane: PaneID) {
        guard connections[machine]?.store.state.pane(pane)?.agent != nil else { return }
        openAgent(machine: machine, pane: pane)
        let key = PaneKey(machine: machine, pane: pane)
        if let host = paneHosts[key] {
            host.beginQuickReply()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.paneHosts[key]?.beginQuickReply()
            }
        }
    }

    /// The quick replies, for an agent row's buttons and menu: (title, keys). "Reply…" asks for text.
    static let quickReplies: [(title: String, help: String, keys: [String])] = [
        ("1", "Press 1 (usually Yes)", ["1"]),
        ("2", "Press 2", ["2"]),
        ("3", "Press 3", ["3"]),
        ("↩", "Press Return", ["enter"]),
        ("Esc", "Press Esc (cancel or deny)", ["escape"]),
    ]

    /// The right-click menu on an agent row.
    func agentMenu(machine: MachineKey, pane: PaneID, canReply: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "Open Pane") { [weak self] in self?.openAgent(machine: machine, pane: pane) })
        let agent = connections[machine]?.store.state.pane(pane)?.agent
        if agent?.needsAttention == true {
            menu.addItem(ClosureMenuItem(title: "Resolve") { [weak self] in self?.resolveAgent(machine: machine, pane: pane) })
        }
        if let agent, canMute(machine) {
            let muted = agent.isMuted
            menu.addItem(ClosureMenuItem(title: muted ? "Unmute" : "Mute") { [weak self] in
                self?.muteAgent(machine: machine, pane: pane, muted: !muted)
            })
        }
        if connections[machine]?.store.hello?.features.contains(.agentHistory) == true {
            menu.addItem(ClosureMenuItem(title: "History…") { [weak self] in self?.showAgentHistory(machine: machine, pane: pane) })
        }
        if let notifyItem = notificationsMenuItem(scope: .pane, id: pane, on: machine) {
            menu.addItem(notifyItem)
        }
        // Permission requests the daemon can answer, oldest first.
        if connections[machine]?.store.features.contains(.agentDecide) == true, let requests = agent?.pendingRequests, !requests.isEmpty {
            menu.addItem(.separator())
            for request in requests {
                switch request.reqKind {
                case .plan:
                    menu.addItem(ClosureMenuItem(title: "Approve Plan") { [weak self] in
                        self?.decide(machine: machine, pane: pane, request: request.id, .allow)
                    })
                    menu.addItem(ClosureMenuItem(title: "Request Plan Changes") { [weak self] in
                        self?.decide(machine: machine, pane: pane, request: request.id, .deny)
                    })
                case .question:
                    if let firstQ = request.questions.first, !firstQ.multiSelect, request.questions.count == 1, !firstQ.options.isEmpty {
                        for opt in firstQ.options.prefix(4) {
                            let label = DiffText.display(opt.label)
                            menu.addItem(ClosureMenuItem(title: "Answer: \(label)") { [weak self] in
                                self?.decide(machine: machine, pane: pane, request: request.id, .allow, answers: [firstQ.question: opt.label])
                            })
                        }
                    } else {
                        menu.addItem(ClosureMenuItem(title: DiffText.display(request.askText)) { [weak self] in
                            self?.openAgent(machine: machine, pane: pane)
                        })
                    }
                case .permission:
                    menu.addItem(ClosureMenuItem(title: DiffText.display(request.askText)) { [weak self] in
                        self?.decide(machine: machine, pane: pane, request: request.id, .allow)
                    })
                    menu.addItem(ClosureMenuItem(title: "Deny \(DiffText.display(request.tool))") { [weak self] in
                        self?.decide(machine: machine, pane: pane, request: request.id, .deny)
                    })
                }
            }
        }
        // Replies go to a coding agent that reports through its hooks: a script's report or a program's
        // terminal notification has nobody to answer.
        guard canReply, agent?.acceptsReplies != false else { return menu }
        menu.addItem(.separator())
        for reply in Self.quickReplies {
            menu.addItem(ClosureMenuItem(title: reply.help) { [weak self] in self?.reply(machine: machine, pane: pane, keys: reply.keys) })
        }
        menu.addItem(ClosureMenuItem(title: "Reply…") { [weak self] in self?.promptReply(machine: machine, pane: pane) })
        return menu
    }

    // MARK: Transitions, notifications and the dock badge

    /// Called when the daemon emits `agent.resolved` (clothod 0.1.34): cancels any pending summary hold
    /// and clears the delivered macOS banner immediately (even when resolved on iOS or in-terminal).
    func agentResolved(machine: MachineKey, pane: PaneID, attentionId: UInt64?) {
        let paneKey = PaneKey(machine: machine, pane: pane)
        summaryHold.resolve(paneKey)
        let id = AlertCoordinator.notificationIdentifier(machine: machine, pane: pane)
        removeDeliveredNotifications([id])
        log("agent \(machine)/\(pane): resolved\(attentionId.map { " (#\($0))" } ?? "") — cleared notification \(id)")
    }

    func agentChanged(machine: MachineKey, pane: PaneID, from before: AgentInfo?, to after: AgentInfo?) {
        agentHistoryWindows[PaneKey(machine: machine, pane: pane)]?.refresh()
        // The inspector's Activity, when it shows this pane's agent.
        fileSidebar?.activityView.agentChanged(machine: machine, pane: pane)
        log("agent \(machine)/\(pane): \(before?.state.rawValue ?? "none") → \(after.map { "\($0.kind) \($0.state.rawValue) (\($0.source ?? "?"))\($0.message.map { ": " + $0 } ?? "")" } ?? "none")")
        if let after, Self.showsHooksAreSetUp(after) { hookSourcedMachines.insert(machine) }
        // A notification held for its summary goes out once the summary lands (or the agent moved on).
        let paneKey = PaneKey(machine: machine, pane: pane)
        summaryHold.agentChanged(paneKey, to: after)
        // Auto-clear delivered notifications whenever attention drops (covers older daemons without `agent.resolved`).
        if before?.needsAttention == true, after?.needsAttention != true {
            removeDeliveredNotifications([AlertCoordinator.notificationIdentifier(machine: machine, pane: pane)])
        }
        // Only when the daemon raises attention (a hook-reported waiting, done or error, or a bell): quiet
        // output alone never alerts. A quiet rise (a turn that ended while the user was at the pane) is
        // badged but not announced.
        guard let after, monitorsAgents(machine), after.notifiesRise(from: before) else {
            if let after, after.isQuietRise, after.needsAttention, before?.needsAttention != true {
                log("agent \(machine)/\(pane): quiet rise, no notification")
            }
            return
        }
        // Not for the pane the user is looking at.
        if NSApp.isActive, window.isKeyWindow, machine == focusedMachine, store.focusedPane?.id == pane { return }
        // Detection can flicker (waiting → running → waiting), so one notification per pane and state a minute.
        let key = "\(machine)/\(pane)"
        if Self.throttlesNotice(after, last: lastAgentNotification[key], now: Date()) { return }
        lastAgentNotification[key] = (after.state, Date())
        // The daemon is rewriting the message (clothod 0.1.29): wait for it, as the phone's push does, up
        // to `summaryWait`, then go with whatever summary there is. Never twice. Whether it reads "needs
        // you" or "is done" may change with the summary, so the switches are asked when it goes out.
        if after.isSummaryPending {
            summaryHold.hold(paneKey, state: after.state)
            return
        }
        postAgentNotice(machine: machine, pane: pane, info: after)
    }

    /// Whether a rise is too soon after the last notification for its pane. Only for detected agents,
    /// whose state can flicker: one per pane and state a minute. Delegates to `AlertCoordinator`.
    nonisolated static func throttlesNotice(_ after: AgentInfo, last: (state: AgentInfo.State, date: Date)?, now: Date) -> Bool {
        AlertCoordinator.throttlesNotice(after, last: last, now: now)
    }

    /// Whether seeing this agent says the machine's agent hooks are set up: a coding agent that reports
    /// through them. A script's `clothod report --kind deploy` is hook-sourced too, and says nothing of it.
    nonisolated static func showsHooksAreSetUp(_ agent: AgentInfo) -> Bool {
        agent.isHookSourced && AgentKind.of(agent.kind).isCodingAgent
    }

    /// The notification category (its buttons) for an agent, delegating to ClothoKit's `AlertCoordinator`:
    /// - `agent.permission`: Allow, Deny, Deny with Reason…, Mute
    /// - `agent.question`: Reply…, Snooze 15m, Mute
    /// - `agent.review`: Resolve, Reply…, Mute
    /// None for terminal notifications (`osc`), scripts, or panes that can't accept replies.
    nonisolated static func noticeCategory(for agent: AgentInfo, canReply: Bool, hasRequest: Bool) -> String? {
        AlertCoordinator.notificationCategory(for: agent, canReply: canReply, hasRequest: hasRequest)?.rawValue
    }

    func postAgentNotice(machine: MachineKey, pane: PaneID, info after: AgentInfo) {
        guard let session = connections[machine] else { return }
        // A banner held for its summary doesn't post once the machine's agents stopped being monitored.
        guard monitorsAgents(machine) else { return log("agent \(machine)/\(pane): agents not monitored") }
        if let pausedUntil = globalAlertsPausedUntil, pausedUntil > Date() {
            return log("agent \(machine)/\(pane): alerts globally paused")
        }
        guard notifies(after) else { return log("agent \(machine)/\(pane): notifications for \(after.notifySwitch.rawValue) are off") }
        let paneModel = session.store.state.pane(pane)
        let location = session.store.state.location(of: pane)
        let tier = AlertCoordinator.effectiveTier(for: after, pane: paneModel, workspace: location?.workspace,
                                                  machine: session.store.settings)
        // Tier-3 `passive` (suppressed by mode, snooze, or short turn) never posts a banner.
        guard tier != .passive else {
            return log("agent \(machine)/\(pane): suppressed (tier passive)")
        }
        // Enriched notice: includes agent short name + compact git delta (`+128 −32 · 6f`) when present.
        let notice = AlertCoordinator.notice(info: after, machine: session.title, workspace: location?.workspace.name,
                                             cwd: paneModel?.cwd,
                                             tab: location.map { session.store.displayTitle(of: $0.tab) },
                                             gitChanges: paneModel?.git?.changes)
        // Answerable from the notification when the daemon can type for us.
        let canReply = session.store.hello?.features.contains(.paneKeys) == true
        // A permission, question, or plan request the daemon can answer.
        let request = session.store.features.contains(.agentDecide) && after.state == .waiting ? after.pendingRequests.first : nil
        var category = Self.noticeCategory(for: after, canReply: canReply, hasRequest: request != nil)
        var extraUserInfo: [String: Any] = [:]
        if let request, request.reqKind == .question,
           request.questions.count == 1,
           let q = request.questions.first,
           !q.multiSelect,
           (1...3).contains(q.options.count),
           let dynamicCat = Self.dynamicQuestionCategory(requestID: request.id, question: q) {
            registerDynamicNotificationCategory(dynamicCat)
            category = dynamicCat.identifier
            extraUserInfo["question"] = q.question
            extraUserInfo["choices"] = q.options.map(\.label)
        }
        postNotification(notice, machine: machine, workspaceID: location?.workspace.id, pane: pane,
                         tier: tier, category: category, request: request?.id, sound: after.playsSound,
                         extraUserInfo: extraUserInfo)
    }

    /// Mutable per state in the Agents menu; all on by default.
    func notifies(_ state: AgentInfo.State) -> Bool {
        UserDefaults.standard.object(forKey: "NotifyAgent.\(state.rawValue)") as? Bool ?? true
    }

    /// Whether the switches let a notification about this agent out (see `notifySwitch`).
    func notifies(_ agent: AgentInfo) -> Bool { notifies(agent.notifySwitch) }

    /// Notification switches, for the Agents menu and the sidebar's inbox headers.
    func agentsNotificationMenu() -> NSMenu {
        let menu = NSMenu(title: "Agents")
        fillAgentsMenu(menu)
        return menu
    }

    func fillAgentsMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        for (state, title) in [(AgentInfo.State.waiting, "Notify When Waiting for You"), (.done, "Notify When Done"), (.error, "Notify on Errors")] {
            let item = ClosureMenuItem(title: title) { [weak self] in
                guard let self else { return }
                UserDefaults.standard.set(!notifies(state), forKey: "NotifyAgent.\(state.rawValue)")
            }
            item.state = notifies(state) ? .on : .off
            menu.addItem(item)
        }
    }

    /// Adds the Agents menu to the menu bar, before Window.
    func installAgentsMenu() {
        guard let main = NSApp.mainMenu else { return }
        let menu = NSMenu(title: "Agents")
        menu.delegate = agentsMenuDelegate
        agentsMenuDelegate.fill = { [weak self] menu in self?.fillAgentsMenu(menu) }
        let item = NSMenuItem(title: "Agents", action: nil, keyEquivalent: "")
        item.submenu = menu
        let index = main.items.firstIndex { $0.submenu === NSApp.windowsMenu } ?? main.items.count
        main.insertItem(item, at: index)
    }

    nonisolated static let permissionCategory = AlertNotificationCategory.permission.rawValue
    nonisolated static let planCategory = AlertNotificationCategory.plan.rawValue
    nonisolated static let questionCategory = AlertNotificationCategory.question.rawValue
    nonisolated static let reviewCategory = AlertNotificationCategory.review.rawValue
    // Backwards-compatible aliases pointing to the upgraded categories.
    nonisolated static let waitingCategory = questionCategory
    nonisolated static let finishedCategory = reviewCategory
    nonisolated static let dynamicChoiceCategoryPrefix = "agent.question.choices."

    /// Signal-only notification categories (retiring blind "Approve (1)" / "Deny (Esc)" keystrokes):
    /// - `agent.permission`: Allow, Deny, Deny with Reason…, Mute
    /// - `agent.plan`: Approve Plan, Request Changes…, Mute
    /// - `agent.question`: Reply…, Snooze 15m, Mute
    /// - `agent.review`: Resolve, Reply…, Mute
    static func notificationCategories() -> Set<UNNotificationCategory> {
        let allow = UNNotificationAction(identifier: "allow", title: "Allow")
        let deny = UNNotificationAction(identifier: "deny", title: "Deny", options: [.destructive])
        let denyReason = UNTextInputNotificationAction(identifier: "deny_reason", title: "Deny with Reason…",
                                                       options: [.destructive], textInputButtonTitle: "Deny",
                                                       textInputPlaceholder: "Reason for denying…")
        let approvePlan = UNNotificationAction(identifier: "approve_plan", title: "Approve Plan")
        let requestChanges = UNTextInputNotificationAction(identifier: "request_changes", title: "Request Changes…",
                                                           options: [.destructive], textInputButtonTitle: "Send",
                                                           textInputPlaceholder: "Changes requested…")
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply…",
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Your reply")
        let resolve = UNNotificationAction(identifier: "resolve", title: "Resolve")
        let snooze = UNNotificationAction(identifier: "snooze_15m", title: "Snooze 15m")
        let mute = UNNotificationAction(identifier: "mute", title: "Mute")
        return [
            UNNotificationCategory(identifier: permissionCategory, actions: [allow, deny, denyReason, mute], intentIdentifiers: []),
            UNNotificationCategory(identifier: planCategory, actions: [approvePlan, requestChanges, mute], intentIdentifiers: []),
            UNNotificationCategory(identifier: questionCategory, actions: [reply, snooze, mute], intentIdentifiers: []),
            UNNotificationCategory(identifier: reviewCategory, actions: [resolve, reply, mute], intentIdentifiers: []),
        ]
    }

    /// Builds a dynamic macOS notification category for a single-select `AskUserQuestion` with 1..3 options:
    /// one action button per sanitized option label (`choice_0`..`choice_2`) plus `Other…` (`choice_other`).
    static func dynamicQuestionCategory(requestID: String, question: AskQuestion) -> UNNotificationCategory? {
        guard !question.multiSelect, (1...3).contains(question.options.count) else { return nil }
        var actions: [UNNotificationAction] = []
        for (idx, option) in question.options.enumerated() {
            let safe = DiffText.display(option.label)
            let clipped = safe.count > 48 ? String(safe.prefix(47)) + "…" : safe
            actions.append(UNNotificationAction(identifier: "choice_\(idx)", title: clipped.isEmpty ? "Option \(idx + 1)" : clipped))
        }
        actions.append(UNTextInputNotificationAction(
            identifier: "choice_other",
            title: "Other…",
            options: [],
            textInputButtonTitle: "Send",
            textInputPlaceholder: "Your answer…"
        ))
        let safeID = requestID.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
        let suffix = String(String.UnicodeScalarView(safeID).prefix(40))
        return UNNotificationCategory(identifier: dynamicChoiceCategoryPrefix + (suffix.isEmpty ? "q" : suffix),
                                      actions: actions, intentIdentifiers: [])
    }

    /// Merges a dynamic choice category into the bounded ring (max 12) and updates `UNUserNotificationCenter`.
    func registerDynamicNotificationCategory(_ category: UNNotificationCategory) {
        dynamicNotificationCategories.removeAll { $0.identifier == category.identifier }
        dynamicNotificationCategories.insert(category, at: 0)
        if dynamicNotificationCategories.count > 12 {
            dynamicNotificationCategories.removeLast(dynamicNotificationCategories.count - 12)
        }
        let all = Self.notificationCategories().union(dynamicNotificationCategories)
        if let hook = setNotificationCategoriesHook {
            hook(all)
            return
        }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().setNotificationCategories(all)
    }

    /// Builds `UNMutableNotificationContent` for a macOS agent banner.
    /// Uses `.active` for Tier-1 `action` and `.passive` for Tier-2 `review` (NEVER `.timeSensitive`,
    /// so `Clotho.entitlements` remains empty for non-sandboxed Developer ID distribution).
    nonisolated static func makeNotificationContent(_ notice: AgentNotice, machine: MachineKey,
                                                    workspaceID: WorkspaceID?, pane: PaneID,
                                                    tier: AlertTier, category: String?,
                                                    request: String?, sound: Bool,
                                                    extraUserInfo: [String: Any] = [:]) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.subtitle = notice.subtitle
        content.body = notice.body
        content.threadIdentifier = AlertCoordinator.threadIdentifier(machine: machine, workspaceID: workspaceID)
        content.interruptionLevel = tier == .action ? .active : .passive
        content.sound = (tier == .action && sound) ? .default : nil
        var userInfo: [String: Any] = ["machine": machine, "pane": NSNumber(value: pane)]
        if let request { userInfo["request"] = request }
        for (k, v) in extraUserInfo { userInfo[k] = v }
        content.userInfo = userInfo
        if let category { content.categoryIdentifier = category }
        return content
    }

    private func postNotification(_ notice: AgentNotice, machine: MachineKey, workspaceID: WorkspaceID? = nil,
                                  pane: PaneID, tier: AlertTier = .action, category: String? = nil,
                                  request: String? = nil, sound: Bool = true,
                                  extraUserInfo: [String: Any] = [:]) {
        let content = Self.makeNotificationContent(notice, machine: machine, workspaceID: workspaceID, pane: pane,
                                                   tier: tier, category: category, request: request, sound: sound,
                                                   extraUserInfo: extraUserInfo)
        let req = UNNotificationRequest(identifier: AlertCoordinator.notificationIdentifier(machine: machine, pane: pane),
                                        content: content, trigger: nil)
        if let postUserNotification {
            postUserNotification(req)
            return
        }
        // AgentNotifications=NO (for test runs) logs instead, so no permission prompt appears. bool(forKey:)
        // reads a launch argument's "NO" too.
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "AgentNotifications") == nil || defaults.bool(forKey: "AgentNotifications") else {
            return log("agent notification: \(notice.title) | \(notice.subtitle) | \(notice.body)\(category.map { " [\($0)]" } ?? "")\(request.map { " request \($0)" } ?? "")\(content.sound == nil ? " [silent]" : "")")
        }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        // Authorization was requested once at startup (`setUpAgentNotifications`), never per banner.
        UNUserNotificationCenter.current().add(req)
    }

    /// Requests notification authorization once when enabled (never per posted banner).
    func requestNotificationAuthorizationOnce() {
        guard !notificationAuthorizationRequested, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "AgentNotifications") == nil || defaults.bool(forKey: "AgentNotifications") else { return }
        notificationAuthorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error { log("notifications: authorization failed: \(error.localizedDescription)") }
            else if !granted { log("notifications: permission not granted") }
        }
    }

    /// The Dock badge counts Tier-1 `action` (`needsYou`) agents ONLY — never plain `review`/`done`.
    func updateDockBadge(_ entries: [AgentEntry]) {
        let count = AlertCoordinator.badgeCount(of: entries.map(\.info))
        let label = count > 0 ? "\(count)" : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }

    func setUpAgentNotifications() {
        // UNUserNotificationCenter needs an app bundle (a test process runs in xctest, which isn't one).
        guard Bundle.main.bundleURL.pathExtension == "app" else { return log("notifications: off (not an app bundle)") }
        UNUserNotificationCenter.current().delegate = notificationDelegate
        UNUserNotificationCenter.current().setNotificationCategories(Self.notificationCategories())
        requestNotificationAuthorizationOnce()
        notificationDelegate.onOpen = { [weak self] machine, pane in self?.openAgent(machine: machine, pane: pane) }
        notificationDelegate.onAction = { [weak self] machine, pane, action, text, request, userInfo in
            self?.handleNotificationAction(machine: machine, pane: pane, action: action, text: text, request: request, userInfo: userInfo)
        }
        // Elapsed times in the inbox and the pane headers stay current.
        agentClock = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
    }

    /// Dispatches a macOS notification action (permission, plan approval/changes, dynamic question choice,
    /// `Other…` custom answer, quick reply, resolve, snooze, or mute).
    func handleNotificationAction(machine: MachineKey, pane: PaneID, action: String, text: String?,
                                  request: String?, userInfo: [AnyHashable: Any] = [:]) {
        switch action {
        case "allow" where request != nil:
            decide(machine: machine, pane: pane, request: request!, .allow)
        case "deny" where request != nil:
            decide(machine: machine, pane: pane, request: request!, .deny)
        case "deny_reason" where request != nil:
            decide(machine: machine, pane: pane, request: request!, .deny, message: text)
        case "approve_plan" where request != nil:
            decide(machine: machine, pane: pane, request: request!, .allow)
        case "request_changes" where request != nil:
            decide(machine: machine, pane: pane, request: request!, .deny, message: text)
        case "choice_other" where request != nil:
            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let question = userInfo["question"] as? String else { return }
            decide(machine: machine, pane: pane, request: request!, .allow, answers: [question: trimmed])
        case let choiceAction where choiceAction.hasPrefix("choice_") && request != nil:
            guard let index = Int(choiceAction.dropFirst("choice_".count)),
                  let choices = userInfo["choices"] as? [String],
                  choices.indices.contains(index),
                  let question = userInfo["question"] as? String else { return }
            decide(machine: machine, pane: pane, request: request!, .allow, answers: [question: choices[index]])
        case "reply" where !(text ?? "").isEmpty:
            // A banner delivered before the agent began asking with its picker still has Reply…: the
            // text isn't sent, and the user lands on the Pane, where the answer bar is.
            if connections[machine]?.store.state.pane(pane)?.agent?.holdsPickerQuestion == true {
                openAgent(machine: machine, pane: pane)
            }
            reply(machine: machine, pane: pane, text: text, keys: ["enter"])
        case "resolve":
            resolveAgent(machine: machine, pane: pane)
        case "snooze_15m":
            snoozeNotify(scope: .pane, id: pane, on: machine, minutes: 15)
        case "mute":
            muteAgent(machine: machine, pane: pane, muted: true)
        default: break
        }
    }
}

/// Rebuilds the Agents menu each time it opens, so its checkmarks are current.
final class AgentsMenuDelegate: NSObject, NSMenuDelegate {
    var fill: ((NSMenu) -> Void)?
    func menuNeedsUpdate(_ menu: NSMenu) { fill?(menu) }
}

/// Opens the agent's pane when its notification is clicked, and shows notifications while Clotho is
/// in front too (unless it's the pane being looked at, which never gets one).
final class AgentNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    var onOpen: ((MachineKey, PaneID) -> Void)?
    /// A notification button: action id, any typed text, optional request id, and full userInfo.
    var onAction: ((MachineKey, PaneID, String, String?, String?, [AnyHashable: Any]) -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let machine = info["machine"] as? String, let pane = (info["pane"] as? NSNumber)?.uint64Value {
            let action = response.actionIdentifier
            let text = (response as? UNTextInputNotificationResponse)?.userText
            let request = info["request"] as? String
            DispatchQueue.main.async {
                if action == UNNotificationDefaultActionIdentifier {
                    self.onOpen?(machine, pane)
                } else if action != UNNotificationDismissActionIdentifier {
                    // Answered from the notification: the pane stays where it is.
                    self.onAction?(machine, pane, action, text, request, info)
                }
            }
        }
        completionHandler()
    }
}

/// An agent in the sidebar's Agents panel: Needs you / Error / Done-with-message render as calm 2-line
/// cards (Line 1: status mark, workspace · tab, compact age; Line 2: agent glyph + full-width message),
/// while Working and message-less Done render as compact 1-line rows. Hover reveals quick actions.
final class AgentRow: ChromeItem {
    static var height: CGFloat { s(24) }
    /// Calm 2-line card height used for `Needs you`, `Error`, and `Done` (with message) entries.
    static var cardHeight: CGFloat { s(42) }
    /// How much of the row the title may take, from the row's leading edge, so the text after it always shows.
    static let titleShare: CGFloat = 0.6
    static let fade: TimeInterval = 0.12

    let isTwoLineCard: Bool
    let mark: AgentMarkView
    /// Compact elapsed age on line 1 of a 2-line card ("2m").
    let ageLabel = NSTextField(labelWithString: "")
    /// What the agent asks or last said (hidden when it said nothing).
    let summary = NSTextField(labelWithString: "")
    /// Hover actions: Reply/Inspect, Mute, Resolve (shown on hover over trailing end).
    private(set) var replyButton: ClosureButton?
    private(set) var resolve: ClosureButton?
    private(set) var mute: ClosureButton?
    private var onReplyAction: (() -> Void)?
    private var onResolveAction: (() -> Void)?
    private var onMuteAction: (() -> Void)?
    /// Hover action overlay (Reply/Inspect, Mute, Resolve) on its backing.
    private(set) var actions: ActionsOverlay?
    /// The kind's symbol: small and dim at the trailing end (1-line) or leading on line 2 (2-line card).
    let kindGlyph = NSImageView()
    /// The pane's progress, along the row's bottom edge from the title's inset. Hidden with none.
    let progressBar = ProgressBarView()
    static var glyphSlot: CGFloat { s(16) }
    /// The narrowest row that shows the glyph: in a narrower sidebar its room goes to the title and the
    /// text, which matter more.
    static var glyphLeastRow: CGFloat { s(180) }
    private var glyphWidth: NSLayoutConstraint!
    private var glyphGaps: [NSLayoutConstraint] = []
    private var titleShareConstraint: NSLayoutConstraint?
    /// Clipped decorative backing for 2-line urgent cards: solid left accent stripe + sweeping marquee sheen.
    private let cardEffectsLayer = CALayer()
    private let accentStripe = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private static let shimmerKey = "urgentShimmer"
    private static let borderPulseKey = "urgentBorderPulse"

    override var showsCursor: Bool {
        didSet { updateColors() }
    }

    /// "Needs you: Claude Code, clotho › alerts on devbox. Allow Bash: cargo test".
    static func description(_ entry: AgentEntry) -> String {
        let info = entry.info
        var text = "\(info.mark?.label ?? info.shownState.label): \(info.kindName)"
        if !entry.place.isEmpty { text += ", \(entry.place)" }
        text += " on \(entry.machineName)"
        if let said = info.inboxText, !said.isEmpty { text += ". \(said)" }
        return text
    }

    /// Formats `workspace · tab` with workspace emphasized and tab readable, falling back when either is absent.
    private static func formattedPlace(for entry: AgentEntry, twoLineCard: Bool) -> NSAttributedString {
        let size = s(11.5)
        let isUrgent = twoLineCard && (entry.info.mark == .needsYou || entry.info.mark == .error)
        let primaryFont = NSFont.systemFont(ofSize: size, weight: isUrgent ? .bold : (twoLineCard ? .semibold : .medium))
        let regularFont = NSFont.systemFont(ofSize: size, weight: .regular)
        let sepColor = isUrgent ? Theme.foreground.withAlphaComponent(0.55) : Theme.faintText
        let tabColor = isUrgent ? Theme.foreground.withAlphaComponent(0.82) : Theme.dimText
        if let ws = entry.workspace?.name, !ws.isEmpty, let tab = entry.tabTitle, !tab.isEmpty {
            let text = NSMutableAttributedString(string: ws, attributes: [.font: primaryFont, .foregroundColor: Theme.foreground])
            text.append(NSAttributedString(string: " · ", attributes: [.font: regularFont, .foregroundColor: sepColor]))
            text.append(NSAttributedString(string: tab, attributes: [.font: regularFont, .foregroundColor: tabColor]))
            return text
        }
        let fallback = entry.place.isEmpty ? (entry.paneTitle ?? entry.info.kindName) : entry.place
        return NSAttributedString(string: fallback, attributes: [.font: primaryFont, .foregroundColor: Theme.foreground])
    }

    /// With `twoLineCard: true` (`Needs you`, `Error`, and `Done` with message), renders a calm 2-line card:
    /// Line 1: mark + `workspace · tab` + compact age; Line 2: agent glyph + exact tool/ask/reply headline.
    /// With `twoLineCard: false` (Working / message-less Done / compact unit tests), keeps the 1-line layout.
    init(_ entry: AgentEntry, twoLineCard: Bool = false, onReply: (() -> Void)? = nil,
         onResolve: (() -> Void)? = nil, onMute: (() -> Void)? = nil) {
        self.isTwoLineCard = twoLineCard
        self.onReplyAction = onReply
        self.onResolveAction = onResolve
        self.onMuteAction = onMute
        mark = AgentMarkView(entry.info.mark ?? .working)
        super.init(closable: false)
        colorsOwnTitle = true
        layer?.cornerRadius = s(twoLineCard ? 6 : 5)
        if twoLineCard {
            cardEffectsLayer.masksToBounds = true
            cardEffectsLayer.cornerRadius = s(6)
            shimmerLayer.startPoint = CGPoint(x: 0, y: 0.25)
            shimmerLayer.endPoint = CGPoint(x: 1, y: 0.75)
            shimmerLayer.locations = [0, 0.35, 0.5, 0.65, 1]
            shimmerLayer.isHidden = true
            accentStripe.isHidden = true
            cardEffectsLayer.addSublayer(shimmerLayer)
            cardEffectsLayer.addSublayer(accentStripe)
            layer?.insertSublayer(cardEffectsLayer, at: 0)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(motionChanged),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        }
        label.font = NSFont.systemFont(ofSize: s(11.5), weight: twoLineCard ? .semibold : .medium)
        label.textColor = Theme.foreground
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(490), for: .horizontal)

        ageLabel.font = NSFont.monospacedDigitSystemFont(ofSize: s(10), weight: .regular)
        ageLabel.textColor = Theme.faintText
        ageLabel.alignment = .right
        ageLabel.setContentHuggingPriority(.required, for: .horizontal)
        ageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        ageLabel.isHidden = !twoLineCard

        summary.font = NSFont.systemFont(ofSize: s(twoLineCard ? 11 : 11.5))
        summary.textColor = twoLineCard ? Theme.secondaryText : Theme.dimText
        summary.lineBreakMode = .byTruncatingTail
        summary.maximumNumberOfLines = 1
        summary.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        kindGlyph.contentTintColor = Theme.dimText
        kindGlyph.imageScaling = .scaleProportionallyDown
        kindGlyph.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)

        for view in [mark, ageLabel, summary, kindGlyph, progressBar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let inset = MachineHeader.nameInset
        let markCenterX = MachineHeader.treeGuideX
        let barTrailing = progressBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-8))
        barTrailing.priority = NSLayoutConstraint.Priority(999)

        if twoLineCard {
            // Replace ChromeItem's centerY constraint on `label` with top-line placement.
            constraints.filter { $0.firstItem === label }.forEach { $0.isActive = false }
            glyphWidth = kindGlyph.widthAnchor.constraint(equalToConstant: s(11))
            NSLayoutConstraint.activate([
                mark.centerXAnchor.constraint(equalTo: leadingAnchor, constant: markCenterX),
                mark.centerYAnchor.constraint(equalTo: label.centerYAnchor),
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                label.topAnchor.constraint(equalTo: topAnchor, constant: s(5)),
                ageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-7)),
                ageLabel.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: ageLabel.leadingAnchor, constant: s(-5)),

                kindGlyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                kindGlyph.centerYAnchor.constraint(equalTo: summary.centerYAnchor),
                glyphWidth,
                kindGlyph.heightAnchor.constraint(equalToConstant: s(11)),
                summary.leadingAnchor.constraint(equalTo: kindGlyph.trailingAnchor, constant: s(4)),
                summary.topAnchor.constraint(equalTo: label.bottomAnchor, constant: s(2)),
                summary.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-7)),

                progressBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                barTrailing,
                progressBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: s(-1)),
                progressBar.heightAnchor.constraint(equalToConstant: ProgressBarView.height),
            ])
        } else {
            constraints.filter { $0.firstItem === label && $0.firstAttribute == .leading }.forEach { $0.constant = inset }
            glyphWidth = kindGlyph.widthAnchor.constraint(equalToConstant: Self.glyphSlot)
            glyphGaps = [summary.trailingAnchor.constraint(equalTo: kindGlyph.leadingAnchor, constant: s(-4)),
                         label.trailingAnchor.constraint(lessThanOrEqualTo: kindGlyph.leadingAnchor, constant: s(-4))]
            NSLayoutConstraint.activate(glyphGaps)
            titleShareConstraint = label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: Self.titleShare, constant: -inset)
            NSLayoutConstraint.activate([
                mark.centerXAnchor.constraint(equalTo: leadingAnchor, constant: markCenterX),
                mark.centerYAnchor.constraint(equalTo: centerYAnchor),
                summary.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: s(6)),
                summary.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
                kindGlyph.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-8)),
                kindGlyph.centerYAnchor.constraint(equalTo: centerYAnchor),
                glyphWidth,
                kindGlyph.heightAnchor.constraint(equalToConstant: Self.glyphSlot),
                progressBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                barTrailing,
                progressBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: s(-1)),
                progressBar.heightAnchor.constraint(equalToConstant: ProgressBarView.height),
            ])
        }

        let makeButton = { (symbol: String, name: String, tip: String, action: @escaping () -> Void) -> ClosureButton in
            let button = ClosureButton(title: "", action: action)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)?
                .withSymbolConfiguration(.init(pointSize: s(12), weight: .regular))
            button.isBordered = false
            button.contentTintColor = Theme.dimText
            button.toolTip = tip
            button.setAccessibilityLabel(name)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: s(20)).isActive = true
            button.heightAnchor.constraint(equalToConstant: s(20)).isActive = true
            return button
        }
        if onReply != nil {
            replyButton = makeButton("arrowshape.turn.up.left", "Reply or Inspect", "Reply or inspect this agent", { [weak self] in self?.onReplyAction?() })
        }
        if onMute != nil {
            mute = makeButton("bell.slash", "Mute", "Mute: don't bring this agent back until unmuted", { [weak self] in self?.onMuteAction?() })
        }
        if onResolve != nil {
            resolve = makeButton("checkmark.circle", "Resolve", "Resolve: hide it until it needs you again (on every device)", { [weak self] in self?.onResolveAction?() })
        }
        let buttons = [replyButton, mute, resolve].compactMap { $0 }
        if !buttons.isEmpty {
            let overlay = ActionsOverlay(buttons: buttons)
            overlay.alphaValue = 0
            overlay.translatesAutoresizingMaskIntoConstraints = false
            addSubview(overlay)
            NSLayoutConstraint.activate([
                overlay.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-2)),
                twoLineCard
                    ? overlay.centerYAnchor.constraint(equalTo: label.centerYAnchor)
                    : overlay.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            actions = overlay
            onHoverChanged = { [weak self] on in self?.showResolve(on, animated: true) }
        }

        configure(entry, onReply: onReply, onResolve: onResolve, onMute: onMute)
    }

    override func applyColors() {
        super.applyColors()
        guard isTwoLineCard else { return }
        let dark = effectiveAppearance.isDark
        let isUrgent = mark.mark == .needsYou || mark.mark == .error
        let fill: NSColor
        let border: NSColor
        switch mark.mark {
        case .needsYou:
            let frac: CGFloat = isHovering ? (dark ? 0.24 : 0.22) : (dark ? 0.16 : 0.15)
            let base = Theme.sidebar.usingColorSpace(.sRGB) ?? Theme.sidebar
            let tint = Theme.caution.usingColorSpace(.sRGB) ?? Theme.caution
            fill = base.blended(withFraction: frac, of: tint) ?? Theme.caution.withAlphaComponent(0.18)
            border = Theme.caution.withAlphaComponent(dark ? 0.78 : 0.82)
        case .error:
            let frac: CGFloat = isHovering ? (dark ? 0.25 : 0.22) : (dark ? 0.17 : 0.15)
            let base = Theme.sidebar.usingColorSpace(.sRGB) ?? Theme.sidebar
            let tint = Theme.danger.usingColorSpace(.sRGB) ?? Theme.danger
            fill = base.blended(withFraction: frac, of: tint) ?? Theme.danger.withAlphaComponent(0.18)
            border = Theme.danger.withAlphaComponent(dark ? 0.80 : 0.82)
        case .done, .working:
            fill = isHovering ? Theme.hover : Theme.hover.withAlphaComponent(dark ? 0.45 : 0.55)
            border = Theme.divider.withAlphaComponent(dark ? 0.45 : 0.55)
        }
        ageLabel.font = NSFont.monospacedDigitSystemFont(ofSize: s(10), weight: isUrgent ? .semibold : .regular)
        ageLabel.textColor = isUrgent ? mark.mark.color : Theme.faintText
        summary.textColor = isUrgent ? Theme.foreground.withAlphaComponent(0.94) : Theme.secondaryText
        kindGlyph.contentTintColor = isUrgent ? mark.mark.color : Theme.dimText

        layer?.backgroundColor = fill.cgColor
        if !showsCursor {
            layer?.borderWidth = isUrgent ? 1.25 : 1
            layer?.borderColor = border.cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        accentStripe.isHidden = !isUrgent
        if isUrgent {
            accentStripe.backgroundColor = mark.mark.color.cgColor
            let base = mark.mark.color
            let clear = base.withAlphaComponent(0).cgColor
            let mid = base.withAlphaComponent(dark ? 0.24 : 0.20).cgColor
            let peak = (dark ? NSColor.white : base).withAlphaComponent(dark ? 0.18 : 0.34).cgColor
            shimmerLayer.colors = [clear, mid, peak, mid, clear]
        }
        CATransaction.commit()
        updateUrgentEffects()
    }

    @objc private func motionChanged() { updateUrgentEffects() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateUrgentEffects()
    }

    override func layout() {
        super.layout()
        guard isTwoLineCard else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardEffectsLayer.frame = bounds
        cardEffectsLayer.cornerRadius = s(6)
        accentStripe.frame = CGRect(x: 0, y: 0, width: s(3), height: bounds.height)
        let shimmerW = max(s(72), bounds.width * 0.55)
        shimmerLayer.bounds = CGRect(x: 0, y: 0, width: shimmerW, height: bounds.height)
        shimmerLayer.position = CGPoint(x: -shimmerW, y: bounds.midY)
        CATransaction.commit()
        updateUrgentEffects()
    }

    private func updateUrgentEffects() {
        guard isTwoLineCard, let layer else { return }
        let isUrgent = mark.mark == .needsYou || mark.mark == .error
        let animate = isUrgent && window != nil && bounds.width > 0 && !AgentMarkView.reducesMotion()
        shimmerLayer.removeAnimation(forKey: Self.shimmerKey)
        layer.removeAnimation(forKey: Self.borderPulseKey)
        shimmerLayer.isHidden = !animate
        guard animate else { return }

        // Marquee shimmer sweep across the card with a brief calm beat between passes.
        let shimmerW = shimmerLayer.bounds.width
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -shimmerW * 0.6
        sweep.toValue = bounds.width + shimmerW * 0.6
        sweep.duration = 1.15
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let group = CAAnimationGroup()
        group.animations = [sweep]
        group.duration = 2.4
        group.repeatCount = .infinity
        group.isRemovedOnCompletion = false
        shimmerLayer.add(group, forKey: Self.shimmerKey)

        // Breathing luminous border pulse (skipped while keyboard focus ring is shown).
        if !showsCursor {
            withAppearance {
                let borderPulse = CABasicAnimation(keyPath: "borderColor")
                borderPulse.fromValue = mark.mark.color.withAlphaComponent(0.50).cgColor
                borderPulse.toValue = mark.mark.color.withAlphaComponent(1.0).cgColor
                borderPulse.duration = 1.2
                borderPulse.autoreverses = true
                borderPulse.repeatCount = .infinity
                borderPulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                borderPulse.isRemovedOnCompletion = false
                layer.add(borderPulse, forKey: Self.borderPulseKey)
            }
        }
    }

    /// Updates this row in place (used by `SidebarView`'s keyed diffing so unchanged rows aren't torn down).
    func configure(_ entry: AgentEntry, onReply: (() -> Void)? = nil,
                   onResolve: (() -> Void)? = nil, onMute: (() -> Void)? = nil) {
        onReplyAction = onReply
        onResolveAction = onResolve
        onMuteAction = onMute
        mark.mark = entry.info.mark ?? .working
        let formatted = Self.formattedPlace(for: entry, twoLineCard: isTwoLineCard)
        if label.attributedStringValue != formatted { label.attributedStringValue = formatted }
        let said = entry.info.inboxText ?? ""
        if isTwoLineCard {
            let line2 = said.isEmpty ? entry.info.kindName : said
            if summary.stringValue != line2 { summary.stringValue = line2 }
            summary.isHidden = false
            let age = entry.info.since.map { RelativeTime.compact(since: $0) } ?? ""
            if ageLabel.stringValue != age { ageLabel.stringValue = age }
            ageLabel.isHidden = age.isEmpty
        } else {
            if summary.stringValue != said { summary.stringValue = said }
            summary.isHidden = said.isEmpty
            titleShareConstraint?.isActive = !said.isEmpty
        }
        let desc = Self.description(entry)
        toolTip = desc
        setAccessibilityLabel(desc)
        kindGlyph.image = entry.info.kindImage(pointSize: s(isTwoLineCard ? 9.5 : 10))
        replyButton?.isHidden = onReply == nil
        mute?.isHidden = onMute == nil
        resolve?.isHidden = onResolve == nil
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitGlyph()
    }

    /// The glyph only in a row wide enough for it beside the title and the text (1-line mode).
    private func fitGlyph() {
        guard !isTwoLineCard, let glyphWidth else { return }
        let shows = bounds.width >= Self.glyphLeastRow
        guard kindGlyph.isHidden == shows || glyphWidth.constant != (shows ? Self.glyphSlot : 0) else { return }
        kindGlyph.isHidden = !shows
        glyphWidth.constant = shows ? Self.glyphSlot : 0
        glyphGaps.forEach { $0.constant = shows ? s(-4) : 0 }
    }

    /// Fades the hover actions (Mute and Resolve, with their backing) in or out together. Hidden only by
    /// alpha: they keep their place and stay reachable to accessibility (the row's menu has both too).
    func showResolve(_ visible: Bool, animated: Bool) {
        guard let actions else { return }
        let alpha: CGFloat = visible ? 1 : 0
        guard animated, window != nil else { return actions.alphaValue = alpha }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fade
            actions.animator().alphaValue = alpha
        }
    }
}


/// The hover actions on an agent row: buttons on a backing in the row's hover colour, whose leading edge
/// fades in over a few points so whatever it covers (the end of the row's text) disappears smoothly.
final class ActionsOverlay: NSView {
    static var fadeWidth: CGFloat { s(12) }
    private let fade = CAGradientLayer()

    init(buttons: [NSView]) {
        super.init(frame: .zero)
        wantsLayer = true
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = s(2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let solid = NSView()
        solid.wantsLayer = true
        solid.layer?.backgroundColor = Theme.hover.cgColor
        solid.layer?.cornerRadius = s(4)
        solid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(solid)
        addSubview(stack)
        fade.colors = [Theme.hover.withAlphaComponent(0).cgColor, Theme.hover.cgColor]
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.addSublayer(fade)
        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: s(-2)),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: s(2)),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: s(-2)),
            solid.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: s(-2)),
            solid.trailingAnchor.constraint(equalTo: trailingAnchor),
            solid.topAnchor.constraint(equalTo: topAnchor),
            solid.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.fadeWidth + 2),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = CGRect(x: 0, y: 0, width: Self.fadeWidth, height: bounds.height)
        CATransaction.commit()
    }
}

/// Mac adapter over ClothoKit's shared `AlertSummaryHold` (`PaneKey` <-> `AlertPaneKey`).
@MainActor
final class SummaryHold {
    private let core: AlertSummaryHold

    var dropped: (PaneKey) -> Void = { _ in } {
        didSet { core.onDrop = { [weak self] key in self?.dropped(PaneKey(machine: key.machine, pane: key.pane)) } }
    }
    var wait: TimeInterval {
        get { core.wait }
        set { core.wait = newValue }
    }

    init(current: @escaping (PaneKey) -> AgentInfo?, post: @escaping (PaneKey, AgentInfo) -> Void) {
        core = AlertSummaryHold(
            current: { current(PaneKey(machine: $0.machine, pane: $0.pane)) },
            post: { post(PaneKey(machine: $0.machine, pane: $0.pane), $1) }
        )
        let override = UserDefaults.standard.double(forKey: "SummaryWait")
        if override > 0 { core.wait = override }
    }

    var isHolding: Bool { core.isHolding }
    func isHolding(_ key: PaneKey) -> Bool { core.isHolding(AlertPaneKey(machine: key.machine, pane: key.pane)) }
    func hold(_ key: PaneKey, state: AgentInfo.State) { core.hold(AlertPaneKey(machine: key.machine, pane: key.pane), state: state) }
    func agentChanged(_ key: PaneKey, to info: AgentInfo?) { core.agentChanged(AlertPaneKey(machine: key.machine, pane: key.pane), to: info) }
    func resolve(_ key: PaneKey) { core.resolve(AlertPaneKey(machine: key.machine, pane: key.pane)) }
    func release(_ key: PaneKey) { core.release(AlertPaneKey(machine: key.machine, pane: key.pane)) }
}
