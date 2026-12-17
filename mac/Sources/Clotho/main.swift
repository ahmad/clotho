import AppKit
import ClothoFake
import ClothoKit
import Network
import SwiftTerm
import UserNotifications

// Colours for both appearances (ClothoKit's ClothoPalette, shared with iOS). Each token is a dynamic
// NSColor, so text and tints follow the window's appearance on their own. Colours handed to CALayers are
// resolved once, so views that use them set them again in viewDidChangeEffectiveAppearance (see
// `withAppearance`), and AppDelegate.appearanceChanged refreshes the rest.
enum Theme {
    static func color(dark: UInt32, light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            NSColor(hex: appearance.isDark ? dark : light)
        }
    }

    static let themeDefaultsKey = "ColorTheme"
    static let vibrancyDefaultsKey = "SidebarVibrancy"

    /// Currently selected curated `ClothoTheme` preset, or `nil` when following system dark/light (`Automatic`).
    static var activeTheme: ClothoTheme? {
        guard let raw = UserDefaults.standard.string(forKey: themeDefaultsKey),
              let id = ClothoThemeID(rawValue: raw) else {
            return nil
        }
        return ClothoTheme.theme(for: id)
    }

    static var sidebarVibrancy: Bool {
        UserDefaults.standard.bool(forKey: vibrancyDefaultsKey)
    }

    private static func token(_ value: KeyPath<ClothoPalette, UInt32>) -> NSColor {
        NSColor(name: nil) { appearance in
            NSColor(hex: palette(for: appearance)[keyPath: value])
        }
    }

    /// One of the palette's ANSI colours (0–15).
    private static func ansi(_ index: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            NSColor(hex: palette(for: appearance).ansi[index])
        }
    }

    static let background = token(\.background)
    static let foreground = token(\.foreground)
    static let accent = token(\.accent)
    static let caret = token(\.caret)
    // The sidebar and tab bar share this, so the notch strip blends into both.
    static let sidebar = token(\.chrome)
    static let hover = token(\.hover)
    static let divider = token(\.divider)
    static let dimText = token(\.dimText)

    /// A selected Tab or sidebar row: the accent at this opacity over the chrome, while the window is key.
    /// Hover is the faint neutral `hover`; selection is clearly stronger than it (about 1.5:1 against it)
    /// and also shows by a semibold title and a marker, never by hue alone.
    static let selectionAlpha: CGFloat = 0.38
    /// The same selection while the window isn't key: dimText at this opacity, so it greys as macOS does
    /// and stays clearly stronger than hover.
    static let inactiveSelectionAlpha: CGFloat = 0.30

    /// Text a step down from foreground: file sizes, breadcrumbs, quiet agents' titles.
    static let secondaryText = color(dark: 0x9AA3AA, light: 0x52595F)
    /// The faintest text: separators, counts.
    static let faintText = color(dark: 0x5F676D, light: 0x8C9297)
    /// Panels raised over the chrome (the transfer toast, the file browser's path bar), and keycaps and pills.
    static let raised = color(dark: 0x23282C, light: 0xFFFFFF)
    static let pill = color(dark: 0x2B3034, light: 0xE1E3E1)
    static let border = color(dark: 0x3A4046, light: 0xC6CAC8)
    static let borderHover = color(dark: 0x58616A, light: 0x9AA0A5)
    /// The notice bar under the tab bar.
    static let noticeBackground = color(dark: 0x2A2F25, light: 0xF6EFD9)
    /// The dimmed backdrop behind overlay cards.
    static let backdrop = NSColor(name: nil) { $0.isDark ? NSColor.black.withAlphaComponent(0.45) : NSColor.black.withAlphaComponent(0.18) }

    // States: agents, machines and transfers. The palette's ANSI green, yellow and red, so a state reads
    // the same in the chrome as in a terminal (see AgentMark for agents).
    static let success = ansi(2)
    static let caution = ansi(3)
    static let danger = ansi(1)
    static let syntaxType = ansi(6)
    /// File conflicts and find highlights. Not an agent state: a waiting agent is `caution`.
    static let warning = color(dark: 0xE5A01A, light: 0x9A6A00)

    /// Colours turned into CGColors outside drawing (layer backgrounds set while building views) resolve
    /// against the thread's current appearance, which is the system's unless set. With Settings ›
    /// Appearance overriding the system, it has to be the app's, or a light window gets dark layers.
    @MainActor
    static func followAppAppearance() {
        let appearance = NSApp.effectiveAppearance
        // Deprecated as a setter, but it's what `.cgColor` reads outside performAsCurrentDrawingAppearance.
        // Set through a witness that is itself marked deprecated, so the build stays free of the warning
        // and the call stays.
        (CurrentAppearanceSetter() as AppearanceSetting).setCurrent(appearance)
    }

    static func palette(for appearance: NSAppearance) -> ClothoPalette {
        activeTheme?.palette ?? (appearance.isDark ? .dark : .light)
    }

    static func terminalColors(for appearance: NSAppearance) -> [SwiftTerm.Color] {
        palette(for: appearance).ansi.map { hex in
            // SwiftTerm colors are 16 bits per channel.
            SwiftTerm.Color(red: UInt16((hex >> 16) & 0xff) * 257,
                            green: UInt16((hex >> 8) & 0xff) * 257,
                            blue: UInt16(hex & 0xff) * 257)
        }
    }

    /// Settings › Appearance: follow the system, or always light or dark.
    enum Mode: String, CaseIterable {
        case system, light, dark
        static let defaultsKey = "Appearance"
        static var current: Mode { Mode(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system }
        var title: String { self == .system ? "Match System" : rawValue.capitalized }
        var appearance: NSAppearance? {
            switch self {
            case .system: return nil
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }
    }
}

/// Persisted terminal typography & input preferences (Settings › Terminal).
enum TerminalPreferences {
    enum CursorStyle: String, CaseIterable {
        case block, bar, underline

        var title: String {
            switch self {
            case .block: return "Block"
            case .bar: return "Bar"
            case .underline: return "Underline"
            }
        }

        /// Standard ECMA-48 DECSCUSR sequence (steady shape) applied via SwiftTerm `withoutReplies`.
        var decscusr: String {
            switch self {
            case .block: return "\u{1b}[2 q"
            case .underline: return "\u{1b}[4 q"
            case .bar: return "\u{1b}[6 q"
            }
        }
    }

    static let fontFamilyKey = "TerminalFontFamily"
    static let lineSpacingKey = "TerminalLineSpacing"
    static let optionAsMetaKey = "TerminalOptionAsMeta"
    static let cursorStyleKey = "TerminalCursorStyle"
    static let copyOnSelectKey = "TerminalCopyOnSelect"
    static let useMetalKey = "TerminalUseMetal"

    static let fontChoices: [(id: String, title: String)] = [
        ("auto", "Auto (Hack Nerd Font)"),
        ("SFMono-Regular", "SF Mono"),
        ("Menlo-Regular", "Menlo"),
        ("Monaco", "Monaco"),
        ("CourierNewPSMT", "Courier New"),
    ]

    static let lineSpacingChoices: [(value: CGFloat, title: String)] = [
        (1.0, "1.0 (Compact)"),
        (1.1, "1.1"),
        (1.2, "1.2 (Default)"),
        (1.35, "1.35"),
        (1.5, "1.5 (Relaxed)"),
    ]

    static var fontFamily: String {
        get { UserDefaults.standard.string(forKey: fontFamilyKey) ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: fontFamilyKey) }
    }

    static var lineSpacing: CGFloat {
        get {
            let saved = UserDefaults.standard.double(forKey: lineSpacingKey)
            return saved >= 0.9 && saved <= 2.0 ? CGFloat(saved) : 1.2
        }
        set { UserDefaults.standard.set(Double(min(max(newValue, 1.0), 1.6)), forKey: lineSpacingKey) }
    }

    static var optionAsMeta: Bool {
        get { UserDefaults.standard.object(forKey: optionAsMetaKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: optionAsMetaKey) }
    }

    static var cursorStyle: CursorStyle {
        get { CursorStyle(rawValue: UserDefaults.standard.string(forKey: cursorStyleKey) ?? "") ?? .block }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: cursorStyleKey) }
    }

    /// Opt-in copy-on-select (default `false`): automatically smart-copies selection on mouse-up.
    static var copyOnSelect: Bool {
        get { UserDefaults.standard.object(forKey: copyOnSelectKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: copyOnSelectKey) }
    }

    /// GPU-accelerated SwiftTerm Metal renderer (default `true`; gracefully falls back to CoreGraphics when unavailable).
    static var useMetal: Bool {
        get { UserDefaults.standard.object(forKey: useMetalKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: useMetalKey) }
    }
}

/// Sets the thread's current appearance (see `Theme.followAppAppearance`).
private protocol AppearanceSetting {
    func setCurrent(_ appearance: NSAppearance)
}

private struct CurrentAppearanceSetter: AppearanceSetting {
    @available(macOS, deprecated: 12.0, message: "Deliberate: see Theme.followAppAppearance.")
    func setCurrent(_ appearance: NSAppearance) { NSAppearance.current = appearance }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

extension NSView {
    /// Runs `body` with this view's appearance current, so dynamic colours resolve for it (`.cgColor`).
    func withAppearance(_ body: () -> Void) {
        effectiveAppearance.performAsCurrentDrawingAppearance(body)
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}

// A borderless window, so macOS draws no title bar or 1px edge, that can still take focus.
final class FramelessWindow: NSWindow {
    // Set while filling the whole display, so AppKit doesn't push the window below the menu bar.
    var fillsScreen = false
    private var frameBeforeMinimize: NSRect?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// Asked before anything takes the keyboard, however it was asked for (a click, the key loop, a
    /// `makeFirstResponder` anywhere in the app): who gets it instead, or nil for no change. The centre
    /// diff answers for the panes it covers (ChangesDiffView.swift).
    var keyboardRedirect: ((NSResponder) -> NSResponder?)?

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        super.makeFirstResponder(responder.flatMap { keyboardRedirect?($0) } ?? responder)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        fillsScreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    // AppKit won't minimize a borderless window, so it gets a hidden title bar until it's restored.
    func minimize() {
        frameBeforeMinimize = frame
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        styleMask.insert([.titled, .fullSizeContentView])
        miniaturize(nil)
    }

    func restoreAfterMinimize() {
        guard let frame = frameBeforeMinimize else { return }
        frameBeforeMinimize = nil
        styleMask.remove([.titled, .fullSizeContentView])
        setFrame(frame, display: true)
        keepOnScreen()
    }

    // MARK: Staying on screen

    // AppKit keeps titled windows below the menu bar and on a screen, but not borderless ones. Unplugging
    // or adding a display could leave this window with its tab bar (and the window buttons, and the
    // strip that drags it) under the menu bar, out of reach. So the window fits itself to a screen
    // whenever the screens change, when it moves to another, on wake and at launch.

    /// A screen as the window sees it: its whole frame and the part not under the menu bar or Dock.
    struct ScreenArea: Equatable {
        var frame: NSRect
        var visible: NSRect
    }

    /// The screens, main first. Tests replace it with fake geometry.
    var screenAreas: () -> [ScreenArea] = {
        NSScreen.screens.map { ScreenArea(frame: $0.frame, visible: $0.visibleFrame) }
    }

    /// Whether a mouse button is down (a drag may be moving the window). Tests replace it, so the person
    /// using the Mac during a test run can't change the result.
    var mouseIsDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }

    /// While filling a display (Clotho's own full screen), a screen change calls this instead, to fill
    /// the screen it's on now.
    var onScreensChangedWhileFilling: (() -> Void)?
    private var screenObservers: [NSObjectProtocol] = []

    /// `frame` fitted to the screen it's mostly on: the same size when that fits, smaller when not, its top
    /// edge below the menu bar and all of it within the screen's visible area. A frame that's mostly off
    /// every screen goes to the middle of the main one.
    static func fitted(_ frame: NSRect, to screens: [ScreenArea]) -> NSRect {
        guard let main = screens.first else { return frame }
        func overlap(_ screen: ScreenArea) -> CGFloat {
            let common = frame.intersection(screen.frame)
            return common.isNull ? 0 : common.width * common.height
        }
        let best = screens.max { overlap($0) < overlap($1) } ?? main
        let mostlyOff = overlap(best) < frame.width * frame.height / 4
        let visible = mostlyOff ? main.visible : best.visible
        var fitted = frame
        fitted.size.width = min(frame.width, visible.width)
        fitted.size.height = min(frame.height, visible.height)
        if mostlyOff {
            fitted.origin = NSPoint(x: visible.midX - fitted.width / 2, y: visible.midY - fitted.height / 2)
        } else {
            fitted.origin.x = min(max(frame.minX, visible.minX), visible.maxX - fitted.width)
            // Keep the top where it was if it's below the menu bar, otherwise bring it down to it.
            let top = min(frame.maxY, visible.maxY)
            fitted.origin.y = max(top - fitted.height, visible.minY)
        }
        // Whole points, without growing it: round the size down and the origin down, then stay inside.
        fitted.size = NSSize(width: fitted.width.rounded(.down), height: fitted.height.rounded(.down))
        fitted.origin = NSPoint(x: max(fitted.minX.rounded(.down), visible.minX.rounded(.up)),
                                y: max(fitted.minY.rounded(.down), visible.minY.rounded(.up)))
        return fitted
    }

