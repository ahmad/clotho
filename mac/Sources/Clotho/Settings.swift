import AppKit
import ClothoKit

// Settings (⌘,): one window with four tabs in the standard Settings toolbar, and its title follows the tab:
//   General        appearance, UI zoom, sidebar vibrancy, Menu Bar Command Center & global summon hotkey,
//                  reset close confirmations, and updates.
//   Terminal       curated ClothoTheme presets, font family & size, line height, cursor style, Option-as-Meta.
//   Notifications  per-state alert toggles, global pause/resume, smart policy defaults (`alerts.v2`),
//                  `min_turn_secs`, `stall_timeout_secs` (clothod 0.1.35), and "Why didn't it alert?" log.
//   Machines       saved machines (MachinesSettings.swift): order, on/off, add, edit, remove, per-machine
//                  scrollback, rewrite health, start at login, and user-confirmed Agent Status hooks.

enum SettingsTab: String, CaseIterable {
    case general, terminal, notifications, machines

    var title: String {
        switch self {
        case .general: return "General"
        case .terminal: return "Terminal"
        case .notifications: return "Notifications"
        case .machines: return "Machines"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .terminal: return "terminal"
        case .notifications: return "bell.badge"
        case .machines: return "server.rack"
        }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    weak var app: AppDelegate?
    let tabs = SettingsTabsController()
    let general: GeneralSettingsController
    let terminal: TerminalSettingsController
    let notifications: NotificationsSettingsController
    let machines: MachinesSettingsController

    init(app: AppDelegate) {
        self.app = app
        general = GeneralSettingsController(app: app)
        terminal = TerminalSettingsController(app: app)
        notifications = NotificationsSettingsController(app: app)
        machines = MachinesSettingsController(app: app)
        let ordered: [(SettingsTab, NSViewController)] = [
            (.general, general),
            (.terminal, terminal),
            (.notifications, notifications),
            (.machines, machines),
        ]
        for (tab, controller) in ordered {
            controller.title = tab.title
            let item = NSTabViewItem(viewController: controller)
            item.label = tab.title
            item.identifier = tab.rawValue
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        tabs.tabStyle = .toolbar
        let window = NSWindow(contentViewController: tabs)
        // A Settings window: fixed size per tab, no zoom, the system's standard buttons.
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.setFrameAutosaveName("ClothoSettings")
        super.init(window: window)
        window.delegate = self
        tabs.onSelect = { [weak self] in self?.fitWindowToTab(animate: true) }
    }

    required init?(coder: NSCoder) { fatalError() }

    var selectedTab: SettingsTab {
        SettingsTab(rawValue: tabs.tabViewItems[tabs.selectedTabViewItemIndex].identifier as? String ?? "") ?? .general
    }

    func show(_ tab: SettingsTab) {
        let wasVisible = window?.isVisible == true
        reload()
        loadMachineSettings()
        if let index = SettingsTab.allCases.firstIndex(of: tab) { tabs.selectedTabViewItemIndex = index }
        fitWindowToTab(animate: false)
        if !wasVisible { window?.center() }
        window?.makeKeyAndOrderFront(nil)
        log("settings: showing \(tab.rawValue)")
    }

    /// Each tab has its own fixed size; the window takes it, keeping its top edge where it is.
    func fitWindowToTab(animate: Bool) {
        guard let window, let controller = tabs.tabViewItems[tabs.selectedTabViewItemIndex].viewController else { return }
        controller.view.layoutSubtreeIfNeeded()
        let size = NSSize(width: SettingsStyle.width, height: controller.view.fittingSize.height)
        controller.preferredContentSize = size
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true, animate: animate && window.isVisible)
    }

    // MARK: What the rest of the app calls

    func reload() {
        general.reload()
        terminal.reload()
        notifications.reload()
        machines.reload()
    }

    func refreshIfNeeded() {
        guard window?.isVisible == true else { return }
        machines.refreshIfNeeded()
        notifications.reload()
    }

    func loadMachineSettings() { machines.loadMachineSettings() }
    func setStartsAtLogin(_ on: Bool, on key: MachineKey) { machines.setStartsAtLogin(on, on: key) }
    func setScrollback(_ lines: Int, on key: MachineKey) { machines.setScrollback(lines, on: key) }

    func windowWillClose(_ notification: Notification) {
        log("settings: closed")
    }
}

/// The tab controller, telling the window when the user picks another tab.
final class SettingsTabsController: NSTabViewController {
    var onSelect: (() -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        onSelect?()
    }
}

// MARK: 1. General

@MainActor
final class GeneralSettingsController: NSViewController {
    weak var app: AppDelegate?
    private let content = NSStackView()
    private var targets: [ClosureTarget] = []
    private(set) var appearanceControl: NSSegmentedControl?
    private(set) var vibrancySwitch: NSSwitch?
    private(set) var fullScreenPopup: NSPopUpButton?
    private(set) var menuBarSwitch: NSSwitch?
    private(set) var keepRunningSwitch: NSSwitch?
    private(set) var hotKeyPopup: NSPopUpButton?
    private(set) var updatesSwitch: NSSwitch?

