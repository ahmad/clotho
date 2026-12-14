import AppKit
import ClothoKit

// The Overview in the window (View ▸ Overview, ⌘O, "> Show Overview"): every agent's card, over all of
// the window under the window buttons. The view is OverviewView.swift and its model OverviewModel.swift.
//
// It covers the sidebar, the tab bar, the panes and the inspector, and the rule for what is covered is the
// centre diff's, made general (ChangesDiffView.swift): nothing under it acts or takes the keyboard.
//
// Peeks: while it shows and the window can be seen, each machine with `peek` (clothod 0.1.32) is asked for
// the last lines of the panes whose cards are on screen. Nothing is asked once it closes, or while the
// window is minimised, the app is hidden or the window is fully covered. Each machine's requests go on
// their own: one that doesn't answer holds up no other.

extension AppDelegate {
    var isOverviewShown: Bool { overview?.isHidden == false && !overviewClosing }

    /// Builds the Overview, hidden, in the window's content. The caller pins it and puts the window
    /// buttons back above it.
    func makeOverview() -> OverviewView {
        let view = OverviewView(frame: .zero)
        view.isHidden = true
        view.translatesAutoresizingMaskIntoConstraints = false
        view.onClose = { [weak self] in self?.closeOverview() }
        view.onOpen = { [weak self] key in self?.overviewOpen(key) }
        view.onOpenBeside = { [weak self] key in self?.overviewOpenBeside(key) }
        view.onResolve = { [weak self] key in self?.resolveAgent(machine: key.machine, pane: key.pane) }
        view.onMute = { [weak self] key, muted in self?.muteAgent(machine: key.machine, pane: key.pane, muted: muted) }
        view.onResolveAllDone = { [weak self] keys in
            guard let self else { return }
            for key in keys { resolveAgent(machine: key.machine, pane: key.pane) }
        }
        view.onQuickLookChange = { [weak self] key in
            guard let self else { return }
            refreshOverviewQuickLook(for: key, fetchFiles: true)
            syncOverviewPeeks()
        }
        view.quickLookDrawer.onOpenPane = { [weak self] key in self?.overviewOpen(key) }
        view.quickLookDrawer.onDecide = { [weak self] key, requestID, decision, message in
            self?.decide(machine: key.machine, pane: key.pane, request: requestID, decision, message: message)
        }
        view.quickLookDrawer.onAnswer = { [weak self] key, requestID, answers in
            self?.decide(machine: key.machine, pane: key.pane, request: requestID, .allow, answers: answers)
        }
        view.quickLookDrawer.onReply = { [weak self] key, text in
            self?.reply(machine: key.machine, pane: key.pane, text: text, keys: ["enter"])
        }
        view.quickLookDrawer.onAnswerQuestion = { [weak self] key, target, answer in
            self?.answerQuestion(machine: key.machine, pane: key.pane, target: target, answer)
        }
        view.quickLookDrawer.onOpenChangedFile = { [weak self] key, file, group in
            self?.overviewOpenChangedFile(key: key, file: file, group: group)
        }
        view.onFilterChange = { [weak self] in self?.syncOverviewPeeks() }
        view.onTick = { [weak self] in
            guard let self, isOverviewShown else { return }
            updateOverview(agents: agentEntries(monitoredOnly: false))
        }
        container.addSubview(view)
        overview = view
        // The window going out of sight, or coming back: the peeks stop, or start again.
        let center = NotificationCenter.default
        let windowNames = [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification]
        let appNames = [NSApplication.didHideNotification, NSApplication.didUnhideNotification]
        for (names, object) in [(windowNames, window as AnyObject), (appNames, NSApp as AnyObject)] {
            for name in names {
                overviewSeenObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.overviewSeenChanged() }
                })
            }
        }
        return view
    }

    /// View ▸ Overview (⌘O): shows it, or goes back.
    @objc func toggleOverview(_ sender: Any?) {
        log("overview: \(isOverviewShown ? "hide" : "show") (\(Self.describeTrigger(sender)))")
        if isOverviewShown { closeOverview() } else { showOverview() }
    }

    /// Shows the Overview over the window and gives it the keyboard. Nothing under it changes: the focus
    /// stays where it is, and the centre diff, if up, stays up underneath.
    func showOverview() {
        guard let overview else { return }
        overviewClosing = false
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && NSClassFromString("XCTestCase") == nil
        if !isOverviewShown {
            overview.alphaValue = animate ? 0 : 1
            overview.isHidden = false
            overview.didShow()
            updateCoveredAccessibility()
            if animate {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    overview.animator().alphaValue = 1
                }
            }
        }
        updateOverview(agents: agentEntries(monitoredOnly: false))
        window.contentView?.layoutSubtreeIfNeeded()
        // The command bar, the shortcuts card or the file browser, when one is up, is above it and keeps
        // the keyboard; it gives it to the Overview when it closes (`returnKeyboardToPanes`).
        if quickOpen == nil, shortcutsOverlay == nil, fileBrowser == nil { _ = window.makeFirstResponder(overview) }
    }

    /// Back to the window (Back, Esc, ⌘O, ⌘W, or a command for what it covers). The peeks end, what was
    /// covered is uncovered, and the keyboard goes back to where it came from: the centre diff if that is
    /// up, else the focused pane's terminal. `restoreKeyboard` false leaves the keyboard to the caller.
    func closeOverview(restoreKeyboard: Bool = true) {
        guard isOverviewShown else { return }
        // Something above it (the command bar, a sheet's field) may hold the keyboard: it keeps it.
        let hadKeyboard = overview.hasKeyboard || window.firstResponder == nil || window.firstResponder === window
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && NSClassFromString("XCTestCase") == nil
        let keepSecondary = !activeSecondaryOverviews.isEmpty
        if !keepSecondary {
            endOverviewPeeks()
            overviewQuickLookFiles.removeAll()
            overviewQuickLookGitSnapshot.removeAll()
            overviewQuickLookInFlight.removeAll()
        } else {
            overview.clearPeeks()
        }
        overview.didHide()
        if animate {
            overviewClosing = true
            if keepSecondary { syncOverviewPeeks() }
            updateCoveredAccessibility()
            if restoreKeyboard, hadKeyboard { returnKeyboardToPanes() }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                overview.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.overviewClosing else { return }
                    self.overviewClosing = false
                    self.overview.isHidden = true
                    self.overview.alphaValue = 1
                }
            })
        } else {
            overviewClosing = false
            overview.isHidden = true
            overview.alphaValue = 1
            if keepSecondary { syncOverviewPeeks() }
            updateCoveredAccessibility()
            if restoreKeyboard, hadKeyboard { returnKeyboardToPanes() }
        }
    }

    /// The cards, from every connected machine's agents (`agentEntries(monitoredOnly: false)`: the
    /// Overview is of every machine, whatever its "monitor agents" switch says). Every sync while it shows.
    func updateOverview(agents: [AgentEntry]) {
        guard isOverviewShown else { return }
        var source = OverviewSource()
        for (key, session) in connections {
            source.features[key] = session.store.features
            for pane in session.store.state.panes {
                if let git = pane.git { source.git[PaneKey(machine: key, pane: pane.id)] = git }
            }
        }
        overview.update(lanes: OverviewModel.lanes(agents, source: source))
        overview.setProgress(agentProgress(agents))
        if let qlKey = overview.quickLookKey {
            refreshOverviewQuickLook(for: qlKey, fetchFiles: false)
        }
        syncOverviewPeeks()
    }

    /// Open secondary Overview windows (e.g. on a second monitor).
    var activeSecondaryOverviews: [OverviewView] {
        secondaryWindows.compactMap { $0.mode == .overview ? $0.overviewView : nil }
    }

    private var visibleSecondaryOverviews: [OverviewView] {
        secondaryWindows.compactMap { controller in
            guard controller.mode == .overview, let win = controller.window, Self.windowIsSeen(win) else { return nil }
            return controller.overviewView
        }
    }

    var hasAnyOverviewShown: Bool { isOverviewShown || !activeSecondaryOverviews.isEmpty }

    /// Populates the Spacebar Quick Look drawer for `key` in `targetOverview` (defaulting to the primary Overview).
    /// Fetches `git.changes` only when opening/switching (`fetchFiles: true`) or when `pane.git` changes,
    /// guarding against duplicate in-flight requests and never re-fetching recursively from completion.
    func refreshOverviewQuickLook(for key: PaneKey?, in targetOverview: OverviewView? = nil, fetchFiles: Bool = false) {
        guard let target = targetOverview ?? overview,
              let key, let card = target.shownCards.first(where: { $0.key == key }) else { return }
        let store = connections[key.machine]?.store
        let pane = store?.state.pane(key.pane)
        if pane?.git == nil {
            overviewQuickLookFiles[key] = nil
            overviewQuickLookGitSnapshot[key] = nil
        }
        var detail = OverviewQuickLookDetail(
            card: card,
            agent: pane?.agent,
            canDecide: store?.features.contains(.agentDecide) == true,
            canReply: store?.features.contains(.paneKeys) == true,
            peekLines: overviewPeekLines[key] ?? [],
            changedFiles: overviewQuickLookFiles[key] ?? []
        )
        if let agent = pane?.agent, agent.holdsPickerQuestion {
            detail.answerPolicy = agentAnswers.policy(for: agent, machine: key.machine, pane: key.pane,
                                                      canAnswer: canAnswerQuestions(on: key.machine),
                                                      steps: canAnswerSteps(on: key.machine))
            detail.answerSending = agentAnswers.isSending(for: key)
            detail.answerFailure = agentAnswers.failure(for: key)
        }
        target.quickLookDrawer.update(detail)

        guard let git = pane?.git,
              store?.features.contains(.gitChanges) == true,
              let backend = store?.backend else { return }
        let needsFetch = (fetchFiles && overviewQuickLookFiles[key] == nil)
            || (overviewQuickLookGitSnapshot[key] != git)
        guard needsFetch, !overviewQuickLookInFlight.contains(key) else { return }

        overviewQuickLookInFlight.insert(key)
        overviewQuickLookGitSnapshot[key] = git
        Task { @MainActor [weak self] in
            defer { self?.overviewQuickLookInFlight.remove(key) }
            guard let self, let result = try? await backend.gitChanges(key.pane, limit: nil) else { return }
            var entries: [OverviewQuickLookFile] = []
            var seen = Set<String>()
            for file in result.uncommitted.files where seen.insert(file.path).inserted {
                entries.append(OverviewQuickLookFile(file: file, group: .uncommitted))
            }
            for file in result.branchChanges?.files ?? [] where seen.insert(file.path).inserted {
                entries.append(OverviewQuickLookFile(file: file, group: .branch))
            }
            overviewQuickLookFiles[key] = entries
            if isOverviewShown, overview.quickLookKey == key {
                refreshOverviewQuickLook(for: key, in: overview, fetchFiles: false)
            }
            for sec in activeSecondaryOverviews where sec.quickLookKey == key {
                refreshOverviewQuickLook(for: key, in: sec, fetchFiles: false)
            }
        }
    }

    func overviewOpenChangedFile(key: PaneKey, file: GitChangedFile, group: GitChangeGroup) {
        overviewOpen(key)
        showInspector(.changes, takeKeyboard: false)
        changesModel.select(file, group: group)
        openChangesDiff()
    }

    // MARK: Opening

    /// Return, a double-click, the menu's Open: the agent's pane, in view.
    func overviewOpen(_ key: PaneKey) {
        // Closed here, not by the focus moving: opening the pane that is already focused moves nothing.
        closeOverview(restoreKeyboard: false)
        openAgent(machine: key.machine, pane: key.pane)
        // Nothing moved (it was the focused pane), so no sync gave the keyboard to anything.
        let responder = window.firstResponder
        if responder == nil || responder === window || responder === overview || (responder as? NSView)?.isDescendant(of: overview) == true {
            returnKeyboardToPanes()
        }
    }

    static let besideOtherMachine = "Open Beside works within one machine"
    static let besideSameTab = "Already in this Tab"
    static let besideUnsupported = "Open Beside needs a newer clothod on this machine"
    static let besideNoPane = "No pane to open beside"
    static let besideNoTab = "This agent\u{2019}s pane is in no Tab"
    /// The fallback when no named reason applies and the daemon can move panes.
    static let besideCant = "Can\u{2019}t open beside here"

    /// Why Open Beside can't act, by what is missing: the machine in common, a pane focused under the
    /// Overview, a Tab the agent's pane is in, another Tab than the focused one. Only with all of those
    /// is it the daemon's doing (its hello has no `pane.move`).
    static func besideRefusal(sameMachine: Bool, hasPane: Bool, tab: TabID?, focusedTab: TabID?, canMovePanes: Bool) -> String {
        if !sameMachine { return besideOtherMachine }
        if !hasPane { return besideNoPane }
        guard let tab else { return besideNoTab }
        if tab == focusedTab { return besideSameTab }
        // With a daemon that moves panes nothing above is left to refuse it: a neutral line, not a named reason.
        return canMovePanes ? besideCant : besideUnsupported
    }

    /// ⌘↩: the agent's whole Tab moves beside the pane that is focused under the Overview, by the command
    /// bar's rule (`canOpenBeside`): the same machine, a daemon with `pane.move`, another Tab. Otherwise
    /// a beep and a line saying why, and the Overview stays.
    func overviewOpenBeside(_ key: PaneKey) {
        let origin = (machine: focusedMachine, pane: store.focusedPane?.id, tab: store.focusedTab?.id)
        let context = commandBarContext(.agent(machine: key.machine, pane: key.pane), origin: origin)
        guard context.canOpenBeside, let tab = context.tab, let pane = origin.pane, let store = connections[key.machine]?.store else {
            let why = Self.besideRefusal(sameMachine: key.machine == origin.machine, hasPane: origin.pane != nil, tab: context.tab, focusedTab: origin.tab,
                                         canMovePanes: connections[key.machine]?.store.hello?.features.contains(.paneMove) == true)
            log("overview: no open beside for \(key.machine)/\(key.pane): \(why)")
            OverviewView.beep()
            overview.showNote(why)
            return
        }
        openBeside(tab: tab, beside: pane, in: store)
    }

    // MARK: Peeks

    /// Whether anyone can see the window: it isn't minimised, the app isn't hidden, and some of it is on
    /// screen (not fully covered, not on another Space, the display not asleep). Tests set their own.
    static var windowIsSeen: @MainActor (NSWindow) -> Bool = AppDelegate.windowIsOnScreen
    static let windowIsOnScreen: @MainActor (NSWindow) -> Bool = { window in
        !NSApp.isHidden && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// The window was minimised, hidden or covered, or is back: with the Overview left up, the peeks end
    /// while nobody can see it and start again when someone can.
    func overviewSeenChanged() {
        guard isOverviewShown else { return }
        let seen = Self.windowIsSeen(window)
        if seen == overviewPeeks.isEmpty { log("overview: the window is \(seen ? "seen again" : "out of sight")") }
        syncOverviewPeeks()
    }

    /// Each machine's peek subscription follows the cards on screen: sent when the panes change (a new
    /// card, one gone, the filter) or the daemon is another instance (its old lines are dropped), and
    /// ended when no card of the machine is left or the machine is gone. All of them end while the window
    /// can't be seen; the next sync that finds it seen (`overviewSeenChanged`, or the Overview's tick)
    /// sends them again.
    func syncOverviewPeeks() {
        var visibleViews: [OverviewView] = []
        if isOverviewShown, Self.windowIsSeen(window) { visibleViews.append(overview) }
        visibleViews.append(contentsOf: visibleSecondaryOverviews)
        guard !visibleViews.isEmpty else {
            if !overviewPeeks.isEmpty { endOverviewPeeks() }
            return
        }
        var cards: [OverviewCard] = []
        var seenKeys = Set<PaneKey>()
        for view in visibleViews {
            for card in view.shownCards where seenKeys.insert(card.key).inserted {
                cards.append(card)
            }
        }
        let wanted = OverviewModel.peekWanted(cards: cards)
        let quickLookMachines = Set(visibleViews.compactMap { $0.quickLookKey?.machine })
        for (machine, panes) in wanted {
            guard let store = connections[machine]?.store else { continue }
            let instance = store.hello?.instance
            let requestedLines = quickLookMachines.contains(machine) ? PeekLines.detailRequested : PeekLines.requested
            if let sent = overviewPeeks[machine] {
                guard sent.panes != panes || sent.instance != instance || sent.lines != requestedLines else { continue }
                // Another instance: what the old one sent is of other panes' screens.
                if sent.instance != instance { dropOverviewPeekLines(machine: machine, keeping: []) }
            }
            overviewPeeks[machine] = (panes, instance, requestedLines)
            dropOverviewPeekLines(machine: machine, keeping: Set(panes))
            let backend = store.backend
            sendOverviewPeek(machine) {
                // The lines come as `peek` events (`overviewPeek`), never from this reply.
                do { _ = try await backend.peekSubscribe(panes: panes, lines: requestedLines) } catch {
                    log("overview: peek.subscribe on \(machine) failed: \(error.localizedDescription)")
                }
            }
        }
        for machine in Array(overviewPeeks.keys) where wanted[machine] == nil { endOverviewPeek(machine) }
    }

    /// Sends a peek request after the ones sent to the same machine before it have been answered, so a
    /// later subscription is never overtaken by an earlier one. Each machine has its own line: one that
    /// doesn't answer (a request has no timeout) holds up only itself.
    private func sendOverviewPeek(_ machine: MachineKey, _ request: @escaping @MainActor () async -> Void) {
        let before = overviewPeekRequests[machine]?.task
        overviewPeekSerial += 1
        let serial = overviewPeekSerial
        let task = Task { @MainActor [weak self] in
            await before?.value
            await request()
            // The last of its line: nothing is kept for a machine with nothing on its way.
            if let self, overviewPeekRequests[machine]?.serial == serial { overviewPeekRequests[machine] = nil }
        }
        overviewPeekRequests[machine] = (serial, task)
    }

    /// Ends one machine's subscription and forgets its lines.
    private func endOverviewPeek(_ machine: MachineKey) {
        overviewPeeks[machine] = nil
        dropOverviewPeekLines(machine: machine, keeping: [])
        guard let backend = connections[machine]?.store.backend else { return }
        sendOverviewPeek(machine) {
            do { try await backend.peekUnsubscribe() } catch {
                log("overview: peek.unsubscribe on \(machine) failed: \(error.localizedDescription)")
            }
        }
    }

    /// The Overview closes, or its window goes out of sight: nothing is asked of any daemon for a view
    /// nobody sees.
    private func endOverviewPeeks() {
        for machine in Array(overviewPeeks.keys) { endOverviewPeek(machine) }
        overviewPeekLines.removeAll()
        overview.clearPeeks()
        for sec in activeSecondaryOverviews { sec.clearPeeks() }
    }

    private func dropOverviewPeekLines(machine: MachineKey, keeping panes: Set<PaneID>) {
        for key in Array(overviewPeekLines.keys) where key.machine == machine && !panes.contains(key.pane) {
            overviewPeekLines[key] = nil
            overview.setPeek(key, lines: [])
            for sec in activeSecondaryOverviews { sec.setPeek(key, lines: []) }
        }
    }

    /// A `peek` event: the last lines of a pane's screen. Kept as sent; the card shows the two rows worth
    /// showing (`PeekLines.pick`: no input box, no empty prompt).
    func overviewPeek(machine: MachineKey, pane: PaneID, lines: [String]) {
        // One still on its way from a subscription since replaced.
        guard hasAnyOverviewShown, overviewPeeks[machine]?.panes.contains(pane) == true else { return }
        let key = PaneKey(machine: machine, pane: pane)
        guard overviewPeekLines[key] != lines else { return }
        overviewPeekLines[key] = lines
        let picked = PeekLines.pick(lines)
        overview.setPeek(key, lines: picked)
        if isOverviewShown, overview.quickLookKey == key {
            refreshOverviewQuickLook(for: key, in: overview, fetchFiles: false)
        }
        for sec in activeSecondaryOverviews {
            sec.setPeek(key, lines: picked)
            if sec.quickLookKey == key {
                refreshOverviewQuickLook(for: key, in: sec, fetchFiles: false)
            }
        }
    }
}