    /// Moves the window back within a screen if it isn't. Not while minimized, filling a display, or being
    /// dragged or resized (it tries again once the mouse is up).
    func keepOnScreen() {
        guard !isMiniaturized else { return }
        if fillsScreen { return onScreensChangedWhileFilling?() ?? () }
        if mouseIsDown() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.keepOnScreen() }
            return
        }
        let fitted = Self.fitted(frame, to: screenAreas())
        guard fitted != frame else { return }
        log("window: moved from \(NSStringFromRect(frame)) to \(NSStringFromRect(fitted)) to stay on screen")
        setFrame(fitted, display: true)
    }

    /// Starts fitting the window to a screen whenever the screens change or the Mac wakes. macOS can still
    /// be rearranging displays when the notice arrives, so it looks again a moment later.
    func startKeepingOnScreen() {
        guard screenObservers.isEmpty else { return }
        let check: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.keepOnScreen()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.keepOnScreen() }
            }
        }
        screenObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                      object: nil, queue: .main, using: check))
        screenObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification,
                                                                      object: self, queue: .main, using: check))
        screenObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                                 object: nil, queue: .main, using: check))
        keepOnScreen()
    }

    /// Zoom: fills the screen's visible area, or goes back to the frame from before. A window that's off
    /// its screen comes back onto it first, so Zoom (and a double-click on the tab bar) always gets the
    /// window back within reach.
    private var frameBeforeZoom: NSRect?

    func toggleZoom() {
        let screens = screenAreas()
        let fitted = Self.fitted(frame, to: screens)
        if fitted != frame {
            frameBeforeZoom = nil
            return setFrame(fitted, display: true, animate: true)
        }
        let visible = screens.first { $0.frame.intersects(frame) && $0.visible.contains(frame) }?.visible ?? screens.first?.visible ?? frame
        if let before = frameBeforeZoom, frame.equalTo(visible.integral) {
            frameBeforeZoom = nil
            setFrame(Self.fitted(before, to: screens), display: true, animate: true)
        } else {
            frameBeforeZoom = frame
            setFrame(visible.integral, display: true, animate: true)
        }
    }
}

// The close, minimize and full-screen buttons in the top-left corner, always shown. Like the standard
// ones, their symbols appear while the pointer is over the group. Same size and left inset as a titled
// window's (14 pt, 9 pt in, 20 pt apart on macOS 26), centred on the tab bar (WindowChromeTests).
final class WindowButtons: NSView {
    private var buttons: [NSButton] = []
    private var hovering = false

    // The window is borderless, so these are free-standing copies of the standard buttons.
    init(target: AnyObject, close: Selector, minimize: Selector, fullScreen: Selector) {
        super.init(frame: .zero)
        let mask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let specs: [(NSWindow.ButtonType, Selector)] = [(.closeButton, close), (.miniaturizeButton, minimize), (.zoomButton, fullScreen)]
        for (index, (type, action)) in specs.enumerated() {
            guard let button = NSWindow.standardWindowButton(type, for: mask) else { continue }
            button.target = target
            button.action = action
            button.setFrameOrigin(NSPoint(x: 9 + CGFloat(index) * 20, y: 0))
            addSubview(button)
            buttons.append(button)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    static let width: CGFloat = 9 + 3 * 20

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }

    // AppKit asks the buttons' superview whether to draw their ×, − and full-screen symbols.
    @objc func _mouseInGroup(_ button: NSButton) -> Bool { hovering }

    override func layout() {
        super.layout()
        for button in buttons {
            button.setFrameOrigin(NSPoint(x: button.frame.minX, y: ((bounds.height - button.frame.height) / 2).rounded()))
        }
    }

    // Clickable even when the window isn't active yet.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setHovering(_ value: Bool) {
        hovering = value
        buttons.forEach { $0.needsDisplay = true }
    }
}

/// "Clotho Dev.app" (build-app.sh --dev) keeps its log and workspaces apart from the installed app.
let isDevBuild = Bundle.main.object(forInfoDictionaryKey: "ClothoDevBuild") as? Bool == true

/// Where `log` writes: ~/Library/Logs/Clotho.log (Clotho Dev.log for the dev build). Unit tests write to
/// a file in the temp folder, so they never add lines to the installed app's log. A static, not a
/// top-level `let`: main.swift's globals are set only when its top-level code runs, which tests never do.
enum LogFile {
    static let url: URL = {
        if NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory.appendingPathComponent("clotho-tests.log")
        }
        let devBuild = Bundle.main.object(forInfoDictionaryKey: "ClothoDevBuild") as? Bool == true
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/\(devBuild ? "Clotho Dev" : "Clotho").log")
    }()
}