    init(app: AppDelegate) {
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 18
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: SettingsStyle.width),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: SettingsStyle.margin),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: SettingsStyle.margin),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsStyle.margin),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -SettingsStyle.margin),
        ])
        view = root
        reload()
    }

    func reload() {
        guard let app, isViewLoaded else { return }
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        targets.removeAll()
        for section in [appearanceAndChrome(app), menuBar(app), behaviorAndUpdates(app)] {
            content.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
    }

    private func toggle(_ on: Bool, _ label: String, _ changed: @escaping (Bool) -> Void) -> NSSwitch {
        let (toggle, target) = SettingsStyle.toggle(on: on, label: label, changed: changed)
        targets.append(target)
        return toggle
    }

    private func appearanceAndChrome(_ app: AppDelegate) -> NSView {
        let modes = Theme.Mode.allCases
        let control = NSSegmentedControl(labels: modes.map { $0 == .system ? "System" : $0.title }, trackingMode: .selectOne,
                                         target: nil, action: nil)
        control.selectedSegment = modes.firstIndex(of: Theme.Mode.current) ?? 0
        control.controlSize = .regular
        let target = ClosureTarget { [weak app] sender in
            guard let index = (sender as? NSSegmentedControl)?.selectedSegment, modes.indices.contains(index) else { return }
            app?.setAppearance(modes[index])
        }
        targets.append(target)
        control.target = target
        control.action = #selector(ClosureTarget.fire(_:))
        control.setAccessibilityLabel("Appearance")
        appearanceControl = control

        let zoomPct = "\(Int((UIScale.factor * 100).rounded()))%"
        let zoomOut = ClosureButton(title: "−") { [weak app] in app?.zoomOut(nil) }
        let zoomReset = ClosureButton(title: zoomPct) { [weak app] in app?.resetZoom(nil) }
        let zoomIn = ClosureButton(title: "+") { [weak app] in app?.zoomIn(nil) }
        for btn in [zoomOut, zoomReset, zoomIn] {
            btn.bezelStyle = .rounded
            btn.controlSize = .small
        }
        let zoomRow = NSStackView(views: [zoomOut, zoomReset, zoomIn])
        zoomRow.orientation = .horizontal
        zoomRow.spacing = 4

        let vibrancy = toggle(Theme.sidebarVibrancy, "Sidebar vibrancy") { [weak app] on in
            app?.setSidebarVibrancy(on)
        }
        vibrancySwitch = vibrancy

        let fsPopup = NSPopUpButton()
        fsPopup.controlSize = .small
        fsPopup.font = .systemFont(ofSize: 12)
        for style in FullScreenStyle.allCases { fsPopup.addItem(withTitle: style.title) }
        fsPopup.selectItem(at: FullScreenStyle.allCases.firstIndex(of: FullScreenStyle.current) ?? 0)
        fsPopup.setAccessibilityLabel("Full screen style")
        let fsTarget = ClosureTarget { [weak app] sender in
            guard let index = (sender as? NSPopUpButton)?.indexOfSelectedItem,
                  FullScreenStyle.allCases.indices.contains(index) else { return }
            app?.setFullScreenStyle(FullScreenStyle.allCases[index])
        }
        targets.append(fsTarget)
        fsPopup.target = fsTarget
        fsPopup.action = #selector(ClosureTarget.fire(_:))
        fullScreenPopup = fsPopup

        return formSection("Appearance", FormGroup([
            FormRow("Appearance", caption: "Terminals follow when Color Theme is Automatic", control: control),
            FormRow("Interface zoom", caption: "Scales sidebar, tabs, inspector, and terminals together", control: zoomRow),
            FormRow("Sidebar vibrancy", caption: "Subtle translucent sidebar backdrop (solid fallback when off)", control: vibrancy),
            FormRow("Full screen", caption: "Edge-to-edge around the notch or a native macOS Space", control: fsPopup),
        ]))
    }

    private func menuBar(_ app: AppDelegate) -> NSView {
        let showBar = toggle(MenuBarController.isEnabled, "Show in Menu Bar") { [weak app] on in
            MenuBarController.isEnabled = on
            app?.menuBarController?.refreshVisibility()
            app?.settingsWindow?.reload()
        }
        menuBarSwitch = showBar

        let keepRunning = toggle(MenuBarController.keepsRunningWhenWindowClosed, "Keep running in Menu Bar when window closes") { [weak app] on in
            MenuBarController.keepsRunningWhenWindowClosed = on
            app?.settingsWindow?.reload()
        }
        keepRunning.isEnabled = MenuBarController.isEnabled
        keepRunningSwitch = keepRunning

        let popup = NSPopUpButton()
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 12)
        for preset in GlobalHotKeyPreset.allCases { popup.addItem(withTitle: preset.title) }
        popup.selectItem(at: GlobalHotKeyPreset.allCases.firstIndex(of: MenuBarController.hotKeyPreset) ?? 0)
        popup.isEnabled = MenuBarController.isEnabled
        popup.setAccessibilityLabel("Global summon hotkey")
        let hkTarget = ClosureTarget { [weak app] sender in
            guard let index = (sender as? NSPopUpButton)?.indexOfSelectedItem,
                  GlobalHotKeyPreset.allCases.indices.contains(index) else { return }
            MenuBarController.hotKeyPreset = GlobalHotKeyPreset.allCases[index]
            app?.menuBarController?.applyHotKey()
        }
        targets.append(hkTarget)
        popup.target = hkTarget
        popup.action = #selector(ClosureTarget.fire(_:))
        hotKeyPopup = popup

        return formSection("Menu Bar", FormGroup([
            FormRow("Menu Bar Command Center", caption: "Live badge & quick triage popover in the macOS menu bar", control: showBar),
            FormRow("Keep running when window closes", caption: "Stay resident in the menu bar after closing the window", control: keepRunning),
            FormRow("Global summon shortcut", caption: "Opens the Menu Bar popover from any app (no Accessibility permission)", control: popup),
        ]))
    }

    private func behaviorAndUpdates(_ app: AppDelegate) -> NSView {
        let skipped = ["Pane", "Tab", "Workspace"].contains { UserDefaults.standard.bool(forKey: "SkipCloseConfirm.\($0)") }
        let resetBtn = ClosureButton(title: "Reset Confirmations") { [weak app] in app?.resetCloseConfirmations() }
        resetBtn.bezelStyle = .rounded
        resetBtn.controlSize = .small
        resetBtn.isEnabled = skipped
        resetBtn.setAccessibilityLabel("Reset close confirmations")
        let resetRow = FormRow(
            "Close confirmations",
            caption: skipped ? "Restore \"Ask before closing\" prompts for panes and tabs" : "All close confirmations are active",
            control: resetBtn
        )

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let check = ClosureButton(title: "Check Now") { [weak app] in app?.checkForUpdates(nil) }
        check.bezelStyle = .rounded
        let automatic: FormRow
        if let reason = app.updates.unavailableReason {
            let off = toggle(false, "Check for updates automatically") { _ in }
            off.isEnabled = false
            check.isEnabled = false
            automatic = FormRow("Check for updates automatically", caption: reason, control: off)
        } else {
            let on = toggle(app.updates.automaticallyChecks, "Check for updates automatically") { [weak app] on in
                app?.updates.automaticallyChecks = on
            }
            updatesSwitch = on
            automatic = FormRow("Check for updates automatically", caption: "Daily; asks before installing", control: on)
        }
        let current = FormRow("Clotho \(version)", caption: build.map { "Build \($0)" }, control: check)
        return formSection("Updates & Prompts", FormGroup([resetRow, automatic, current]))
    }
}

