import AppKit
import Carbon.HIToolbox
import ClothoKit

// Persistent macOS Menu Bar Command Center (`NSStatusItem` + `NSPopover`) with optional
// Carbon `RegisterEventHotKey` global summon (zero Accessibility permissions needed) and
// "Keep running in Menu Bar when window closes" support.

/// User-configurable global summon hotkey presets (Carbon `RegisterEventHotKey`, zero Accessibility prompt).
enum GlobalHotKeyPreset: String, CaseIterable, Sendable {
    case off
    case controlOptionSpace
    case optionCommandSpace
    case controlShiftC

    static let defaultsKey = "GlobalSummonHotKey"
    static var current: GlobalHotKeyPreset {
        GlobalHotKeyPreset(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .off
    }

    var title: String {
        switch self {
        case .off: return "Off"
        case .controlOptionSpace: return "⌃⌥Space"
        case .optionCommandSpace: return "⌥⌘Space"
        case .controlShiftC: return "⌃⇧C"
        }
    }

    var carbonSpec: (keyCode: UInt32, modifiers: UInt32)? {
        switch self {
        case .off: return nil
        case .controlOptionSpace: return (UInt32(kVK_Space), UInt32(controlKey | optionKey))
        case .optionCommandSpace: return (UInt32(kVK_Space), UInt32(optionKey | cmdKey))
        case .controlShiftC: return (UInt32(kVK_ANSI_C), UInt32(controlKey | shiftKey))
        }
    }
}

/// Thin Carbon `RegisterEventHotKey` wrapper (works across all macOS Spaces and full-screen apps
/// with zero Accessibility prompt).
@MainActor
final class GlobalHotKey {
    static let signature: OSType = 0x434C5448 // 'CLTH'
    private static var activeCallback: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    func register(preset: GlobalHotKeyPreset, onTrigger: @escaping () -> Void) {
        unregister()
        guard let spec = preset.carbonSpec else { return }
        Self.activeCallback = onTrigger

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handler: EventHandlerUPP = { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalHotKey.signature, hotKeyID.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { GlobalHotKey.activeCallback?() }
            }
            return noErr
        }
        var installed: EventHandlerRef?
        guard InstallEventHandler(GetApplicationEventTarget(), handler, 1, &eventType, nil, &installed) == noErr else { return }
        handlerRef = installed

        let id = EventHotKeyID(signature: Self.signature, id: 1)
        var ref: EventHotKeyRef?
        if RegisterEventHotKey(spec.keyCode, spec.modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr {
            hotKeyRef = ref
        }
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        if let handlerRef { RemoveEventHandler(handlerRef) }
        handlerRef = nil
        Self.activeCallback = nil
    }
}

@MainActor
final class MenuBarController: NSObject {
    static let enabledKey = "MenuBarEnabled"
    static let keepRunningKey = "KeepRunningInMenuBar"

    weak var app: AppDelegate?
    private(set) var statusItem: NSStatusItem?
    let popover = NSPopover()
    let popoverController: TriagePopoverController
    private let globalHotKey = GlobalHotKey()

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil {
                return Bundle.main.bundleURL.pathExtension == "app"
            }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
        }
    }

    static var keepsRunningWhenWindowClosed: Bool {
        get { isEnabled && UserDefaults.standard.bool(forKey: keepRunningKey) }
        set { UserDefaults.standard.set(newValue, forKey: keepRunningKey) }
    }

    static var hotKeyPreset: GlobalHotKeyPreset {
        get { GlobalHotKeyPreset.current }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: GlobalHotKeyPreset.defaultsKey) }
    }

    func refreshVisibility() { applyConfiguration() }
    func applyHotKey() { applyConfiguration() }

    init(app: AppDelegate) {
        self.app = app
        self.popoverController = TriagePopoverController(app: app)
        super.init()
        popover.contentViewController = popoverController
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 372, height: 420)
    }

    func applyConfiguration() {
        if Self.isEnabled {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                item.button?.target = self
                item.button?.action = #selector(togglePopover(_:))
                item.button?.toolTip = "Clotho Command Center"
                statusItem = item
            }
            update(entries: app?.agentEntries(monitoredOnly: false) ?? [])
            if Bundle.main.bundleURL.pathExtension == "app" {
                globalHotKey.register(preset: GlobalHotKeyPreset.current) { [weak self] in
                    self?.togglePopover(nil)
                }
            }
        } else {
            closePopover()
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            globalHotKey.unregister()
        }
    }

    func stop() {
        closePopover()
        globalHotKey.unregister()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    /// Computes minimal live status-bar text & symbol (testable without NSStatusBar UI).
    static func statusPresentation(entries: [AgentEntry], paused: Bool = false) -> (symbol: String, title: String, isUrgent: Bool) {
        if paused { return ("bell.slash.fill", "", false) }
        let tier1Count = AlertCoordinator.badgeCount(of: entries.map(\.info))
        if tier1Count > 0 {
            return ("hand.raised.fill", " \(tier1Count)", true)
        }
        let workingCount = entries.filter { $0.info.activeStatusGroup == .working }.count
        if workingCount > 0 {
            return ("circle.inset.filled", "", false)
        }
        return ("terminal", "", false)
    }

    func update(entries: [AgentEntry]) {
        let paused = app?.globalAlertsPausedUntil.map { $0 > Date() } ?? false
        if let button = statusItem?.button {
            let presentation = Self.statusPresentation(entries: entries, paused: paused)
            let img = NSImage(systemSymbolName: presentation.symbol, accessibilityDescription: "Clotho")
            img?.isTemplate = !presentation.isUrgent
            button.image = img
            button.contentTintColor = presentation.isUrgent ? Theme.caution : nil
            button.title = presentation.title
        }
        if popover.isShown {
            popoverController.reload()
        }
    }

    @objc func togglePopover(_ sender: Any?) {
        if popover.isShown {
            closePopover()
            return
        }
        guard let button = statusItem?.button else { return }
        popoverController.reload()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func closePopover() {
        if popover.isShown { popover.performClose(nil) }
    }
}

extension AppDelegate {
    var globalAlertsPausedUntil: Date? {
        get {
            let ts = UserDefaults.standard.double(forKey: "GlobalAlertsPausedUntil")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: "GlobalAlertsPausedUntil")
            } else {
                UserDefaults.standard.removeObject(forKey: "GlobalAlertsPausedUntil")
            }
        }
    }

    var areAlertsGloballyPaused: Bool {
        globalAlertsPausedUntil.map { $0 > Date() } ?? false
    }

    func pauseAllAlerts(minutes: Int) {
        let until = Date().addingTimeInterval(TimeInterval(minutes * 60))
        globalAlertsPausedUntil = until
        for (key, session) in connections where session.store.features.contains(.alertsV2) {
            snoozeNotify(scope: .machine, id: nil, on: key, minutes: minutes)
        }
        menuBarController?.update(entries: agentEntries(monitoredOnly: false))
        settingsWindow?.reload()
    }

    func resumeAllAlerts() {
        globalAlertsPausedUntil = nil
        for (key, session) in connections where session.store.features.contains(.alertsV2) {
            setNotifyPolicy(scope: .machine, id: nil, on: key, mode: nil, watchOnce: nil, snoozeUntil: .some(nil))
        }
        menuBarController?.update(entries: agentEntries(monitoredOnly: false))
        settingsWindow?.reload()
    }

    func bringMainWindowForward() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