// Appends a line to the log (LogFile.url) so problems can be diagnosed.
func log(_ message: String) {
    let url = LogFile.url
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    if let handle = try? FileHandle(forWritingTo: url) {
        appendLogLine(line, to: handle)
        try? handle.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Adds `line` at the end of the log. A line that can't be written (a full disk, a handle gone bad) is
/// dropped: the throwing calls, because the old `seekToEndOfFile()` and `write(_:)` raise an exception
/// Swift can't catch, and logging must never end the app.
@discardableResult
func appendLogLine(_ line: String, to handle: FileHandle) -> Bool {
    do {
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
        return true
    } catch {
        return false
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static let cornerRadius: CGFloat = 12

    var window: FramelessWindow!
    var container: NSView!
    var notchExtension: NSView!
    var notchHeight: NSLayoutConstraint!
    var sidebar: SidebarView!
    var sidebarWidth: NSLayoutConstraint!
    /// Hidden, the sidebar slides out to the left (this goes to minus its width); it keeps its width, so
    /// its contents are never squeezed to nothing (at width 0 its wrapping labels sent AutoLayout round
    /// in circles until AppKit threw, SidebarLayoutTests).
    var sidebarLeading: NSLayoutConstraint!
    var isSidebarHidden: Bool { (sidebarLeading?.constant ?? 0) < 0 }
    var tabBar: TabBarView!
    var tabBarLeading: NSLayoutConstraint!
    var sidebarToggle: QuietButton?
    /// The file sidebar on the right (FileSidebar.swift), its toggle and where it sits.
    var fileSidebar: FileSidebarView!
    var fileSidebarToggle: QuietButton?
    var fileSidebarWidth: NSLayoutConstraint!
    var fileSidebarTrailing: NSLayoutConstraint!
    var tabBarTrailing: NSLayoutConstraint!
    /// What changed in the focused pane's work tree: the inspector's Changes and the centre diff read it.
    lazy var changesModel: ChangesModel = {
        let model = ChangesModel()
        model.isAppActive = { NSApp.isActive }
        model.backend = { [weak self] key in self?.connections[key]?.store.backend }
        model.paneGit = { [weak self] key, pane in
            guard let self, let store = connections[key]?.store, let found = store.state.pane(pane), found.exited == nil else { return (false, nil) }
            return (true, git(pane, in: store))
        }
        // The fallback for the change token (clothod 0.1.33): a look again when the app or its window
        // comes back. Without the token it does nothing.
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak model] note in
                MainActor.assumeIsolated {
                    if let window = note.object as? NSWindow, window !== self?.window { return }
                    model?.revisit()
                }
            }
        }
        return model
    }()
    /// A changed file's side-by-side diff, over the pane area while it shows (ChangesDiffView.swift).
    var changesDiff: ChangesDiffView!
    /// Where the focus and the list were when the centre diff opened: it closes when either moves.
    var changesDiffOpened: (machine: MachineKey, focus: Focus, target: PaneID?)?
    /// Inline file preview (HTML, Markdown, code, images, PDFs) over the pane area (FilePreviewView.swift).
    var filePreview: FilePreviewView!
    /// Where the focus was when the inline file preview opened: it closes when focus moves.
    var filePreviewOpened: (machine: MachineKey, focus: Focus)?
    /// The Overview: every agent's card, over the window under the window buttons (OverviewView.swift,
    /// Overview.swift). Hidden until View ▸ Overview.
    var overview: OverviewView!
    /// Set during the 160ms fade-out animation so `isOverviewShown` flips to false synchronously.
    var overviewClosing = false
    /// Cached changed files per pane for the Overview Spacebar Quick Look drawer.
    var overviewQuickLookFiles: [PaneKey: [OverviewQuickLookFile]] = [:]
    var overviewQuickLookGitSnapshot: [PaneKey: PaneGit] = [:]
    var overviewQuickLookInFlight: Set<PaneKey> = []
    /// What each machine's peek subscription names while the Overview shows: the panes, the daemon
    /// instance, and the requested line count (`PeekLines.requested` vs `PeekLines.detailRequested`).
    var overviewPeeks: [MachineKey: (panes: [PaneID], instance: String?, lines: Int)] = [:]
    /// The last lines each pane's daemon sent while the Overview shows, as sent.
    var overviewPeekLines: [PaneKey: [String]] = [:]
    /// Each machine's peek requests still on their way, one after another (`sendOverviewPeek`): the last
    /// one's task and number. Machines don't wait for each other.
    var overviewPeekRequests: [MachineKey: (serial: Int, task: Task<Void, Never>)] = [:]
    var overviewPeekSerial = 0
    var overviewSeenObservers: [NSObjectProtocol] = []
    /// Where the focus was when the inspector's list took the keyboard: it keeps it only while the focus
    /// stays there (`inspectorKeepsKeyboard`).
    var inspectorHold: FocusPlace?
    /// The focus as the last sync saw it.
    var lastSyncedFocus: FocusPlace?
    /// The worktree Tab being made, if one is (Worktree.swift): one at a time.
    var worktreeCreation: WorktreeCreation?
    /// Remote files opened through local copies, made on first use.
    var remoteEditsStore: RemoteEdits?
    var openingFiles: Set<String> = []
    var shownConflicts: Set<String> = []
    var openFileCleanupTimer: Timer?
    var splitView: SplitLayoutView!
    var emptyLabel: NSTextField!
    /// A workspace with no tabs, or a machine with no workspaces (EmptyState.swift).
    var emptyState: EmptyStateView!
    var shortcutsOverlay: ShortcutsOverlay?
    var quickOpen: QuickOpenOverlay?
    var fileBrowser: FileBrowserOverlay?
    var keyMonitor: Any?
    var settingsWindow: SettingsWindowController?
    var pushLogWindow: PushLogWindowController?
    var menuBarController: MenuBarController?
    /// Answers to Antigravity's picker questions, by Pane (AgentAnswers.swift).
    let agentAnswers = AgentAnswerCenter()
    /// The last "the agent is asking a question" shown for a typed reply that didn't go (Agents.swift).
    var lastQuestionPendingNotice: (key: PaneKey, text: String)?
    /// Additional secondary Clotho windows (workspaces or Overview on other displays).
    var secondaryWindows: [MainWindowController] = []
    /// Unified View system (`ViewModel`, `ViewStore`, `ViewCanvasView`, peer `ClothoWindowController`s).
    var useUnifiedViews = true
    lazy var viewStore: ViewStore = AppDelegate.makeViewStore()
    var primaryWindowID: ClothoWindowID = UUID()
    var viewWindowBar: ViewWindowBar!
    var viewCanvas: ViewCanvasView!
    var primaryGroupViews: [ViewGroupID: ViewGroupView] = [:]
    var peerWindows: [ClothoWindowID: ClothoWindowController] = [:]
    var viewFilePreviews: [ViewID: FilePreviewView] = [:]
    var viewDiffViews: [ViewID: ChangesDiffView] = [:]
    var turnReviewDrawer: TurnReviewDrawerView?
    var turnReviewState: (paneKey: PaneKey, pinnedTurnID: UInt64?, card: BriefingTurnCard?)?
    var onboarding: OnboardingController?
    /// Saved layout state while Zen / Focus Mode (`⇧⌘Z`) is active.
    var zenRestore: (sidebarHidden: Bool, inspectorShown: Bool, tabKey: TabKey?, previousMaximized: PaneID?)?
    /// Last focus/connection snapshot sent through `UserPresence` (`UserPresence.swift`).
    var lastPresenceSync: PresenceSyncState?
    /// Per-machine serialized latest-wins pump for `client.presence` RPCs (`UserPresence.swift`).
    let presenceSender = PresenceSender()
    /// Delivered-notification removal hook (overridden in tests).
    var removeDeliveredNotifications: ([String]) -> Void = { ids in
        guard !ids.isEmpty, Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }
    /// Notification delivery hook (overridden in tests to inspect built `UNNotificationRequest`s).
    var postUserNotification: ((UNNotificationRequest) -> Void)?
    /// Dynamic choice notification categories registered for recent `AskUserQuestion` prompts (capped to 12).
    var dynamicNotificationCategories: [UNNotificationCategory] = []
    /// Hook for tests to inspect registered `UNNotificationCategory` sets without an app bundle.
    var setNotificationCategoriesHook: ((Set<UNNotificationCategory>) -> Void)?
    /// Purely in-memory ring of recent terminal pastes (`⇧⌘V` Paste History).
    var pasteHistory = PasteHistoryBuffer()
    /// Popover displaying `pasteHistory` (`PasteHistoryPopover.swift`).
    var pasteHistoryPopover: NSPopover?
    /// Disk-backed launch cache (`LaunchCache.swift`) for instant restore before SSH connects.
    var launchCache = LaunchCache()
    var launchCacheSaveWork: DispatchWorkItem?
    /// Warm pane retention manager keeping up to 6 recently hidden panes subscribed for 15s (`PaneView.swift`).
    let warmPaneRetention = WarmPaneRetention()
    var notificationAuthorizationRequested = false
    var agentHistoryWindows: [PaneKey: AgentHistoryWindowController] = [:]
    lazy var updates = Updates()
    let transfers = TransferManager()
    var transferToast: TransferToast!

    // One daemon connection per machine (see MachineConnections.swift); the window shows the focused one.
    var connections: [MachineKey: MachineConnection] = [:]
    var focusedMachine: MachineKey = AppDelegate.localKey {
        didSet { UserDefaults.standard.set(focusedMachine, forKey: "FocusedMachine") }
    }
    var networkMonitor: NWPathMonitor?
    var localDaemon: LocalDaemon?
    var remoteInstallers: [MachineKey: RemoteInstaller] = [:]
    var warnedMachines: Set<String> = []
    let notificationDelegate = AgentNotificationDelegate()
    let agentsMenuDelegate = AgentsMenuDelegate()
    /// Machines where agents have reported through hooks, so setup isn't offered again.
    var hookSourcedMachines: Set<MachineKey> = []
    /// `hooks status` per machine, and what is being installed or removed (AgentHooks.swift).
    let agentHooks = AgentHooksState()
    var lastAgentNotification: [String: (state: AgentInfo.State, date: Date)] = [:]
    /// Notifications waiting for the daemon's summary (Agents.swift).
    lazy var summaryHold = SummaryHold(current: { [weak self] key in
        self?.connections[key.machine]?.store.state.pane(key.pane)?.agent
    }, post: { [weak self] key, info in
        self?.postAgentNotice(machine: key.machine, pane: key.pane, info: info)
    })
    /// Machines whose daemon runs an older build than the one installed, waiting for the user.
    var pendingDaemonUpdates: Set<MachineKey> = []
    /// Machines whose legacy holder needs a clothod restart to finish an update, waiting for the user.
    var pendingHolderRestarts: Set<MachineKey> = []
    /// Machines whose shells run outside the login session, waiting for the user's OK to restart them.
    var pendingShellRestarts: Set<MachineKey> = []
    var agentClock: Timer?
    var upgradeNoticeMachines: Set<MachineKey> = []
    var noticeBar: NoticeBar?
    /// Moves the panes down while a notice shows, so it never covers them.
    var splitTop: NSLayoutConstraint!
    var tabBarHeight: NSLayoutConstraint!
    var termSource: DispatchSourceSignal?
    var lastRemoteReconnect = Date.distantPast
    var paneHosts: [PaneKey: PaneHostView] = [:]
    // Maximize is a per-window view state, not part of the daemon's model.
    var maximized: [TabKey: PaneID] = [:]
    // Saved machines' last connection check, by machine id.
    var machineStatus: [String: MachineStatus] = [:]
    var lastMachineCheck = Date.distantPast

    static let defaultFontSize: CGFloat = 13
    var fontSize: CGFloat {
        get {
            let saved = UserDefaults.standard.double(forKey: "FontSize")
            return saved > 0 ? saved : Self.defaultFontSize
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: "FontSize") }
    }
    var windowedFrame: NSRect?
    var firstResponderObservation: NSKeyValueObservation?
    /// Tells the daemon which pane the user focused here (PaneFocus.swift).
    var paneFocusReporter: PaneFocusReporter?
    var paneFocusObservers: [NSObjectProtocol] = []
    var paneFocusClickMonitor: Any?
    var appearanceObservation: NSKeyValueObservation?

    // Carries settings over, once, from the "Clotho Next" builds that ran beside the herdr-based app
    // (bundle id app.clotho.desktop.next), without replacing anything already set here.
    func migrateLegacyPreferences() {
        let defaults = UserDefaults.standard
        // The sidebar's Agents panel is gone (the inbox took its place), and its settings with it.
        for key in ["ShowAgentsPanel", "AgentsPanelHeight", "AgentsOthersExpanded"] { defaults.removeObject(forKey: key) }
        guard !isDevBuild else { return }
        guard !defaults.bool(forKey: "MigratedNextPreferences") else { return }
        let legacy = defaults.persistentDomain(forName: "app.clotho.desktop.next") ?? [:]
        let keys = ["FontSize", "LocalBrowserPath", "HideSidebar", "NSWindow Frame ClothoMainWindow"]
            + legacy.keys.filter { $0.hasPrefix("SkipCloseConfirm.") }
        for key in keys where defaults.object(forKey: key) == nil {
            if let value = legacy[key] { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: "MigratedNextPreferences")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateLegacyPreferences()
        NSApp.appearance = Theme.Mode.current.appearance
        Theme.followAppAppearance()
        // Before anything saves a window frame or a focused machine.
        let firstRun = OnboardingController.isFirstRun()
        buildMenu()
        Self.registerBundledFonts()
        #if CLOTHO_TAILNET
        TailnetTestController.appLaunched()
        #endif

        let frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        window = FramelessWindow(
            contentRect: frame,
            styleMask: [.borderless, .resizable, .miniaturizable, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = isDevBuild ? "Clotho Dev" : "Clotho"
        window.delegate = self
        // Transparent window with a rounded content layer; the shadow follows the rounded shape.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        // Native full screen keeps content below the camera notch, so the app defaults to notch-fill
        // unless the user enables Native macOS Full Screen in Settings > General.
        applyFullScreenBehavior(to: window)
        window.setFrameAutosaveName("ClothoMainWindow")
        if !window.setFrameUsingName("ClothoMainWindow") {
            window.center()
        }
        // A frame saved on another display arrangement may be off screen or under the menu bar now.
        window.onScreensChangedWhileFilling = { [weak self] in
            guard let self, windowedFrame != nil, let screen = window.screen ?? NSScreen.main else { return }
            window.setFrame(screen.frame, display: true)
            setNotchExtension(for: screen)
        }
        window.startKeepingOnScreen()

        container = NSView(frame: frame)
        container.wantsLayer = true
        container.layer?.backgroundColor = Theme.background.cgColor
        container.layer?.cornerRadius = Self.cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true

        // In full screen on a notched display, a strip in the chrome color fills the space beside the notch.
        notchExtension = NSView()
        notchExtension.wantsLayer = true
        notchExtension.layer?.backgroundColor = Theme.sidebar.cgColor
        notchExtension.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(notchExtension)
        notchHeight = notchExtension.heightAnchor.constraint(equalToConstant: 0)

        sidebar = SidebarView()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        // Drag to reorder (Drag.swift), against daemons with `move`; optimistic, like focus.
        sidebar.canDrag = { [weak self] key in self?.connections[key]?.store.features.contains(.move) == true }
        sidebar.onMoveWorkspace = { [weak self] key, id, index in self?.move(.workspace(id, index: index), on: key) }
        sidebar.onMoveTab = { [weak self] key, tab, workspace in
            // To the end of the workspace it's dropped on; the user stays where they are.
            let count = self?.connections[key]?.store.state.workspace(workspace)?.tabs.count ?? 0
            self?.move(.tab(tab, workspace: workspace, index: count, focus: false), on: key)
        }
        sidebar.onSelect = { [weak self] key, id in
            self?.focusNow(.workspace(id), on: key, trace: "workspace \(id)")
        }
        sidebar.onRename = { [weak self] key, id, name in
            guard let store = self?.connections[key]?.store else { return }
            Task { try? await store.backend.renameWorkspace(id, name: name) }
        }
        sidebar.onEditingEnded = { [weak self] in self?.focusTerminalAfterEdit() }
        sidebar.onFocusTerminal = { [weak self] in
            guard let self else { return }
            returnKeyboardToPanes()
        }
        sidebar.onClose = { [weak self] key, id in
            self?.focus(machine: key)
            self?.closeWorkspace(id)
        }
        sidebar.onNewTab = { [weak self] key, workspace in self?.newTab(in: workspace, on: key) }
        sidebar.onOpenInNewWindow = { [weak self] key, workspace in
            _ = self?.openWorkspaceInNewWindow(machine: key, workspace: workspace)
        }
        sidebar.workspaceNotifyMenu = { [weak self] key, workspace in
            self?.notificationsMenuItem(scope: .workspace, id: workspace, on: key)
        }
        sidebar.onConnect = { [weak self] key in
            guard let self, let machine = remoteMachines.first(where: { $0.key == key }) else { return }
            // Shows the machine's workspaces; a first one only if it has none.
            connect(machine, show: true)
        }
        sidebar.onAddMachine = { [weak self] in self?.addMachine(nil) }
        sidebar.onCreateWorkspace = { [weak self] key in self?.createWorkspace(on: key) }
        wireSettingsButtons(sidebar)
        sidebar.onReconnect = { [weak self] in self?.reconnect($0) }
        sidebar.footer.onSetAppearance = { [weak self] in self?.setAppearance($0) }
        sidebar.footer.onOverview = { [weak self] in self?.toggleOverview(nil) }
        sidebar.onOpenAgent = { [weak self] machine, pane in self?.openAgent(machine: machine, pane: pane) }
        sidebar.onReplyAgent = { [weak self] machine, pane in self?.promptReply(machine: machine, pane: pane) }
        sidebar.onResolveAgent = { [weak self] machine, pane in self?.resolveAgent(machine: machine, pane: pane) }
        sidebar.onMuteAgent = { [weak self] machine, pane in self?.muteAgent(machine: machine, pane: pane, muted: true) }
        sidebar.agentRowMenu = { [weak self] machine, pane, canReply in
            self?.agentMenu(machine: machine, pane: pane, canReply: canReply) ?? NSMenu()
        }
        sidebar.agentsMenu = { [weak self] in self?.agentsNotificationMenu() ?? NSMenu() }
        sidebar.machineMenu = { [weak self] key in self?.menu(forMachine: key) ?? NSMenu() }
        ComputerName.observe()
        NotificationCenter.default.addObserver(forName: ComputerName.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        NotificationCenter.default.addObserver(forName: Machine.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        NotificationCenter.default.addObserver(forName: WorkspaceHighlights.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        container.addSubview(sidebar)
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: savedSidebarWidth)
        sidebarLeading = sidebar.leadingAnchor.constraint(equalTo: container.leadingAnchor,
                                                          constant: UserDefaults.standard.bool(forKey: "HideSidebar") ? -savedSidebarWidth : 0)
        sidebar.onResize = { [weak self] width in
            guard let self else { return }
            sidebarWidth.constant = min(max(width.rounded(), Self.sidebarMinimumWidth), Self.sidebarMaximumWidth)
        }
        // Slid out, it's hidden too, so nothing of it draws or takes clicks.
        sidebar.isHidden = isSidebarHidden
        sidebar.onResizeEnd = { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(Double(sidebarWidth.constant), forKey: "SidebarWidth")
        }

        tabBar = TabBarView()
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        // Dragging tabs to reorder them (Drag.swift), against daemons with `move`.
        tabBar.canDrag = { [weak self] in self.map { $0.store.features.contains(.move) } ?? false }
        tabBar.onMoveTab = { [weak self] tab, index in
            guard let self else { return }
            move(.tab(tab, workspace: nil, index: index, focus: false), on: focusedMachine)
        }
        tabBar.onSelect = { [weak self] id in
            guard let self else { return }
            focusNow(.tab(id), on: focusedMachine, trace: "tab bar \(id)")
        }
        tabBar.onClose = { [weak self] id in self?.closeTab(id) }
        tabBar.onRename = { [weak self] id, title in
            self?.run { try await $0.renameTab(id, title: title.isEmpty ? nil : title) }
        }
        tabBar.onEditingEnded = { [weak self] in self?.focusTerminalAfterEdit() }
        tabBar.onNewTab = { [weak self] in self?.newTab(nil) }
        tabBar.tabContextMenu = { [weak self] id in self?.tabMenu(for: id) ?? NSMenu() }
        installKeyMonitor()
        container.addSubview(tabBar)
        tabBarLeading = tabBar.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor)

        splitView = SplitLayoutView()
        splitView.translatesAutoresizingMaskIntoConstraints = false
        splitView.onRatioChange = { [weak self] split, ratio in self?.run { try await $0.setRatio(split, ratio: ratio) } }
        container.addSubview(splitView)

        emptyLabel = NSTextField(labelWithString: "")
        emptyLabel.textColor = Theme.dimText
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyLabel)
        emptyState = EmptyStateView()
        emptyState.isHidden = true
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(emptyState)
        let diff = makeChangesDiff()
        let preview = makeFilePreview()

        let corner = WindowButtons(
            target: self,
            close: #selector(closeWindow(_:)),
            minimize: #selector(minimizeWindow(_:)),
            fullScreen: #selector(toggleFullScreen(_:))
        )
        corner.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(corner)
        // The sidebar's show/hide button in the title row (SidebarToggle.swift).
        let toggle = Self.makeSidebarToggle { [weak self] in self?.showOrHideSidebar(self?.sidebarToggle) }
        container.addSubview(toggle)
        sidebarToggle = toggle

        splitTop = splitView.topAnchor.constraint(equalTo: tabBar.bottomAnchor)
        tabBarHeight = tabBar.heightAnchor.constraint(equalToConstant: TabBarView.height)
        NSLayoutConstraint.activate([
            notchExtension.topAnchor.constraint(equalTo: container.topAnchor),
            notchExtension.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            notchExtension.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            notchHeight,
            sidebar.topAnchor.constraint(equalTo: notchExtension.bottomAnchor),
            sidebarLeading,
            sidebar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            sidebarWidth,
            tabBar.topAnchor.constraint(equalTo: notchExtension.bottomAnchor),
            tabBarLeading,
            tabBarHeight,
            splitTop,
            splitView.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            emptyState.topAnchor.constraint(equalTo: splitView.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: splitView.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: splitView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: splitView.trailingAnchor),
            diff.topAnchor.constraint(equalTo: splitView.topAnchor),
            diff.bottomAnchor.constraint(equalTo: splitView.bottomAnchor),
            diff.leadingAnchor.constraint(equalTo: splitView.leadingAnchor),
            diff.trailingAnchor.constraint(equalTo: splitView.trailingAnchor),
            preview.topAnchor.constraint(equalTo: splitView.topAnchor),
            preview.bottomAnchor.constraint(equalTo: splitView.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: splitView.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: splitView.trailingAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: splitView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: splitView.centerYAnchor),
            corner.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            corner.topAnchor.constraint(equalTo: sidebar.topAnchor),
            corner.widthAnchor.constraint(equalToConstant: WindowButtons.width),
            // Centred on the tab bar, as a titled window centres its buttons in its title bar.
            corner.heightAnchor.constraint(equalTo: tabBar.heightAnchor),
        ] + Self.sidebarToggleConstraints(toggle, corner: corner, sidebar: sidebar) + makeFileSidebar(corner: corner))
        // The Overview, hidden, over all of that: the sidebar, the tab bar, the panes, both toggles and
        // the inspector. The window buttons go back on top of it, so they stay. Overlays added later (the
        // command bar, the shortcuts card, the file browser, a notice's sheet) land above it as before.
        let overview = makeOverview()
        container.addSubview(corner, positioned: .above, relativeTo: overview)
        NSLayoutConstraint.activate([
            overview.topAnchor.constraint(equalTo: notchExtension.bottomAnchor),
            overview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            overview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            overview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        updateTabBarInset()
        setupUnifiedViewsInPrimaryWindow()

        window.contentView = container
        installTransferToast()
        startOpenFileCleanup()
        // Testing aid: LaunchInBackground=YES shows the window behind others without taking keyboard focus,
        // so scripted runs never catch keystrokes meant for another app.
        if UserDefaults.standard.bool(forKey: "LaunchInBackground") {
            window.orderBack(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if UserDefaults.standard.bool(forKey: "StartFullScreen") {
            toggleFullScreen(nil)
        }

        installPaneFocusReporting()
        menuBarController = MenuBarController(app: self)
        menuBarController?.applyConfiguration()
        // An answer began, went or was refused: the Needs you card and the Pane's answer bar draw it.
        agentAnswers.onChange = { [weak self] _ in self?.sync() }
        firstResponderObservation = window.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.firstResponderChanged() }
        }
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.appearanceChanged() } }
        }
        // A write to a pipe or socket whose other end is gone must fail with EPIPE, never end the app.
        // Before any machine connects, so no early write can meet the default action.
        signal(SIGPIPE, SIG_IGN)
        let (backend, daemon) = Self.makeBackend()
        localDaemon = daemon
        addSession(MachineConnection(machine: .local, backend: backend))
        startBackend()
        // Remote machines that were connected last time connect again, and focus returns where it was.
        for machine in remoteMachines where connectedMachineIDs.contains(machine.key) { connect(machine) }
        if let saved = UserDefaults.standard.string(forKey: "FocusedMachine"), connections[saved] != nil { focusedMachine = saved }
        watchForWakeAndNetworkChanges()
        setUpAgentNotifications()
        installAgentsMenu()
        // A plain `kill` quits normally, so the dev build's cleanup runs then too.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            log("quitting: SIGTERM")
            NSApp.terminate(nil)
        }
        term.resume()
        termSource = term
        runTestScripts()
        checkMachinesIfStale()
        showOnboardingIfFirstRun(firstRun: firstRun)
        _ = updates

        if UserDefaults.standard.bool(forKey: "ShowShortcuts") { showShortcuts(nil) }
        if UserDefaults.standard.bool(forKey: "ShowFiles") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.showFileBrowser(nil) }
        }
        // Testing aid: TestCopy="machine|source path|destination folder[|replace]" copies through the transfer
        // pipeline. "remote:/path" as the source downloads from the machine; "other:/path" as the
        // destination (a saved machine's name) copies between two remote machines through the app.
        if let spec = UserDefaults.standard.string(forKey: "TestCopy")?.components(separatedBy: "|"), spec.count >= 3,
           let machine = Machine.all().first(where: { $0.label == spec[0] }) {
            Task { @MainActor in
                let fromRemote = spec[1].hasPrefix("remote:")
                let source = Location(machine: fromRemote ? machine : .local, path: fromRemote ? String(spec[1].dropFirst(7)) : spec[1])
                var dest = Location(machine: fromRemote ? .local : machine, path: spec[2])
                if let colon = spec[2].firstIndex(of: ":"),
                   let other = Machine.all().first(where: { $0.label == String(spec[2][..<colon]) }) {
                    dest = Location(machine: other, path: String(spec[2][spec[2].index(after: colon)...]))
                }
                // Once both machines can share files (or after two minutes, to show why not).
                for _ in 0 ..< 120 where (try? self.fileBackend(for: source.machine)) == nil || (try? self.fileBackend(for: dest.machine)) == nil {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                log("TestCopy: \(source.machine.label):\(source.path) → \(dest.machine.label):\(dest.path)")
                let started = Date()
                let done = { (ok: Bool) in log("TestCopy finished ok=\(ok) in \(Int(Date().timeIntervalSince(started)))s") }
                // A fourth field "replace" skips the Replace/Skip question (a rerun that should resume).
                if spec.count > 3, spec[3] == "replace" {
                    self.transfers.start(title: "TestCopy", sources: [source], to: dest, conflict: .replace, onFinish: done)
                } else {
                    self.copy([source], to: dest, then: done)
                }
            }
        }
        // Testing aid: RunShortcuts="New Tab,Split Right" fires those menu items, a second apart.
        if let titles = UserDefaults.standard.string(forKey: "RunShortcuts")?.components(separatedBy: ",") {
            for (i, title) in titles.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2 + Double(i)) {
                    let items = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
                    guard let item = items.first(where: { $0.title == title }), let action = item.action else {
                        log("RunShortcuts: no menu item \(title)")
                        return
                    }
                    log("RunShortcuts: \(title)")
                    NSApp.sendAction(action, to: nil, from: item)
                }
            }
        }
    }

    // Testing aids: TypeText="vim\\r|:q\\r" sends each step to the focused pane (\\r is Return, \\e is Esc),
    // and ResizeWindow="900x600|1400x900" sets the window size; both start after 3 seconds, 2 seconds apart.
    // A TypeText step "key:shift+return" instead posts that key as a key event, which goes through the
    // window's key handling like a real press (modifiers shift, cmd, ctrl, alt; keys return, enter, tab,
    // esc, delete, left, right, a, c, v),
    // "type:new name" posts those characters as key events, for typing into whatever has focus, and
    // "click:600,300" clicks at that point of the window (from its bottom-left corner), "rclick:600,300"
    // right-clicks, and either takes modifiers after the point, as in "click:600,300,ctrl" or
    // "rclick:600,300,alt". "menu:Paste" picks that item of the focused pane's right-click menu, and
    // "drop:/path/file" handles that file as if dropped on the focused pane. "resolve:0" presses the
    // Agents checkmark for the focused machine's first pane. "scrollback:5000" opens Settings and sets the
    // focused machine's scrollback through it.
    func runTestScripts() {
        let decode = { (text: String) in text.replacingOccurrences(of: "\\r", with: "\r").replacingOccurrences(of: "\\e", with: "\u{1b}") }
        for (i, step) in (UserDefaults.standard.string(forKey: "TypeText")?.components(separatedBy: "|") ?? []).enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(i) * 2) { [self] in
                // Steps that type into a pane need one; the others (shots, keys, appearance) run without.
                guard !step.isEmpty else { return }
                let pane = store.focusedPane?.id ?? 0
                log("TypeText: \(step)")
                if step.hasPrefix("key:") { return postTestKey(String(step.dropFirst(4))) }
                if step.hasPrefix("type:") { return postTestText(String(step.dropFirst(5))) }
                if step.hasPrefix("click:") { return postTestClick(String(step.dropFirst(6))) }
                if step.hasPrefix("rclick:") { return postTestClick(String(step.dropFirst(7)), right: true) }
                if step.hasPrefix("menu:") { return runPaneMenuItem(String(step.dropFirst(5))) }
                // "quick:dev api" opens quick open with that query and logs the results; "quick:" + "open" picks the top one.
                if step.hasPrefix("quick:") {
                    let query = String(step.dropFirst(6))
                    // "quick:close" dismisses it, so the next "quick:" lists the model as it is then.
                    if query == "close" { return quickOpen?.cancel() ?? () }
                    // "quick:down|up|right|left|tab|backtab|altreturn" press that key in it.
                    let keys: [String: Selector] = [
                        "down": #selector(NSResponder.moveDown(_:)), "up": #selector(NSResponder.moveUp(_:)),
                        "right": #selector(NSResponder.moveRight(_:)), "left": #selector(NSResponder.moveLeft(_:)),
                        "tab": #selector(NSResponder.insertTab(_:)), "backtab": #selector(NSResponder.insertBacktab(_:)),
                        "altreturn": #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
                    ]
                    if let selector = keys[query] {
                        guard let field = quickOpen.flatMap({ $0.window?.firstResponder as? NSTextView }), let control = quickOpen?.fieldForTesting else { return }
                        _ = quickOpen?.control(control, textView: field, doCommandBy: selector)
                        let row = quickOpen.flatMap { bar in bar.selectedEntry.map { "\($0.item.kind) \($0.item.title)" } } ?? "none"
                        return log("command bar: \(query) → \(row), focus \(store.focusedTab.map { store.displayTitle(of: $0) } ?? "none")")
                    }
                    if quickOpen == nil { showQuickOpen(nil) }
                    if query == "\r" || query == "open" { return quickOpen?.open() ?? () }
                    // "quick:beside" presses ⌘↩ on the selected row.
                    if query == "beside" { return quickOpen?.openBeside() ?? () }
                    quickOpen?.setQuery(query)
                    return log("quick open \"\(query)\": " + (quickOpen?.results.map { "\($0.entry.item.kind) \($0.entry.item.title) [\($0.entry.item.subtitle)]" }.joined(separator: " | ") ?? ""))
                }
                // "find:text" opens the focused pane's find bar and searches; "find:next" / "find:prev" step.
                if step.hasPrefix("find:") {
                    let what = String(step.dropFirst(5))
                    guard let host = focusedPaneHost else { return log("TypeText: no pane to search") }
                    if what == "close" { return host.hideFind() }
                    if what == "next" || what == "prev" {
                        host.search?.step(older: what == "next")
                        return log("find: current \(host.search?.current.map(String.init) ?? "none") of \(host.search?.matches.count ?? 0)")
                    }
                    host.showFind()
                    host.search?.bar.field.stringValue = what
                    host.search?.search(now: true)
                    return
                }
                if step.hasPrefix("history:") {
                    let panes = store.state.panes.map(\.id)
                    guard let index = Int(step.dropFirst(8)), index < panes.count else { return log("TypeText: no pane \(step)") }
                    return showAgentHistory(machine: focusedMachine, pane: panes[index])
                }
                // "shot:/path.png" saves an image of the main window alone; "shot:panel:/path.png" the other
                // visible window (Settings, a history panel).
                // "notice:Title" presses the notice bar's button with that title.
                if step.hasPrefix("notice:") {
                    let title = String(step.dropFirst(7))
                    func find(_ view: NSView) -> NSButton? {
                        if let button = view as? NSButton, button.title == title { return button }
                        return view.subviews.lazy.compactMap(find).first
                    }
                    guard let button = noticeBar.flatMap(find) else { return log("TypeText: no notice button \(title)") }
                    return button.performClick(nil)
                }
                if step.hasPrefix("shot:") {
                    let rest = String(step.dropFirst(5))
                    if rest.hasPrefix("panel:") {
                        let other = NSApp.windows.first { $0 !== window && $0.isVisible && $0.contentView != nil }
                        guard let view = other?.contentView else { return log("shot: no panel") }
                        return saveSnapshot(of: view, to: String(rest.dropFirst(6)))
                    }
                    return saveSnapshot(of: container, to: rest)
                }
                // "paneshot:/path.png": the focused pane as it draws itself (terminal, highlights, find bar).
                if step.hasPrefix("paneshot:"), let host = focusedPaneHost,
                   let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(step.dropFirst(9))))
                    return log("snapshot saved \(step.dropFirst(9))")
                }
                if step.hasPrefix("appearance:"), let mode = Theme.Mode(rawValue: String(step.dropFirst(11))) {
                    return setAppearance(mode)
                }
                if step.hasPrefix("zoom:"), let factor = Double(step.dropFirst(5)) {
                    setUIScale(CGFloat(factor))
                    if UserDefaults.standard.bool(forKey: "LogSidebar") { logChromeFrames() }
                    return
                }
                if step.hasPrefix("login:") {
                    showSettings(nil)
                    return settingsWindow?.setStartsAtLogin(step.hasSuffix("on"), on: focusedMachine) ?? ()
                }
                if step.hasPrefix("scrollback:"), let lines = Int(step.dropFirst(11)) {
                    showSettings(nil)
                    return settingsWindow?.setScrollback(lines, on: focusedMachine) ?? ()
                }
                if step.hasPrefix("resolve:"), let index = Int(step.dropFirst(8)) {
                    let panes = store.state.panes.map(\.id)
                    return index < panes.count ? resolveAgent(machine: focusedMachine, pane: panes[index]) : log("TypeText: no pane \(index)")
                }
                // "ws:Name:3" makes a workspace with that name and 3 tabs; "ws:Name:3:command" runs that shell
                // command in each tab instead of a shell. "wsname:Name" renames the focused one.
                if step.hasPrefix("ws:") {
                    let parts = step.dropFirst(3).split(separator: ":", maxSplits: 2).map(String.init)
                    let backend = backend
                    var spawn = SpawnOptions()
                    if parts.count > 2 { spawn.command = ["/bin/sh", "-c", parts[2]] }
                    Task {
                        guard let created = try? await backend.createWorkspace(name: parts.first, spawn: spawn) else { return log("TypeText: no workspace") }
                        for _ in 1..<max(1, Int(parts.dropFirst().first ?? "") ?? 1) { _ = try? await backend.createTab(in: created.workspace, spawn: spawn) }
                    }
                    return
                }
                // "closetabs" closes every tab of the focused workspace without asking (an empty workspace);
                // "panehover:on" / "panehover:off" as if the pointer came to the focused pane's corner or left.
                // "newworkspace:name" makes a workspace on the focused machine; "highlight:name:green" (or
                // ":none") sets that workspace's highlight, as the sidebar's menu does.
                if step.hasPrefix("newworkspace:") {
                    let name = String(step.dropFirst(13))
                    return run { _ = try await $0.createWorkspace(name: name, spawn: self.spawnOptions()) }
                }
                if step.hasPrefix("highlight:") {
                    let parts = step.dropFirst(10).split(separator: ":").map(String.init)
                    guard parts.count == 2, let workspace = store.state.workspaces.first(where: { $0.name == parts[0] }) else {
                        return log("TypeText: no workspace for \(step)")
                    }
                    return WorkspaceHighlights.set(WorkspaceHighlight(rawValue: parts[1]), focusedMachine, workspace.id)
                }
                if step == "closetabs", let workspace = store.focusedWorkspace {
                    let backend = backend
                    Task { for tab in workspace.tabs { try? await backend.closeTab(tab.id) } }
                    return
                }
                if step.hasPrefix("panehover:") {
                    guard let host = focusedPaneHost else { return log("TypeText: no focused pane") }
                    return host.setCornerHover(step == "panehover:on")
                }
                // "restorednote:continued" (or ":claude", ":codex", ":antigravity", ":plain") shows the focused
                // pane's restored note here only, as the daemon's mark would (a screenshot of a daemon that
                // doesn't send it yet). The three agents are the ones a daemon resumes by session.
                if step.hasPrefix("restorednote:") {
                    guard let host = focusedPaneHost else { return log("TypeText: no focused pane") }
                    let kind = String(step.dropFirst(13))
                    return host.showRestored(kind == "continued" ? PaneRestore(at: Date().timeIntervalSince1970, agent: "claude", continued: true)
                                             : ["claude", "codex", "antigravity"].contains(kind) ? PaneRestore(at: Date().timeIntervalSince1970, agent: kind, session: "s")
                                             : PaneRestore(at: Date().timeIntervalSince1970))
                }
                if step.hasPrefix("wsname:"), let workspace = store.focusedWorkspace?.id {
                    let backend = backend, name = String(step.dropFirst(7))
                    Task { try? await backend.renameWorkspace(workspace, name: name) }
                    return
                }
                // "hoverrow:1" hovers the sidebar's second workspace row (top down), as the pointer would (-1:
                // none). "clickrow:2" posts a real click at the middle of the third row. "focussidebar" gives
                // the sidebar the keyboard (then "key:down" … walk it).
                // Drops, as a real drag's end makes them (Drag.swift): the same drop decision and callback, without
                // AppKit's drag session (which needs the real pointer). "dragtab:N" drops the focused tab on this
                // machine's Nth workspace row; "dragbar:N" drops it before the tab now at position N (N past the end:
                // last); "dragws:F:T" drops workspace row F below row T. A trailing ":hold" only shows the line or
                // highlight; "dragend" clears it.
                if step == "dragend" {
                    sidebar.dropTarget.hide()
                    sidebar.dropLine.hide()
                    tabBar.dropLine.hide()
                    return
                }
                if step.hasPrefix("dragtab:") || step.hasPrefix("dragbar:") || step.hasPrefix("dragws:") {
                    let parts = step.split(separator: ":").map(String.init)
                    let hold = parts.last == "hold"
                    let rows = sidebar.workspaceRows(of: focusedMachine)
                    func middle(_ view: NSView, dy: CGFloat = 0) -> NSPoint {
                        view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY + dy), to: nil)
                    }
                    if parts[0] == "dragws", parts.count >= 3, let from = Int(parts[1]), let to = Int(parts[2]), from < rows.count, to < rows.count {
                        let payload = ChromeDrag.Payload(kind: .workspace, machine: focusedMachine, id: rows[from].id, workspace: rows[from].id)
                        let row = rows[to].row
                        // A third of a row below the target's middle (flipped rows: +y is down).
                        let drop = sidebar.drop(payload, at: middle(row, dy: (row.isFlipped ? 1 : -1) * row.bounds.height / 3))
                        log("TypeText: \(step) → \(drop.map { "\($0)" } ?? "no drop")")
                        if case .reorder(let machine, let id, let index, let y, let minX, let maxX)? = drop {
                            if hold { sidebar.dropLine.show(NSRect(x: minX, y: y - 1, width: maxX - minX, height: 2)) } else { sidebar.onMoveWorkspace?(machine, id, index) }
                        }
                        return
                    }
                    guard let tab = store.focusedTab, let workspace = store.focusedWorkspace, parts.count >= 2, let n = Int(parts[1]) else {
                        return log("TypeText: nothing to drag for \(step)")
                    }
                    let payload = ChromeDrag.Payload(kind: .tab, machine: focusedMachine, id: tab.id, workspace: workspace.id)
                    if parts[0] == "dragtab" {
                        guard n < rows.count else { return log("TypeText: no workspace row \(n)") }
                        let drop = sidebar.drop(payload, at: middle(rows[n].row))
                        log("TypeText: \(step) → \(drop.map { "\($0)" } ?? "no drop")")
                        if case .moveTab(let machine, let id, let target, let frame)? = drop {
                            if hold { sidebar.dropTarget.show(frame, workspace: target) } else { sidebar.onMoveTab?(machine, id, target) }
                        }
                    } else {
                        let frames = tabBar.order.compactMap { tabBar.frameOfTab($0) }
                        guard let last = frames.last else { return }
                        let x = n < frames.count ? frames[n].minX + 2 : last.maxX - 2
                        let drop = tabBar.tabDrop(payload, at: tabBar.convert(NSPoint(x: x, y: tabBar.bounds.midY), to: nil))
                        log("TypeText: \(step) → \(drop.map { "tab \($0.tab) to \($0.index)" } ?? "no drop")")
                        if let drop, let frame = tabBar.frameOfTab(drop.tab) {
                            if hold { tabBar.dropLine.show(NSRect(x: drop.lineX - 1, y: frame.minY + 2, width: 2, height: frame.height - 4)) } else { tabBar.onMoveTab?(drop.tab, drop.index) }
                        }
                    }
                    return
                }
                if step.hasPrefix("hoverrow:") || step.hasPrefix("clickrow:") {
                    func rows(in view: NSView) -> [SidebarRow] {
                        view.subviews.flatMap { ($0 as? SidebarRow).map { [$0] } ?? rows(in: $0) }
                    }
                    let all = rows(in: sidebar).sorted { $0.convert(NSPoint.zero, to: nil).y > $1.convert(NSPoint.zero, to: nil).y }
                    let parts = step.split(separator: ":")[1].split(separator: ",")
                    guard let index = Int(parts[0]) else { return log("TypeText: bad row \(step)") }
                    // Hover follows the pointer (Pointer), so the aid moves a simulated one.
                    if step.hasPrefix("hoverrow:") {
                        if all.indices.contains(index), let window = sidebar.window {
                            let row = all[index]
                            let point = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
                            Pointer.simulation = .at(window.convertPoint(toScreen: point))
                        } else {
                            Pointer.simulation = .away
                        }
                        sidebar.refreshHover()
                        return
                    }
                    guard index < all.count else { return log("TypeText: no row \(index)") }
                    let row = all[index]
                    let point = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
                    let mods = parts.dropFirst().joined(separator: ",")
                    log("TypeText: \(step) hits '\(row.label.stringValue)' at \(Int(point.x)),\(Int(point.y))"
                        + (Pointer.visiblePart(of: row).height < row.bounds.height ? " (scrolled out of view)" : ""))
                    return postTestClick("\(point.x),\(point.y)" + (mods.isEmpty ? "" : "," + mods))
                }
                // "headerplus:on" / "headerplus:off": the machine headers' + as if under the pointer.
                if step.hasPrefix("headerplus:") {
                    func headers(in view: NSView) -> [MachineHeader] {
                        view.subviews.flatMap { ($0 as? MachineHeader).map { [$0] } ?? headers(in: $0) }
                    }
                    if step.hasSuffix(":on"), let button = headers(in: sidebar).first?.newWorkspaceButton, let window = sidebar.window {
                        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                        Pointer.simulation = .at(window.convertPoint(toScreen: point))
                    } else {
                        Pointer.simulation = .away
                    }
                    sidebar.refreshHover()
                    return
                }
                // "logfocus": what has the keyboard (the active terminal, a field being edited, the sidebar).
                if step == "logfocus" {
                    let responder = window.firstResponder
                    let what = responder === activeTerminal ? "the active terminal"
                        : (responder as? NSTextView)?.isFieldEditor == true ? "a field editor (\(((responder as? NSTextView)?.string) ?? ""))"
                        : responder === sidebar ? "the sidebar" : String(describing: responder.map { type(of: $0) })
                    let tab = store.focusedWorkspace.flatMap { w in store.focusedTab.flatMap { t in w.tabs.firstIndex { $0.id == t.id }.map { "\($0 + 1) of \(w.tabs.count) (\(store.displayTitle(of: t)))" } } }
                    return log("focus: \(what), workspace \(store.focusedWorkspace?.name ?? "none"), tab \(tab ?? "none")")
                }
                if step == "focussidebar" { return focusSidebar(nil) }
                // "machine:devbox" focuses that saved machine, connecting first if needed ("machine:local").
                if step.hasPrefix("machine:") {
                    let name = String(step.dropFirst(8))
                    if name == "local" { return focus(machine: Self.localKey) }
                    guard let machine = remoteMachines.first(where: { $0.label == name }) else { return log("TypeText: no machine \(name)") }
                    if connections[machine.key] != nil { return focus(machine: machine.key) }
                    return connect(machine, show: true)
                }
                // "machines" opens Manage Machines; "machineoff:name" / "machineon:name" flips its switch.
                if step == "machines" { return showMachineManager(nil) }
                // "settings:general" / "settings:machines" opens Settings on that tab; "settingsselect:name"
                // selects that machine's row in Machines.
                if step.hasPrefix("settings:"), let tab = SettingsTab(rawValue: String(step.dropFirst(9))) {
                    return showSettings(tab: tab)
                }
                if step.hasPrefix("settingsselect:"), let machines = settingsWindow?.machines {
                    let name = String(step.dropFirst(15))
                    guard let row = machines.machines.firstIndex(where: { ($0.isLocal ? ComputerName.current : $0.label) == name }) else {
                        return log("TypeText: no machine row \(name)")
                    }
                    return machines.table.selectRowIndexes([row], byExtendingSelection: false)
                }
                // "wincap:Title:/path.png" saves an image of the whole window with that title ("main" for the
                // main window), title bar, toolbar and buttons included, drawn by the app itself (no Screen
                // Recording permission needed).
                if step.hasPrefix("wincap:") {
                    let parts = step.dropFirst(7).split(separator: ":", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let target = NSApp.windows.first(where: {
                        $0.isVisible && (parts[0] == "main" ? $0 === window : $0.title == parts[0])
                    }), let frameView = target.contentView?.superview,
                          let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else {
                        return log("TypeText: no window for \(step)")
                    }
                    frameView.cacheDisplay(in: frameView.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: parts[1]))
                    return log("wincap: \(parts[0]) → \(parts[1])")
                }
                // "windowids" logs every visible window's number and title, for `screencapture -l`.
                if step == "windowids" {
                    for other in NSApp.windows where other.isVisible {
                        log("window id \(other.windowNumber) \(other === window ? "main" : other.title)")
                    }
                    return
                }
                if step.hasPrefix("machineoff:") || step.hasPrefix("machineon:") {
                    let on = step.hasPrefix("machineon:"), name = String(step.drop { $0 != ":" }.dropFirst())
                    guard let machine = Machine.all().first(where: { $0.label == name }) else { return log("TypeText: no machine \(name)") }
                    return setMachineEnabled(machine, on)
                }
                // The file browser: "files" opens it; "files:left:name" / "files:right:name[:path]" picks a side's
                // machine; "files:sort:left:size:desc" sorts a side; "files:filter:left:text" filters it; "files:send:left:name"
                // copies that row to the other side; "files:close" closes it.
                if step.hasPrefix("files") {
                    if fileBrowser == nil { showFileBrowser(on: nil) }
                    guard let browser = fileBrowser else { return }
                    let parts = step.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                    if step == "files:close" { return browser.dismiss() }
                    guard parts.count >= 3 else { return }
                    let pane = { (side: String) in side == "right" ? browser.right! : browser.left! }
                    switch parts[1] {
                    case "left", "right":
                        let target = parts[2] == "local" ? Machine.local : Machine.enabled().first { $0.label == parts[2] }
                        guard let target else { return log("TypeText: no machine \(parts[2])") }
                        pane(parts[1]).switchTo(target)
                        if parts.count > 3 { pane(parts[1]).load(parts[3...].joined(separator: ":")) }
                    case "sort" where parts.count >= 4:
                        guard let column = FileSort.Column(rawValue: parts[3]) else { return }
                        pane(parts[2]).setSort(FileSort(column: column, ascending: parts.count < 5 || parts[4] != "desc"))
                    case "send" where parts.count >= 4:
                        // Selects that row and copies it to the other side, as the context menu does.
                        let side = pane(parts[2])
                        guard let row = side.shownNames.firstIndex(of: parts[3...].joined(separator: ":")) else { return log("TypeText: no row") }
                        side.table.selectRowIndexes([row], byExtendingSelection: false)
                        side.sendToOtherSide()
                    case "filter" where parts.count >= 3:
                        let side = parts[2], text = parts.count > 3 ? parts[3...].joined(separator: ":") : ""
                        pane(side).filterField.stringValue = text
                        pane(side).filterChanged()
                    default: break
                    }
                    return
                }
                // "menutarget:Title" logs who a menu bar item's action reaches from the focused view, the way
                // AppKit looks (view, superviews, window, its delegate, the app, the app's delegate), and
                // whether that responder enables it.
                if step.hasPrefix("menutarget:") {
                    let title = String(step.dropFirst(11))
                    let items = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
                    guard let item = items.first(where: { $0.title == title && !$0.isHidden }), let action = item.action else {
                        return log("menutarget: no item \(title)")
                    }
                    var chain: [AnyObject] = []
                    var responder: NSResponder? = window.firstResponder
                    while let current = responder { chain.append(current); responder = current.nextResponder }
                    if let delegate = window.delegate { chain.append(delegate) }
                    chain += [NSApp, self]
                    guard let handler = chain.first(where: { $0.responds(to: action) }) else { return log("menutarget: \(title) reaches nothing") }
                    let enabled = (handler as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
                    return log("menutarget: \(title) (\(NSStringFromSelector(action))) from \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") → \(type(of: handler)), enabled \(enabled)")
                }
                // "inspector:changes", "inspector:files" or "inspector:activity" shows that view of the
                // inspector; "inspector:diff" opens the selected file's diff in the centre (the first
                // file's when none is selected) and "inspector:back" closes it.
                if step.hasPrefix("inspector:") {
                    let arg = String(step.dropFirst("inspector:".count))
                    if let kind = FileSidebarView.Kind(rawValue: arg) { return showInspector(kind, takeKeyboard: true) }
                    if arg == "diff" {
                        if changesModel.selection == nil { changesModel.step(by: 1) }
                        return openChangesDiff()
                    }
                    if arg == "back" { return closeChangesDiff() }
                    // "inspector:log" logs what Changes shows.
                    if arg == "log" {
                        let files = changesModel.files.map { "\($0.group.rawValue) \($0.file.status.letter) \($0.file.path)" }.joined(separator: ", ")
                        var diff = "\(changesModel.diff)"
                        if case let .loaded(loaded) = changesModel.diff { diff = "\(loaded.hunks.count) hunks, +\(loaded.added) −\(loaded.removed)" }
                        return log("inspector: \(fileSidebar.shown.rawValue), shown \(isFileSidebarShown), pane \(changesModel.target.map { "\($0.pane)" } ?? "none"), "
                            + "summary \(changesModel.target?.git?.changes.map { ChangeCountText.strip($0) ?? "none" } ?? "nil"), files [\(files)], "
                            + "selected \(changesModel.selection?.path ?? "none"), diff \(diff), full diff \(isChangesDiffShown)")
                    }
                    return log("TypeText: no inspector view \(arg)")
                }
                // "worktree:<name>" opens the New Tab in a Worktree prompt with that name typed, and
                // "worktree:!" presses Return in it.
                if step.hasPrefix("worktree:") {
                    let arg = String(step.dropFirst("worktree:".count))
                    if arg == "!" { return quickOpen?.submitWorktree() ?? () }
                    newWorktreeTab(nil)
                    quickOpen?.setWorktreeName(arg)
                    return
                }
                // "sidebarfiles:on" / "sidebarfiles:off" shows or hides the file sidebar; "sidebarfiles:<path>"
                // browses to a folder (the follow button shows). (Not "files…": that's the browser's.)
                if step.hasPrefix("sidebarfiles:") {
                    let arg = String(step.dropFirst("sidebarfiles:".count))
                    if arg == "on" || arg == "off" {
                        if (arg == "on") != isFileSidebarShown { showOrHideFileSidebar(nil) }
                    } else {
                        fileSidebar.pane.onUserNavigate?()
                        fileSidebar.pane.load(arg)
                    }
                    return
                }
                // "fileopen:name" opens that row of the file sidebar as a double-click does; "fileedit:name"
                // appends a line to its open copy, as an editor's save would.
                if step.hasPrefix("fileopen:") || step.hasPrefix("fileedit:") {
                    let name = String(step.dropFirst(9))
                    let pane = fileSidebar.pane
                    let location = Location(machine: pane.machine, path: pane.fullPathNamed(name))
                    if step.hasPrefix("fileopen:") { return openFile(location, size: pane.entry(for: location)?.size) }
                    guard let edit = remoteEditsStore?.edit(machine: location.machine.key, path: location.path),
                          let handle = try? FileHandle(forWritingTo: edit.localURL) else { return log("TypeText: \(name) isn't open") }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: Data("Edited in Clotho on this Mac.\n".utf8))
                    try? handle.close()
                    return
                }
                // "logtab" logs the focused tab's layout and tab count, for checking moves.
                if step == "logtab" {
                    let tabs = store.focusedWorkspace?.tabs.map { "\($0.id)" }.joined(separator: ",") ?? "-"
                    return log("tab: \(store.focusedTab.map { "\($0.id) \($0.layout)" } ?? "none"); workspace tabs [\(tabs)]")
                }
                // "windowid" logs the main window's number, for `screencapture -l`.
                if step == "windowid" { return log("window id \(window.windowNumber)") }
                if step == "wait" { return }
                guard store.focusedPane != nil else { return log("TypeText: no focused pane for \(step)") }
                if step.hasPrefix("drop:") {
                    return dropFiles([URL(fileURLWithPath: String(step.dropFirst(5)))], on: PaneKey(machine: focusedMachine, pane: pane))
                }
                backend.sendInput(pane, Data(decode(step).utf8))
            }
        }
        // FakeAgents=YES (with Backend=fake) puts fake agents in this Mac's panes and moves them through
        // their states, for building the inbox, the pane header and the ask bar without clothod.
        if UserDefaults.standard.bool(forKey: "FakeAgents"), let fake = connections[Self.localKey]?.store.backend as? FakeBackend {
            let steps: [(TimeInterval, Int, AgentInfo?)] = [
                (3, 0, AgentInfo(kind: "claude", state: .running, source: "hook", message: "Editing Sources/Model.swift")),
                (3, 1, AgentInfo(kind: "codex", state: .running, message: "Running the test suite")),
                (3, 2, AgentInfo(kind: "claude", state: .starting)),
                // Quiet, not raised: shows as idle and never notifies.
                (5, 2, AgentInfo(kind: "claude", state: .waiting, message: "No output for a while", attention: false)),
                // A permission request the fake answers (`agent.decide`): the pane's ask bar, Allow and Deny.
                (6, 0, AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Allow running `swift test`?",
                                 requests: [PermissionRequest(id: "fake-1", tool: "Bash", summary: "swift test")])),
                (8, 1, AgentInfo(kind: "codex", state: .done, message: "All 15 tests pass")),
                (10, 2, AgentInfo(kind: "claude", state: .error, source: "hook", message: "API rate limit reached")),
                // clothod 0.1.31 (`alerts`), in panes 3 to 5 when the workspace has them: a finished turn that
                // asks something ("Needs you", with sound), one that only finished ("Done", silent), and one
                // that settles first (done, no badge, no notification) and rises after.
                (12, 3, AgentInfo(kind: "claude", state: .done, source: "hook", message: "The fix is committed. Should I push it?",
                                  needsUser: true)),
                (13, 4, AgentInfo(kind: "claude", state: .done, source: "hook", message: "All 212 tests pass.", needsUser: false)),
                (14, 5, AgentInfo(kind: "claude", state: .done, source: "hook", message: "Renamed the module.", attention: false,
                                  settling: true)),
                (40, 5, AgentInfo(kind: "claude", state: .done, source: "hook", message: "Renamed the module.", attention: true,
                                  needsUser: false, settling: false)),
            ]
            for (time, index, agent) in steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + time) { [self] in
                    let panes = connections[Self.localKey]?.store.state.panes.map(\.id) ?? []
                    guard index < panes.count else { return log("FakeAgents: no pane \(index)") }
                    log("FakeAgents: pane \(panes[index]) → \(agent?.state.rawValue ?? "none")")
                    fake.setAgent(panes[index], agent)
                }
            }
        }
        // FakeRewriteHealth=failing (or unavailable, ok, off, unknown; with Backend=fake) sets what the fake
        // reports for "Summarize agent messages" in Settings › Machines.
        if let name = UserDefaults.standard.string(forKey: "FakeRewriteHealth"),
           let fake = connections[Self.localKey]?.store.backend as? FakeBackend {
            let state = DaemonSettings.RewriteHealth.State(rawValue: name) ?? .unknown
            let reason = "exit 1: Not logged in · Please run /login, then try again: the saved credentials for this account expired on this machine"
            log("FakeRewriteHealth: \(state.rawValue)")
            fake.setRewriteHealth(.init(state: state, reason: state == .failing ? reason : nil, at: Date().timeIntervalSince1970))
        }
        // SetUpAgentStatus="devbox" (or "local") opens the agent status setup sheet after 6 seconds.
        if let name = UserDefaults.standard.string(forKey: "SetUpAgentStatus") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [self] in
                let key = name == "local" ? Self.localKey : remoteMachines.first { $0.label == name }?.key
                log("SetUpAgentStatus: \(name), agents \(key.map { hookRows($0).map(\.agent) } ?? [])")
                if let key { setUpAgentHooks(on: key) }
            }
        }
        // ApplyDaemonUpdates=8 presses the "Restart Daemon" notice's button after that many seconds.
        let applyAfter = UserDefaults.standard.double(forKey: "ApplyDaemonUpdates")
        if applyAfter > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + applyAfter) { [self] in
                // Dev builds only: also run the switch on machines already on the newest build, to exercise it.
                if isDevBuild { pendingDaemonUpdates.formUnion(connections.keys) }
                log("ApplyDaemonUpdates: \(pendingDaemonUpdates.sorted())")
                applyDaemonUpdates()
            }
        }
        // PaneMenu="Split Left" builds the focused pane's right-click menu, logs it, and picks that item.
        if let title = UserDefaults.standard.string(forKey: "PaneMenu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in runPaneMenuItem(title) }
        }
        // QuickReply="30|1" (or "40|text:hello") answers the first waiting (or attention) agent then: keys
        // separated by commas, or text followed by Enter.
        for spec in (UserDefaults.standard.string(forKey: "QuickReply")?.components(separatedBy: ";") ?? []) {
            let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let time = Double(parts[0]) else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + time) { [self] in
                guard let entry = agentEntries().first(where: { $0.info.state == .waiting || $0.info.needsAttention }) else {
                    return log("QuickReply: no agent to answer")
                }
                log("QuickReply: \(parts[1]) → \(entry.machine)/\(entry.pane), offersReplies \(entry.offersReplies)")
                if parts[1].hasPrefix("text:") {
                    reply(machine: entry.machine, pane: entry.pane, text: String(parts[1].dropFirst(5)), keys: ["enter"])
                } else {
                    reply(machine: entry.machine, pane: entry.pane, keys: parts[1].components(separatedBy: ","))
                }
            }
        }
        // ConnectMachine="devbox" connects to that saved machine and starts a workspace there.
        if let name = UserDefaults.standard.string(forKey: "ConnectMachine"),
           let machine = remoteMachines.first(where: { $0.label == name }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in connect(machine, startWorkspace: true) }
        }
        // DumpScreens="5|9" logs each shown pane's text and cursor at those seconds after launch (the last 12
    // non-empty lines, or DumpLines), which works
        // even while the window is covered (SwiftTerm stops drawing then, so screenshots go stale).
        for time in (UserDefaults.standard.string(forKey: "DumpScreens")?.components(separatedBy: "|") ?? []).compactMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + time) { [self] in
                for id in store.focusedTab?.layout.panes ?? [] {
                    guard let snapshot = paneHosts[PaneKey(machine: focusedMachine, pane: id)]?.terminal
                        .terminalContentSnapshot(region: .viewport) else { continue }
                    let lines = snapshot.rows.map { $0.text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
                    let shown = lines.prefix { _ in true }.enumerated().filter { !$0.element.isEmpty }.map { "  \($0.offset): \($0.element)" }
                    log("screen pane \(id) cursor \(snapshot.cursorColumn),\(snapshot.cursorRow)\n" + shown.suffix(UserDefaults.standard.integer(forKey: "DumpLines") > 0
                        ? UserDefaults.standard.integer(forKey: "DumpLines") : 12).joined(separator: "\n"))
                }
            }
        }
        for (i, step) in (UserDefaults.standard.string(forKey: "ResizeWindow")?.components(separatedBy: "|") ?? []).enumerated() {
            let parts = step.split(separator: "x").compactMap { Double($0) }
            guard parts.count == 2 else { continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(i) * 2) { [self] in
                log("ResizeWindow: \(step)")
                window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - parts[1], width: parts[0], height: parts[1]), display: true)
            }
        }
    }

    /// Builds the focused pane's right-click menu, logs it, and picks the item with that title.
    func runPaneMenuItem(_ title: String) {
        guard let pane = store.focusedPane?.id, let menu = paneMenu(for: PaneKey(machine: focusedMachine, pane: pane)) else {
            return log("PaneMenu: no focused pane")
        }
        log("PaneMenu: " + menu.items.map { $0.isSeparatorItem ? "|" : $0.title }.joined(separator: ", "))
        guard let item = menu.items.first(where: { $0.title == title }) else { return log("PaneMenu: no item \(title)") }
        _ = item.target?.perform(item.action, with: item)
    }

    /// Posts a left click, for TypeText's "click:" steps.
    func postTestClick(_ spec: String, right: Bool = false) {
        let parts = spec.split(separator: ",").map(String.init)
        let numbers = parts.prefix(2).compactMap { Double($0) }
        let flags: [String: NSEvent.ModifierFlags] = ["shift": .shift, "cmd": .command, "ctrl": .control, "alt": .option]
        guard numbers.count == 2, parts.dropFirst(2).allSatisfy({ flags[$0] != nil }) else { return log("TypeText: bad click \(spec)") }
        let modifiers = parts.dropFirst(2).reduce(into: NSEvent.ModifierFlags()) { $0.formUnion(flags[$1]!) }
        window.makeKey()
        if UserDefaults.standard.bool(forKey: "TraceClicks"), let content = window.contentView {
            let hit = content.hitTest(content.convert(NSPoint(x: numbers[0], y: numbers[1]), from: nil))
            log("TypeText: click lands on \(hit.map { String(describing: type(of: $0)) } ?? "nothing"), key \(window.isKeyWindow), active \(NSApp.isActive)")
        }
        for type in right ? [NSEvent.EventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: numbers[0], y: numbers[1]), modifierFlags: modifiers,
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// Posts each character as a key press, for TypeText's "type:" steps.
    func postTestText(_ text: String) {
        window.makeKey()
        for character in text.map(String.init) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, characters: character, charactersIgnoringModifiers: character,
                                                   isARepeat: false, keyCode: 0) else { continue }
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    /// Posts a key event to the window, for TypeText's "key:" steps. The window becomes key without the
    /// app activating, so the real keyboard still goes to the app in front.
    func postTestKey(_ spec: String) {
        var parts = spec.lowercased().split(separator: "+").map(String.init)
        let name = parts.popLast() ?? ""
        let keys: [String: (code: UInt16, char: String)] = [
            "return": (36, "\r"), "enter": (76, "\u{3}"), "tab": (48, "\t"), "esc": (53, "\u{1b}"), "delete": (51, "\u{7f}"),
            "left": (123, String(UnicodeScalar(NSLeftArrowFunctionKey)!)), "right": (124, String(UnicodeScalar(NSRightArrowFunctionKey)!)),
            "/": (44, "/"), "a": (0, "a"), "c": (8, "c"), "v": (9, "v"), "n": (45, "n"), "r": (15, "r"), "t": (17, "t"), "1": (18, "1"), "2": (19, "2"), "3": (20, "3"),
        ]
        let flags: [String: NSEvent.ModifierFlags] = ["shift": .shift, "cmd": .command, "ctrl": .control, "alt": .option]
        guard let key = keys[name], parts.allSatisfy({ flags[$0] != nil }) else { return log("TypeText: unknown key \(spec)") }
        let modifiers = parts.reduce(into: NSEvent.ModifierFlags()) { $0.formUnion(flags[$1]!) }
        // As a keyboard reports it: Shift makes a letter its capital.
        let char = modifiers.contains(.shift) && key.char.count == 1 && key.char.first!.isLetter ? key.char.uppercased() : key.char
        // ⌥ changes what a key types (⌥/ is ÷ on a US keyboard) but not charactersIgnoringModifiers.
        let typed = modifiers.contains(.option) && key.char == "/" ? "÷" : char
        window.makeKey()
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: typed, charactersIgnoringModifiers: char,
                                               isARepeat: false, keyCode: key.code) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// clothod by default. `Backend=fake` (a launch argument or default) runs local shells in-process instead.
    /// The bundled clothod installs itself to a versioned directory and runs from there (LocalDaemon).
    /// `ClothodPath` (or `CLOTHOD_BIN`) runs a development build in place instead. `ClothodRuntimeDir`
    /// gives a private daemon its own socket directory.
    static func makeBackend() -> (SessionBackend, LocalDaemon?) {
        let defaults = UserDefaults.standard
        let env = ProcessInfo.processInfo.environment
        if defaults.string(forKey: "Backend") == "fake" {
            log("backend: fake")
            // The fake says hello as it always did, unless a default asks for what 0.1.31 daemons have.
            // FakeAgents also answers permission requests and mutes; FakeFeatures="agent.decide,agent.mute"
            // adds hello features by name without the scripted agents (the window render tests).
            let alerts = defaults.bool(forKey: "FakeAgents") || defaults.string(forKey: "FakeRewriteHealth") != nil
            var features = alerts ? ["settings", "summary", "alerts"] : []
            if defaults.bool(forKey: "FakeAgents") { features += ["agent.decide", "agent.mute"] }
            features += (defaults.string(forKey: "FakeFeatures") ?? "").split(separator: ",").map(String.init)
            return (FakeBackend(extraFeatures: features), nil)
        }
        let override = [defaults.string(forKey: "ClothodPath"), env["CLOTHOD_BIN"]].compactMap { $0 }.first
        let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("clothod").path
        guard let source = override ?? bundled, FileManager.default.isExecutableFile(atPath: source) else {
            log("backend: no clothod binary (tried \(override ?? bundled ?? "nothing")), using the fake backend")
            return (FakeBackend(), nil)
        }
        // The dev build runs its own daemon, so testing never touches the user's workspaces.
        let runtimeDir = defaults.string(forKey: "ClothodRuntimeDir") ?? env["CLOTHOD_RUNTIME_DIR"]
            ?? (isDevBuild ? (NSTemporaryDirectory() as NSString).appendingPathComponent("clotho-dev") : nil)
        var configured = LocalDaemon(source: source, runInPlace: override != nil, runtimeDir: runtimeDir)
        if isDevBuild { configured.installDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("clotho-dev-bin") }
        let daemon = configured
        // Asked of clothod itself; the computed default is only a fallback for builds that can't answer.
        let socket = daemon.socketPath() ?? ClothodBackend.defaultSocketPath(runtimeDir: runtimeDir)
        log("backend: clothod from \(source)\(override != nil ? " (in place)" : ""), socket \(socket)")
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
        let backend = ClothodBackend(configuration: configure(.init(socketPath: socket, clientName: "clotho-mac/\(version)", log: { log($0) }) {
            // `start` returns once the socket accepts connections (a no-op if it's already running).
            try daemon.start()
        }))
        return (backend, daemon)
    }

    // TraceFrames=YES logs every pane data frame both ways (pane, seq, length).
    private static func configure(_ configuration: ClothodBackend.Configuration) -> ClothodBackend.Configuration {
        var configuration = configuration
        if UserDefaults.standard.bool(forKey: "TraceFrames") { configuration.trace = { log("frame \($0)") } }
        return configuration
    }

    func startBackend() {
        guard let local = connections[Self.localKey] else { return }
        let daemon = localDaemon
        Task { @MainActor [self] in
            do {
                // Install the bundled version if it's new, and start the daemon from the installed copy.
                try await Task.detached { try daemon?.start() }.value
                try await local.store.start()
                await upgradeLocalLogicProcessIfNeeded(local)
                refreshHookStatus(Self.localKey)
                // clothod brings back the previous layout; only an empty daemon gets a first workspace. (Retried
                // briefly, since an upgrade above reconnects.)
                var state: ModelState?
                for attempt in 0..<40 {
                    do {
                        state = try await local.store.backend.getState()
                        break
                    } catch where attempt < 39 {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
                if state?.workspaces.isEmpty == true {
                    _ = try await local.store.backend.createWorkspace(name: "Workspace 1", spawn: spawnOptions())
                }
            } catch LocalDaemon.Failure.holderTooOld(let message) {
                // The shells belong to an older holder that this version can't drive. They're untouched;
                // ending them is the user's call.
                log("clothod: \(message)")
                showNotice("This Mac runs an older clothod that can't be updated in place. Restarting it finishes the update and ends every shell on this Mac.",
                           detail: message, action: "Restart clothod…") { [weak self] in self?.confirmRestartClothod() }
            } catch {
                log("backend failed to start: \(error)")
                emptyLabel.stringValue = "Couldn't start clothod: \(error.localizedDescription)"
            }
        }
    }

    /// `start` leaves an older daemon running, so after an update the app may be talking to the previous
    /// build. Its logic process can be swapped without touching the shells, but that restarts it, which
    /// the user decides: this only offers it (see DaemonUpdates.swift).
    func upgradeLocalLogicProcessIfNeeded(_ local: MachineConnection) async {
        // The hello arrives through the event stream, just after start() returns.
        for _ in 0..<20 where local.store.hello == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        // Whatever build runs (in place, or with no bundled build to compare), its holder may need a restart.
        offerHolderRestartIfNeeded(local)
        guard let daemon = localDaemon, !daemon.runInPlace, local.store.hello != nil,
              let bundledID = await Task.detached(operation: { daemon.bundledID }).value else { return }
        // Only a provable upgrade: a hello without `exe` predates the install scheme, or the running
        // version is lower. Never a downgrade, and never between builds of the same version. `current`
        // resolves to the build it points at.
        let running = local.store.hello?.exe.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        // The daemon's reported build decides, by version; daemons that don't report one fall back to `exe`.
        let outdated = local.store.hello?.build.map { RemoteSetup.isOlder($0, than: bundledID) }
            ?? RemoteSetup.isOutdated(runningExecutable: running, bundledID: bundledID)
        guard outdated else {
            if let running, RemoteSetup.installID(ofExecutable: running) != bundledID {
                log("clothod: the daemon runs \(running); not offering \(bundledID), it isn't a newer version")
            }
            return
        }
        log("clothod: the daemon runs \(running ?? "an older build"); offering the bundled \(bundledID)")
        offerDaemonUpdate(for: Self.localKey)
    }

    func confirmRestartClothod() {
        guard let daemon = localDaemon, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Restart clothod on this Mac?"
        alert.informativeText = "Every shell and program running in Clotho on this Mac ends. Other machines aren't affected."
        alert.addButton(withTitle: "End all shells and restart")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            hideNotice()
            Task { @MainActor in
                do {
                    try await Task.detached { try daemon.restartClothod() }.value
                    self.startBackend()
                } catch {
                    self.showNotice("Restarting clothod failed.", detail: error.localizedDescription, action: nil, then: nil)
                }
            }
        }
    }

    func scheduleLaunchCacheSave() {
        guard launchCache.fileURL != nil else { return }
        launchCacheSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveLaunchCacheNow() }
        }
        launchCacheSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    func saveLaunchCacheNow() {
        launchCacheSaveWork?.cancel()
        launchCacheSaveWork = nil
        for (key, session) in connections {
            guard !session.store.state.workspaces.isEmpty else { continue }
            let cached = session.store.cacheSnapshot()
            var screens: [PaneID: String] = [:]
            for (paneKey, host) in paneHosts where paneKey.machine == key {
                let text = host.terminal.visibleScreenText()
                if !text.isEmpty { screens[paneKey.pane] = text }
            }
            launchCache.update(machine: key, state: cached, screens: screens)
        }
        launchCache.save()
    }

    func applicationWillTerminate(_ notification: Notification) {
        log("quitting")
        viewStore.saveNow()
        saveLaunchCacheNow()
        warmPaneRetention.evictAll()
        for peer in Array(peerWindows.values) { peer.closeThisWindow() }
        peerWindows.removeAll()
        for secondary in secondaryWindows { secondary.closeThisWindow() }
        secondaryWindows.removeAll()
        menuBarController?.stop()
        // Only disconnects; every machine's daemon keeps its workspaces.
        connections.values.forEach { $0.store.stop() }
        // The dev build's daemons are temporary: shut them down and delete them, here and on every machine.
        if isDevBuild { cleanUpDevDaemons() }
    }

    func cleanUpDevDaemons() {
        let group = DispatchGroup()
        if let daemon = localDaemon, !daemon.runInPlace {
            group.enter()
            DispatchQueue.global().async { daemon.shutdownAndRemove(); group.leave() }
        }
        for (key, installer) in remoteInstallers {
            group.enter()
            DispatchQueue.global().async {
                try? installer.shutdownSessions()
                _ = try? installer.runner.run(RemoteSetup.removeDevDirsCommand, input: nil)
                log("\(key): dev daemon shut down and removed")
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 15)
        log("dev daemons cleaned up")
    }

    // Hack (Warp's default font), in its Nerd Font build so prompt icons render, ships inside the app.
    static func registerBundledFonts() {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        let fonts = urls.filter { $0.pathExtension == "ttf" }
        CTFontManagerRegisterFontURLs(fonts as CFArray, .process, true, nil)
    }

    static func terminalFont(size: CGFloat) -> NSFont {
        let preferred = TerminalPreferences.fontFamily
        if preferred != "auto", let custom = NSFont(name: preferred, size: size) {
            return custom
        }
        for name in ["HackNFM-Regular", "0xProtoNerdFontMono-Regular", "SFMono-Regular", "Menlo-Regular"] {
            if let font = NSFont(name: name, size: size) { return font }
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    // Above the menu bar and Dock, so full screen covers them on this display only.
    // (Presentation options would hide the menu bar on every display.)
    static let fullScreenLevel = NSWindow.Level.statusBar

    // Fills the entire display (including beside the camera notch), or uses native macOS full screen
    // when `FullScreenStyle.current == .native`.
    @objc func toggleFullScreen(_ sender: Any?) {
        // Always exit native macOS full screen cleanly even if the user switched back to notchFill while in it.
        if window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(sender)
            return
        }
        if FullScreenStyle.current == .native && windowedFrame == nil {
            if !window.styleMask.contains(.titled) {
                window.styleMask.insert([.titled, .fullSizeContentView])
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.standardWindowButton(.closeButton)?.isHidden = true
                window.standardWindowButton(.miniaturizeButton)?.isHidden = true
                window.standardWindowButton(.zoomButton)?.isHidden = true
            }
            window.collectionBehavior = [.fullScreenPrimary]
            window.toggleFullScreen(sender)
            return
        }
        if let frame = windowedFrame {
            windowedFrame = nil
            window.fillsScreen = false
            window.level = .normal
            container.layer?.cornerRadius = Self.cornerRadius
            window.hasShadow = true
            setNotchExtension(for: nil)
            window.setFrame(frame, display: true)
            // The displays may have changed while it filled one.
            window.keepOnScreen()
            window.setFrameAutosaveName("ClothoMainWindow")
        } else {
            guard let screen = window.screen ?? NSScreen.main else { return }
            windowedFrame = window.frame
            window.saveFrame(usingName: "ClothoMainWindow")
            window.setFrameAutosaveName("")
            window.fillsScreen = true
            window.level = Self.fullScreenLevel
            container.layer?.cornerRadius = 0
            window.hasShadow = false
            window.setFrame(screen.frame, display: true)
            setNotchExtension(for: screen)
        }
    }

    // On a notched display, push the chrome below the notch and fill the strip beside it.
    func setNotchExtension(for screen: NSScreen?) {
        let notch = screen?.safeAreaInsets.top ?? 0
        notchHeight.constant = notch
        notchExtension.isHidden = notch == 0
    }

    // Drop below other apps' windows while they're in use, and cover the menu bar again on return.
    func applicationDidResignActive(_ notification: Notification) {
        guard windowedFrame != nil else { return }
        window.level = .normal
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        checkMachinesIfStale()
        guard windowedFrame != nil, let screen = window.screen ?? NSScreen.main else { return }
        window.level = Self.fullScreenLevel
        window.setFrame(screen.frame, display: true)
        setNotchExtension(for: screen)
    }

    @objc func closeWindow(_ sender: Any?) {
        if let keyWin = NSApp.keyWindow, let peer = peerWindows.values.first(where: { $0.window === keyWin }) {
            peer.closeThisWindow()
            return
        }
        if let keyWin = NSApp.keyWindow, let secondary = secondaryWindows.first(where: { $0.window === keyWin }) {
            secondary.closeThisWindow()
            return
        }
        window.close()
    }

    @objc func minimizeWindow(_ sender: Any?) {
        window.minimize()
    }

    @objc func zoomWindow(_ sender: Any?) {
        guard windowedFrame == nil else { return }
        window.toggleZoom()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        window.restoreAfterMinimize()
    }

    /// View ▸ Move Focus to Sidebar: the arrow keys walk the workspace and tab rows (see SidebarView.keyDown).
    @objc func focusSidebar(_ sender: Any?) {
        uncoverWindow()
        if isSidebarHidden { showOrHideSidebar(nil) }
        sidebar.takeKeyboard()
    }


    /// View ▸ Toggle Sidebar (⌘/): slides the sidebar out or back in, and remembers which. Not named
    /// toggleSidebar(_:): macOS 26's NSWindow implements that (for split view sidebars) and comes before
    /// the app in the responder chain, so the menu item went to the window, greyed out (MenuTargetTests).
    @objc func showOrHideSidebar(_ sender: Any?) {
        if let peer = activePeerController {
            peer.toggleSidebar(animated: sender != nil)
            return
        }
        uncoverWindow()
        let hide = !isSidebarHidden
        log("sidebar: \(hide ? "hide" : "show") (\(Self.describeTrigger(sender)))")
        UserDefaults.standard.set(hide, forKey: "HideSidebar")
        // Tests and the onboarding pass nil and need the end state at once; the menu and its key animate.
        let animate = sender != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // Hidden once it's slid out, shown before it slides in.
        if !hide { sidebar.isHidden = false }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = animate ? 0.18 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = animate
            (animate ? sidebarLeading.animator() : sidebarLeading).constant = hide ? -sidebarWidth.constant : 0
            (animate ? tabBarLeading.animator() : tabBarLeading).constant = hide ? Self.hiddenTabBarInset : 0
            if animate { window.contentView?.layoutSubtreeIfNeeded() }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isSidebarHidden else { return }
                self.sidebar.isHidden = true
            }
        })
        if !animate, hide { sidebar.isHidden = true }
        updatePrimaryViewWindowBarInsets(sidebarHidden: hide)
    }

    // Wide enough to read long agent titles in the sidebar's inbox (rows stay one line each).
    static let sidebarMaximumWidth: CGFloat = 640

    /// 150 pt, or more when the zoom makes the footer's buttons need more (so nothing in it overlaps).
    static var sidebarMinimumWidth: CGFloat { max(150, SidebarFooter.minimumWidth) }

    /// The width the sidebar was last dragged to, raised to the zoom's minimum. (The raise isn't saved, so
    /// zooming back out returns the user's own width.)
    var savedSidebarWidth: CGFloat {
        let saved = CGFloat(UserDefaults.standard.double(forKey: "SidebarWidth"))
        return min(max(saved > 0 ? saved : SidebarView.width, Self.sidebarMinimumWidth), Self.sidebarMaximumWidth)
    }

    // With the sidebar hidden, the tab bar starts after the window buttons.
    func updateTabBarInset() {
        tabBarLeading.constant = isSidebarHidden ? Self.hiddenTabBarInset : 0
    }

    // View › Zoom In / Zoom Out / Actual Size: zooms the inline preview when focused, otherwise the whole app.
    @objc func zoomIn(_ sender: Any?) {
        if isFilePreviewShown && filePreview.hasKeyboard { filePreview.zoomIn(); return }
        setUIScale(UIScale.next(UIScale.factor, steps: 1))
    }
    @objc func zoomOut(_ sender: Any?) {
        if isFilePreviewShown && filePreview.hasKeyboard { filePreview.zoomOut(); return }
        setUIScale(UIScale.next(UIScale.factor, steps: -1))
    }
    @objc func resetZoom(_ sender: Any?) {
        if isFilePreviewShown && filePreview.hasKeyboard { filePreview.resetZoom(); return }
        setUIScale(1)
    }

    // ⌥⌘= / ⌥⌘- / ⌥⌘0: only the terminal text, as a base size the app zoom then scales.
    @objc func terminalZoomIn(_ sender: Any?) { setFontSize(fontSize + 1) }
    @objc func terminalZoomOut(_ sender: Any?) { setFontSize(fontSize - 1) }
    @objc func terminalActualSize(_ sender: Any?) { setFontSize(Self.defaultFontSize) }

    /// The terminal font size shown: the user's base size at the app zoom, on a half-point grid.
    var terminalFontSize: CGFloat { (fontSize * UIScale.factor * 2).rounded() / 2 }

    /// Sets the terminal's base size (8–32 pt at 100%).
    func setFontSize(_ size: CGFloat) {
        fontSize = min(max(size, 8), 32)
        applyTerminalFont()
    }

    // Each pane whose font differs re-measures once and sends its new viewport to the backend.
    func applyTerminalFont() {
        let size = terminalFontSize
        let font = Self.terminalFont(size: size)
        paneHosts.values.filter { $0.terminal.font.pointSize != size || $0.terminal.font.fontName != font.fontName }
            .forEach { $0.fontChanged(font) }
    }

    /// Applies terminal typography, line height, Option-as-Meta, and cursor style across all live panes.
    func applyTerminalPreferences() {
        applyTerminalFont()
        paneHosts.values.forEach { $0.applyTerminalPreferences() }
        settingsWindow?.reload()
    }

    /// Selects a curated `ClothoTheme` preset (`nil` restores Automatic dark/light), syncing
    /// chrome, every open pane, and `client.colors` across all connected daemons.
    func setColorTheme(_ id: ClothoThemeID?) {
        if let id {
            UserDefaults.standard.set(id.rawValue, forKey: Theme.themeDefaultsKey)
            let preset = ClothoTheme.theme(for: id)
            NSApp.appearance = preset.appearance == .dark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        } else {
            UserDefaults.standard.removeObject(forKey: Theme.themeDefaultsKey)
            NSApp.appearance = Theme.Mode.current.appearance
        }
        paneHosts.values.forEach { $0.applyTheme(force: true) }
        appearanceChanged()
        log("theme: \(id?.rawValue ?? "auto")")
    }

    /// Toggles subtle `NSVisualEffectView` vibrancy behind the sidebar (with solid fallback when off).
    func setSidebarVibrancy(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Theme.vibrancyDefaultsKey)
        sidebar?.setVibrancy(on)
        settingsWindow?.reload()
        log("sidebar vibrancy: \(on)")
    }

    /// Restores "Ask before closing" prompts for Panes, Tabs, and Workspaces.
    func resetCloseConfirmations() {
        for kind in ["Pane", "Tab", "Workspace"] {
            UserDefaults.standard.removeObject(forKey: "SkipCloseConfirm.\(kind)")
        }
        settingsWindow?.reload()
        log("settings: reset close confirmations")
    }

    /// Changes the app zoom: the chrome is rebuilt at the new size, then the terminal font follows.
    /// Settings › Appearance.
    func setAppearance(_ mode: Theme.Mode) {
        UserDefaults.standard.set(mode.rawValue, forKey: Theme.Mode.defaultsKey)
        NSApp.appearance = mode.appearance
        // The sidebar's toggle and Settings show the choice, even when what's shown doesn't change.
        sidebar?.footer.updateAppearanceButton()
        settingsWindow?.reload()
        log("appearance: \(mode.rawValue)")
    }

    /// The colours panes show in now, for the daemons to report to apps that ask (`client.colors`).
    var terminalColors: TerminalColors { TerminalColors(Theme.palette(for: NSApp.effectiveAppearance)) }

    /// Light and dark: dynamic colours follow by themselves; what was resolved into layers is set again,
    /// and the chrome is rebuilt. Overlays close (reopening them draws them in the new colours).
    func appearanceChanged() {
        Theme.followAppAppearance()
        // Apps in panes that ask (Claude Code's "auto" theme and others) learn the new background.
        let colors = terminalColors
        connections.values.forEach { $0.store.backend.setTerminalColors(colors) }
        paneHosts.values.forEach { $0.applyTheme(force: true) }
        guard let content = window?.contentView else {
            settingsWindow?.reload()
            return
        }
        content.withAppearance {
            container.layer?.backgroundColor = Theme.background.cgColor
            notchExtension.layer?.backgroundColor = Theme.sidebar.cgColor
            sidebar?.setVibrancy(Theme.sidebarVibrancy)
            shortcutsOverlay?.dismiss()
            quickOpen?.dismiss()
            sync()
            transferToast.refresh()
            overview?.refreshColors()
            viewWindowBar?.applyColors()
            viewCanvas?.applyColors()
            peerWindows.values.forEach { $0.applyColors() }
            secondaryWindows.forEach { $0.applyColors() }
        }
        settingsWindow?.reload()
        log("appearance is now \(NSApp.effectiveAppearance.isDark ? "dark" : "light")")
    }

    func setUIScale(_ factor: CGFloat) {
        let factor = UIScale.clamp(factor)
        guard factor != UIScale.factor else { return }
        UIScale.factor = factor
        UIScale.save(factor)
        tabBarHeight.constant = TabBarView.height
        updateTabBarInset()
        tabBar.applyScale()
        sidebar.applyScale()
        // At a larger zoom the footer may need more than the saved width; a hidden sidebar stays out of view.
        sidebarWidth.constant = savedSidebarWidth
        if isSidebarHidden { sidebarLeading.constant = -sidebarWidth.constant }
        if let noticeBar { splitTop.constant = noticeBar.fittingSize.height }
        overview?.applyScale()
        viewWindowBar?.applyScale()
        updatePrimaryViewWindowBarInsets()
        peerWindows.values.forEach { $0.applyScale() }
        secondaryWindows.forEach { $0.applyScale() }
        sync()
        transferToast.refresh()
        settingsWindow?.reload()
        applyTerminalFont()
        NotificationCenter.default.post(name: UIScale.didChange, object: nil)
        log("zoom: \(Int((factor * 100).rounded()))%, terminal \(terminalFontSize) pt")
        if UserDefaults.standard.bool(forKey: "LogSidebar") { logChromeFrames() }
    }

    /// Testing aid (LogSidebar): the sizes the zoom produced, laid out.
    func logChromeFrames() {
        window.contentView?.layoutSubtreeIfNeeded()
        func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] } + view.subviews.flatMap { all(type, in: $0) }
        }
        let header = all(MachineHeader.self, in: sidebar).first
        let row = all(WorkspaceRow.self, in: sidebar).first
        let tab = all(ChromeItem.self, in: tabBar).first
        let fmt = { (v: CGFloat) -> String in String(format: "%.1f", v) }
        func h(_ v: NSView?) -> String { fmt(v?.frame.height ?? 0) }
        func font(_ v: ChromeItem?) -> String { fmt(v?.label.font?.pointSize ?? 0) }
        func x(_ v: ChromeItem?) -> String { fmt(v?.label.frame.minX ?? 0) }
        func dot(_ v: SidebarRow?) -> String { fmt(v.map { $0.bounds.width - $0.badge.frame.midX } ?? 0) }
        var parts: [String] = []
        parts.append("frames at \(Int((UIScale.factor * 100).rounded()))%: tab bar h \(fmt(tabBar.frame.height)), tab h \(h(tab)) font \(font(tab))")
        parts.append("header h \(h(header))")
        parts.append("workspace row h \(h(row)) font \(font(row)) x \(x(row))")
        parts.append("dot \(dot(row)) from the edge")
        parts.append("terminal \(fmt(terminalFontSize)) pt")
        log(parts.joined(separator: ", "))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if MenuBarController.keepsRunningWhenWindowClosed {
            log("keeping app alive in menu bar after last window closed")
            return false
        }
        log("quitting: the last window closed")
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { bringMainWindowForward() }
        return true
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