// MARK: 2. Terminal

@MainActor
final class TerminalSettingsController: NSViewController {
    weak var app: AppDelegate?
    private let content = NSStackView()
    private var targets: [ClosureTarget] = []
    private(set) var themePopup: NSPopUpButton?
    private(set) var fontFamilyPopup: NSPopUpButton?
    private(set) var lineSpacingPopup: NSPopUpButton?
    private(set) var cursorStyleControl: NSSegmentedControl?
    private(set) var optionAsMetaSwitch: NSSwitch?
    private(set) var copyOnSelectSwitch: NSSwitch?
    private(set) var useMetalSwitch: NSSwitch?

    init(app: AppDelegate) {
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 18
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: SettingsStyle.width),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: SettingsStyle.margin),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: SettingsStyle.margin),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsStyle.margin),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -SettingsStyle.margin),
        ])
        view = root
        reload()
    }

    func reload() {
        guard let app, isViewLoaded else { return }
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        targets.removeAll()
        for section in [colorThemeSection(app), typographySection(app), inputSection(app)] {
            content.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
    }

    private func colorThemeSection(_ app: AppDelegate) -> NSView {
        let popup = NSPopUpButton()
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: 12)
        let choices: [(id: ClothoThemeID?, title: String)] = [(nil, "Automatic (Follow System)")]
            + ClothoTheme.all.map { ($0.id, $0.name) }
        for choice in choices { popup.addItem(withTitle: choice.title) }
        let currentID = Theme.activeTheme?.id
        popup.selectItem(at: choices.firstIndex(where: { $0.id == currentID }) ?? 0)
        popup.setAccessibilityLabel("Color theme")
        let target = ClosureTarget { [weak app] sender in
            guard let index = (sender as? NSPopUpButton)?.indexOfSelectedItem, choices.indices.contains(index) else { return }
            app?.setColorTheme(choices[index].id)
        }
        targets.append(target)
        popup.target = target
        popup.action = #selector(ClosureTarget.fire(_:))
        themePopup = popup
        return formSection(
            "Color Theme",
            FormGroup([
                FormRow("Theme preset", caption: "Synced across all panes and sent to daemons via client.colors", control: popup),
            ])
        )
    }

    private func typographySection(_ app: AppDelegate) -> NSView {
        let familyPopup = NSPopUpButton()
        familyPopup.controlSize = .small
        familyPopup.font = .systemFont(ofSize: 12)
        for choice in TerminalPreferences.fontChoices { familyPopup.addItem(withTitle: choice.title) }
        familyPopup.selectItem(at: TerminalPreferences.fontChoices.firstIndex(where: { $0.id == TerminalPreferences.fontFamily }) ?? 0)
        familyPopup.setAccessibilityLabel("Terminal font family")
        let familyTarget = ClosureTarget { [weak app] sender in
            guard let idx = (sender as? NSPopUpButton)?.indexOfSelectedItem,
                  TerminalPreferences.fontChoices.indices.contains(idx) else { return }
            TerminalPreferences.fontFamily = TerminalPreferences.fontChoices[idx].id
            app?.applyTerminalPreferences()
        }
        targets.append(familyTarget)
        familyPopup.target = familyTarget
        familyPopup.action = #selector(ClosureTarget.fire(_:))
        fontFamilyPopup = familyPopup

        let sizeLabel = NSTextField(labelWithString: "\(Int(app.fontSize.rounded())) pt")
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        sizeLabel.alignment = .right
        sizeLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true
        let stepper = NSStepper()
        stepper.controlSize = .small
        stepper.minValue = 8
        stepper.maxValue = 32
        stepper.increment = 1
        stepper.integerValue = Int(app.fontSize.rounded())
        let sizeTarget = ClosureTarget { [weak app, weak sizeLabel] sender in
            guard let value = (sender as? NSStepper)?.integerValue else { return }
            sizeLabel?.stringValue = "\(value) pt"
            app?.setFontSize(CGFloat(value))
        }
        targets.append(sizeTarget)
        stepper.target = sizeTarget
        stepper.action = #selector(ClosureTarget.fire(_:))
        let sizeRow = NSStackView(views: [sizeLabel, stepper])
        sizeRow.orientation = .horizontal
        sizeRow.spacing = 6

        let linePopup = NSPopUpButton()
        linePopup.controlSize = .small
        linePopup.font = .systemFont(ofSize: 12)
        for choice in TerminalPreferences.lineSpacingChoices { linePopup.addItem(withTitle: choice.title) }
        let currentSpacing = TerminalPreferences.lineSpacing
        let nearestIdx = TerminalPreferences.lineSpacingChoices.enumerated()
            .min(by: { abs($0.element.value - currentSpacing) < abs($1.element.value - currentSpacing) })?.offset ?? 2
        linePopup.selectItem(at: nearestIdx)
        linePopup.setAccessibilityLabel("Line height")
        let lineTarget = ClosureTarget { [weak app] sender in
            guard let idx = (sender as? NSPopUpButton)?.indexOfSelectedItem,
                  TerminalPreferences.lineSpacingChoices.indices.contains(idx) else { return }
            TerminalPreferences.lineSpacing = TerminalPreferences.lineSpacingChoices[idx].value
            app?.applyTerminalPreferences()
        }
        targets.append(lineTarget)
        linePopup.target = lineTarget
        linePopup.action = #selector(ClosureTarget.fire(_:))
        lineSpacingPopup = linePopup

        return formSection("Typography", FormGroup([
            FormRow("Font family", caption: "Nerd Font icons render automatically with Hack Nerd Font", control: familyPopup),
            FormRow("Base font size", caption: "Scaled by Interface Zoom (⌥⌘= / ⌥⌘− / ⌥⌘0)", control: sizeRow),
            FormRow("Line height", caption: "Vertical spacing between terminal rows", control: linePopup),
        ]))
    }

    private func inputSection(_ app: AppDelegate) -> NSView {
        let styles = TerminalPreferences.CursorStyle.allCases
        let cursor = NSSegmentedControl(labels: styles.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
        cursor.controlSize = .small
        cursor.selectedSegment = styles.firstIndex(of: TerminalPreferences.cursorStyle) ?? 0
        let cursorTarget = ClosureTarget { [weak app] sender in
            guard let idx = (sender as? NSSegmentedControl)?.selectedSegment, styles.indices.contains(idx) else { return }
            TerminalPreferences.cursorStyle = styles[idx]
            app?.applyTerminalPreferences()
        }
        targets.append(cursorTarget)
        cursor.target = cursorTarget
        cursor.action = #selector(ClosureTarget.fire(_:))
        cursor.setAccessibilityLabel("Cursor style")
        cursorStyleControl = cursor

        let (metaSwitch, metaTarget) = SettingsStyle.toggle(on: TerminalPreferences.optionAsMeta, label: "Option as Meta key") { [weak app] on in
            TerminalPreferences.optionAsMeta = on
            app?.applyTerminalPreferences()
        }
        targets.append(metaTarget)
        optionAsMetaSwitch = metaSwitch

        let (copySelectSwitch, copySelectTarget) = SettingsStyle.toggle(on: TerminalPreferences.copyOnSelect, label: "Copy on select") { on in
            TerminalPreferences.copyOnSelect = on
        }
        targets.append(copySelectTarget)
        copyOnSelectSwitch = copySelectSwitch

        let (metalSwitch, metalTarget) = SettingsStyle.toggle(on: TerminalPreferences.useMetal, label: "GPU Acceleration (Metal)") { [weak app] on in
            TerminalPreferences.useMetal = on
            app?.applyTerminalPreferences()
        }
        targets.append(metalTarget)
        useMetalSwitch = metalSwitch

        return formSection("Cursor, Selection & Rendering", FormGroup([
            FormRow("Cursor style", caption: "Applied immediately to open terminals", control: cursor),
            FormRow("Option as Meta key", caption: "Sends ESC prefix for ⌥-key shortcuts in shells and editors", control: metaSwitch),
            FormRow("Copy on select", caption: "Automatically smart-copies selected terminal text on mouse-up", control: copySelectSwitch),
            FormRow("GPU Acceleration (Metal)", caption: "Renders terminals on the GPU (falls back to CoreGraphics when unavailable)", control: metalSwitch),
        ]))
    }
}

