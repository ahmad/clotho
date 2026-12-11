import AppKit
import ClothoKit

// The pane the user is looking at takes this Mac's size (`pane.focus`, clothod 0.1.28): when an iPhone
// had shrunk it, coming back to it here makes it full size again. Typing doesn't pick the size, so the
// app says so whenever a pane really gets the user's focus: it takes the keyboard in the key window,
// the window becomes key or the app active with it focused, the user clicks into it, or a tab switch
// focuses it. One action can set off several of those at once (a click that activates the app makes the
// window key and the terminal first responder), so they're coalesced into one call per run loop turn,
// and a repeat for the same pane right after is dropped.
//
// The keyboard also follows the daemon's focus when the user did nothing (another device focused a pane,
// a pane exited). That isn't the user's focus, and clothod reads `pane.focus` as the user being at the
// Mac (0.1.31 holds phone pushes back for it), so such a change is made `quietly`: no note. The pane is
// owed its `pane.focus` until the user next does something in the window. Its terminal's focus-in report
// was held back the same way, and is paid with it.

/// Coalesces "a pane may have the user's focus now" into one `focusPane` per action.
@MainActor
final class PaneFocusReporter {
    /// The pane that has the user's focus right now, if any: the key window's terminal in the active app.
    var current: () -> PaneKey?
    /// Sends `pane.focus` for it.
    var send: (PaneKey, String) -> Void
    var now: () -> Date = Date.init
    /// The same pane again within this long is the same action.
    static let repeatInterval: TimeInterval = 0.3

    private var scheduled: String?
    /// Inside `quietly`: notes are dropped.
    private var quiet = false
    /// A pane took the keyboard quietly and hasn't had its `pane.focus`.
    private(set) var owed = false
    /// What else that pane is owed, paid with its `pane.focus`: the terminal's focus-in report.
    private var owedExtra: (() -> Void)?
    private var last: (key: PaneKey, at: Date)?
    private(set) var sent = 0

    init(current: @escaping () -> PaneKey?, send: @escaping (PaneKey, String) -> Void) {
        self.current = current
        self.send = send
    }

    /// Something happened that may have given a pane the user's focus; `reason` is for the log.
    func note(_ reason: String) {
        guard !quiet else { return }
        owed = false
        // The terminal checks it still has the focus: the note may be for another pane the user went to.
        if let pay = owedExtra {
            owedExtra = nil
            pay()
        }
        guard scheduled == nil else { return }
        scheduled = reason
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.flush() } }
    }

    /// Sends for the noted actions now (the run loop does it; tests call it directly).
    func flush() {
        guard let reason = scheduled else { return }
        scheduled = nil
        guard let key = current() else { return }
        let at = now()
        if let last, last.key == key, at.timeIntervalSince(last.at) < Self.repeatInterval { return }
        last = (key, at)
        sent += 1
        send(key, reason)
    }

    /// The user left (the window resigned key, the app went to the background): the next focus is a
    /// new action even for the same pane. Coming back notes it, so nothing stays owed.
    func forget() {
        last = nil
        owed = false
        // The terminal reported focus-out as the window left, and reports focus-in itself on the way back.
        owedExtra = nil
    }

    /// Runs a focus change the user didn't ask for: the notes it sets off are dropped, and the pane is
    /// owed one. `pay` runs with the owed note, for what else was held back.
    func quietly(_ body: () -> Void, pay: (() -> Void)? = nil) {
        let was = quiet
        quiet = true
        body()
        quiet = was
        owed = true
        owedExtra = pay
    }

    /// The user typed in the window: a pane that took the keyboard quietly gets its `pane.focus` now, and
    /// its app the focus-in report.
    func userActed() {
        if owed { note("the user is back at the pane") }
    }
}

extension AppDelegate {
    /// The pane with the user's focus: the first responder of the key window, while the app is active.
    var userFocusedPane: PaneKey? {
        guard NSApp.isActive, window.isKeyWindow, let terminal = window.firstResponder as? PaneTerminalView,
              connections[terminal.machine]?.store.state.pane(terminal.paneID) != nil else { return nil }
        return PaneKey(machine: terminal.machine, pane: terminal.paneID)
    }

    func installPaneFocusReporting() {
        let reporter = PaneFocusReporter(current: { [weak self] in self?.userFocusedPane }) { [weak self] key, reason in
            guard let store = self?.connections[key.machine]?.store else { return }
            if UserDefaults.standard.bool(forKey: "LogModel") || UserDefaults.standard.bool(forKey: "TraceFocus") {
                log("pane.focus \(key.pane) on \(key.machine): \(reason)")
            }
            Task { @MainActor in
                do { try await store.focusPane(key.pane) } catch { log("pane.focus \(key.pane) on \(key.machine) failed: \(error)") }
            }
            UserPresence.shared?.check()
        }
        paneFocusReporter = reporter
        installUserPresence()
        let center = NotificationCenter.default
        let notes: [(Notification.Name, AnyObject?, String, Bool)] = [
            (NSWindow.didBecomeKeyNotification, window, "window became key", false),
            (NSApplication.didBecomeActiveNotification, NSApp, "app became active", false),
            (NSWindow.didResignKeyNotification, window, "", true),
            (NSApplication.didResignActiveNotification, NSApp, "", true),
        ]
        for (name, object, reason, leaving) in notes {
            paneFocusObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak reporter] _ in
                MainActor.assumeIsolated {
                    if leaving {
                        reporter?.forget()
                        UserPresence.shared?.check()
                    } else {
                        // The user brought the app forward: a focus change right after is theirs.
                        UserAction.cameForward()
                        reporter?.note(reason)
                        UserPresence.shared?.check()
                    }
                }
            })
        }
        // A click into the pane that already has the keyboard (the user is back from the phone).
        paneFocusClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self, weak reporter] event in
            if let self, event.window === window, let hit = window.contentView?.hitTest(event.locationInWindow),
               hit is PaneTerminalView || hit.enclosingPaneTerminal != nil {
                reporter?.note("click")
            }
            return event
        }
    }
}

private extension NSView {
    var enclosingPaneTerminal: PaneTerminalView? {
        var view = superview
        while let current = view {
            if let terminal = current as? PaneTerminalView { return terminal }
            view = current.superview
        }
        return nil
    }
}