// MARK: 3. Notifications

@MainActor
final class NotificationsSettingsController: NSViewController {
    weak var app: AppDelegate?
    private let content = NSStackView()
    private var targets: [ClosureTarget] = []
    private(set) var stallTimeoutField: NSTextField?
    private(set) var minTurnField: NSTextField?
    private var errorText: String?

    init(app: AppDelegate) {
        self.app = app
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 18
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: SettingsStyle.width),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: SettingsStyle.margin),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: SettingsStyle.margin),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsStyle.margin),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -SettingsStyle.margin),
        ])
        view = root
        reload()
    }

    func reload() {
        guard let app, isViewLoaded else { return }
        if let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor,
           content.arrangedSubviews.contains(where: { editor.isDescendant(of: $0) }) {
            return
        }
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        targets.removeAll()
        for section in [alertSwitches(app), smartPolicy(app), diagnostics(app)] {
            content.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
    }

    private func toggle(_ on: Bool, _ label: String, _ changed: @escaping (Bool) -> Void) -> NSSwitch {
        let (toggle, target) = SettingsStyle.toggle(on: on, label: label, changed: changed)
        targets.append(target)
        return toggle
    }

    private func alertSwitches(_ app: AppDelegate) -> NSView {
        var rows = [(AgentInfo.State.waiting, "An agent is waiting for you"), (.done, "An agent finishes"),
                    (.error, "An agent hits an error")].map { state, title in
            FormRow(title, control: toggle(app.notifies(state), title) { [weak app] on in
                UserDefaults.standard.set(on, forKey: "NotifyAgent.\(state.rawValue)")
                if on { app?.requestNotificationAuthorizationOnce() }
            })
        }
        let paused = app.areAlertsGloballyPaused
        let pauseControls: NSView
        if paused {
            let resume = ClosureButton(title: "Resume Alerts") { [weak app] in app?.resumeAllAlerts() }
            resume.bezelStyle = .rounded
            resume.controlSize = .small
            pauseControls = resume
        } else {
            let p15 = ClosureButton(title: "15m") { [weak app] in app?.pauseAllAlerts(minutes: 15) }
            let p60 = ClosureButton(title: "1h") { [weak app] in app?.pauseAllAlerts(minutes: 60) }
            for b in [p15, p60] {
                b.bezelStyle = .rounded
                b.controlSize = .small
            }
            let stack = NSStackView(views: [p15, p60])
            stack.orientation = .horizontal
            stack.spacing = 6
            pauseControls = stack
        }
        rows.append(FormRow(
            "Pause all alerts",
            caption: paused ? "Alerts are currently paused across all machines" : "Temporarily silence banners on this Mac",
            control: pauseControls
        ))
        return formSection("Alerts", FormGroup(rows), footnote: "Tier-1 actions badge the Dock; Tier-2 reviews deliver quietly.")
    }

    private func smartPolicy(_ app: AppDelegate) -> NSView {
        let session = app.connections[app.focusedMachine] ?? app.connections[AppDelegate.localKey]
        let key = session?.key ?? AppDelegate.localKey
        let machineTitle = session?.title ?? ComputerName.current
        let store = session?.store
        let settings = store?.settings
        let hasAlertsV2 = store?.hello?.features.contains(.alertsV2) == true

        let modePopup = NSPopUpButton()
        modePopup.controlSize = .small
        modePopup.font = .systemFont(ofSize: 12)
        for mode in NotifyMode.allCases { modePopup.addItem(withTitle: mode.title) }
        let currentMode = settings?.notifyMode ?? .smart
        modePopup.selectItem(at: NotifyMode.allCases.firstIndex(of: currentMode) ?? 0)
        modePopup.isEnabled = hasAlertsV2 && settings != nil
        modePopup.setAccessibilityLabel("Default notification mode")
        let modeTarget = ClosureTarget { [weak self] sender in
            guard let index = (sender as? NSPopUpButton)?.indexOfSelectedItem,
                  NotifyMode.allCases.indices.contains(index) else { return }
            self?.setNotifyMode(NotifyMode.allCases[index], on: key)
        }
        targets.append(modeTarget)
        modePopup.target = modeTarget
        modePopup.action = #selector(ClosureTarget.fire(_:))

        let minTurnCurrent = settings?.minTurnSecs ?? settings?.limits.minTurnSecs?.default ?? 30
        let minTurnLimits = settings?.limits.minTurnSecs ?? DaemonSettings.Range(min: 0, max: 3600, default: 30)
        let (minTurnView, minField) = numberControl(
            value: settings != nil ? minTurnCurrent : nil,
            limits: minTurnLimits,
            increment: 5,
            label: "Minimum turn length",
            enabled: hasAlertsV2 && settings != nil
        ) { [weak self] val in self?.setMinTurnSecs(val, on: key) }
        minTurnField = minField

        let stallSupported = settings?.limits.stallTimeoutSecs != nil || settings?.stallTimeoutSecs != nil
        let stallCurrent = settings?.stallTimeoutSecs ?? settings?.limits.stallTimeoutSecs?.default ?? 600
        let stallLimits = settings?.limits.stallTimeoutSecs ?? DaemonSettings.Range(min: 0, max: 7200, default: 600)
        let (stallView, stallField) = numberControl(
            value: stallSupported ? stallCurrent : nil,
            limits: stallLimits,
            increment: 60,
            label: "Stall alert timeout",
            enabled: stallSupported && settings != nil
        ) { [weak self] val in self?.setStallTimeoutSecs(val, on: key) }
        stallTimeoutField = stallField

        let rows = [
            FormRow("Default policy (\(machineTitle))", caption: "Applied to workspaces and panes unless overridden", control: modePopup),
            FormRow("Minimum turn length (sec)", caption: "Suppress done alerts for turns shorter than this in Smart mode", control: minTurnView),
            FormRow("Stall alert timeout (sec)", caption: stallSupported ? "Alert if a running agent stalls with no output (0 disables)" : "Needs clothod 0.1.35 or newer on \(machineTitle)", control: stallView),
        ]
        return formSection("Smart Policy", FormGroup(rows), footnote: errorText)
    }

    private func diagnostics(_ app: AppDelegate) -> NSView {
        let logButton = ClosureButton(title: "View Log…") { [weak app] in app?.showPushLog(nil) }
        logButton.bezelStyle = .rounded
        logButton.controlSize = .small
        logButton.setAccessibilityLabel("View alert decision log")
        return formSection("Diagnostics", FormGroup([
            FormRow("Why didn't it alert?", caption: "Inspect recent privacy-safe alert and push decisions", control: logButton),
        ]))
    }

    private func numberControl(
        value: Int?,
        limits: DaemonSettings.Range,
        increment: Double,
        label: String,
        enabled: Bool,
        onCommit: @escaping (Int) -> Void
    ) -> (NSView, NSTextField) {
        let field = NSTextField(string: value.map(String.init) ?? "")
        field.alignment = .right
        field.controlSize = .small
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.widthAnchor.constraint(equalToConstant: 60).isActive = true
        field.setAccessibilityLabel(label)
        field.formatter = MachinesSettingsController.lineFormatter(limits)
        field.isEnabled = enabled

        let stepper = NSStepper()
        stepper.controlSize = .small
        stepper.minValue = Double(limits.min)
        stepper.maxValue = Double(limits.max)
        stepper.increment = increment
        stepper.integerValue = value ?? limits.default
        stepper.isEnabled = enabled

        let fieldTarget = ClosureTarget { [weak stepper] sender in
            guard let f = sender as? NSTextField else { return }
            stepper?.integerValue = f.integerValue
            onCommit(f.integerValue)
        }
        field.target = fieldTarget
        field.action = #selector(ClosureTarget.fire(_:))
        let stepperTarget = ClosureTarget { [weak field] sender in
            guard let s = sender as? NSStepper else { return }
            field?.integerValue = s.integerValue
            onCommit(s.integerValue)
        }
        stepper.target = stepperTarget
        stepper.action = #selector(ClosureTarget.fire(_:))
        targets += [fieldTarget, stepperTarget]

        let row = NSStackView(views: [field, stepper])
        row.orientation = .horizontal
        row.spacing = 6
        return (row, field)
    }

    private func setNotifyMode(_ mode: NotifyMode, on key: MachineKey) {
        guard let store = app?.connections[key]?.store else { return }
        Task { @MainActor [weak self] in
            do {
                _ = try await store.setNotifyPolicy(scope: .machine, mode: .some(mode))
                self?.errorText = nil
            } catch {
                self?.errorText = "Couldn't change notification policy: \(error.localizedDescription)"
            }
            self?.reload()
        }
    }

    private func setMinTurnSecs(_ seconds: Int, on key: MachineKey) {
        guard let store = app?.connections[key]?.store, store.settings?.minTurnSecs != seconds else { return }
        Task { @MainActor [weak self] in
            do {
                _ = try await store.changeSettings(.init(minTurnSecs: seconds))
                self?.errorText = nil
            } catch {
                self?.errorText = "Couldn't update minimum turn length: \(error.localizedDescription)"
            }
            self?.reload()
        }
    }

    func setStallTimeoutSecs(_ seconds: Int, on key: MachineKey) {
        guard let store = app?.connections[key]?.store, store.settings?.stallTimeoutSecs != seconds else { return }
        Task { @MainActor [weak self] in
            do {
                _ = try await store.changeSettings(.init(stallTimeoutSecs: seconds))
                self?.errorText = nil
            } catch {
                self?.errorText = "Couldn't update stall timeout: \(error.localizedDescription)"
            }
            self?.reload()
        }
    }
}

/// Runs a closure as a control's action.
final class ClosureTarget: NSObject {
    private let body: (Any?) -> Void
    init(_ body: @escaping (Any?) -> Void) { self.body = body }
    @objc func fire(_ sender: Any?) { body(sender) }
}

extension AppDelegate {
    /// ⌘, and the sidebar's Settings button: Settings on General.
    @objc func showSettings(_ sender: Any?) { showSettings(tab: .general) }

    /// Manage Machines… and the sidebar's Machines button: Settings on Machines.
    @objc func showMachineManager(_ sender: Any?) { showSettings(tab: .machines) }

    /// The sidebar's Machines and Settings buttons (and its machines' Manage Machines…) open Settings on
    /// their tab.
    func wireSettingsButtons(_ sidebar: SidebarView) {
        sidebar.onManageMachines = { [weak self] in self?.showMachineManager(nil) }
        sidebar.footer.onSettings = { [weak self] in self?.showSettings(nil) }
    }

    func showSettings(tab: SettingsTab) {
        if settingsWindow == nil { settingsWindow = SettingsWindowController(app: self) }
        settingsWindow?.show(tab)
    }
}
