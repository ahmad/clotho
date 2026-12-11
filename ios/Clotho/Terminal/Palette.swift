import ClothoKit
import SwiftTerm
import SwiftUI
import UIKit

/// The terminal's colours in each appearance: ClothoKit's ClothoPalette, shared with the Mac app.
typealias TerminalPalette = ClothoPalette

extension Notification.Name {
    static let terminalThemeChanged = Notification.Name("clotho.terminalThemeChanged")
    static let terminalMetalPreferenceChanged = Notification.Name("clotho.terminalMetalPreferenceChanged")
}

/// Terminal rendering preferences stored in `UserDefaults` (app target only, never compiled into extensions).
enum TerminalPreferences {
    static let useMetalKey = "TerminalUseMetal"

    /// Whether SwiftTerm's Metal GPU renderer is enabled (default `true`, with automatic CoreGraphics fallback
    /// when Metal is unavailable).
    static var useMetal: Bool {
        get { UserDefaults.standard.object(forKey: useMetalKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: useMetalKey)
            notifyMetalChanged()
        }
    }

    static func notifyMetalChanged() {
        NotificationCenter.default.post(name: .terminalMetalPreferenceChanged, object: nil)
    }
}

/// Curated terminal color theme choice (`ClothoKit.ClothoTheme`), defaulting to `.followAppearance` so Light/Dark
/// system and `AppearanceChoice` picks map directly to Clotho Light (#F7F7F5) and Clotho Dark (#1D2022).
enum ThemeChoice: String, CaseIterable, Identifiable {
    case followAppearance = "follow_appearance"
    case clothoDark = "clotho_dark"
    case clothoLight = "clotho_light"
    case tokyoNight = "tokyo_night"
    case catppuccinMocha = "catppuccin_mocha"
    case solarizedDark = "solarized_dark"
    case highContrast = "high_contrast"

    static let storageKey = "TerminalTheme"

    var id: String { rawValue }

    var themeID: ClothoThemeID? {
        self == .followAppearance ? nil : ClothoThemeID(rawValue: rawValue)
    }

    var title: String {
        if let id = themeID { return ClothoTheme.theme(for: id).name }
        return "Follow Appearance"
    }

    var previewPalette: ClothoPalette? {
        themeID.map { ClothoTheme.theme(for: $0).palette }
    }

    static var saved: ThemeChoice {
        UserDefaults.standard.string(forKey: storageKey).flatMap(ThemeChoice.init(rawValue:)) ?? .followAppearance
    }

    static func resolveTheme(for traits: UITraitCollection, choice: ThemeChoice = saved) -> ClothoTheme {
        ClothoTheme.resolve(id: choice.themeID, systemIsDark: traits.userInterfaceStyle != .light)
    }

    static func notifyChanged() {
        NotificationCenter.default.post(name: .terminalThemeChanged, object: nil)
    }
}

extension ClothoPalette {
    static func current(_ traits: UITraitCollection) -> ClothoPalette {
        ThemeChoice.resolveTheme(for: traits).palette
    }

    /// SwiftTerm's selection colour, put back when leaving light.
    private static let swiftTermSelection = UIColor(red: 0, green: 166.0 / 255.0, blue: 178.0 / 255.0, alpha: 1.0)

    func apply(to terminal: TerminalView) {
        terminal.installColors(ansi.map { hex in
            SwiftTerm.Color(red8: UInt16(hex >> 16 & 0xFF), green8: UInt16(hex >> 8 & 0xFF), blue8: UInt16(hex & 0xFF))
        })
        terminal.nativeBackgroundColor = UIColor(hex: background)
        terminal.nativeForegroundColor = UIColor(hex: foreground)
        terminal.caretColor = UIColor(hex: caret)
        terminal.selectedTextBackgroundColor = selection.map { UIColor(hex: $0) } ?? Self.swiftTermSelection
        terminal.setNeedsDisplay()
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// The app's appearance: the system's, or one chosen in the app (as on the Mac).
enum AppearanceChoice: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// UIKit's override, which reaches sheets and the keyboard too (SwiftUI's preferredColorScheme(nil)
    /// doesn't always undo an earlier choice).
    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }

    static let storageKey = "Appearance"

    static var saved: AppearanceChoice {
        UserDefaults.standard.string(forKey: storageKey).flatMap(AppearanceChoice.init(rawValue:)) ?? .system
    }

    /// Every window of the app takes the saved choice (each new window does too, from RootView).
    @MainActor static func applyToAllWindows() {
        let style = saved.interfaceStyle
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            scene.windows.forEach { $0.overrideUserInterfaceStyle = style }
        }
    }
}

/// Picks the appearance; in the Machines toolbar.
struct AppearanceMenu: View {
    @AppStorage(AppearanceChoice.storageKey) private var choice = AppearanceChoice.system

    var body: some View {
        Menu {
            Picker("Appearance", selection: $choice) {
                ForEach(AppearanceChoice.allCases) { Text($0.title).tag($0) }
            }
            // Until Home has a settings menu (phase 2).
            Section { KeepPreviewsToggle() }
        } label: {
            // "Display": the appearance and Keep Pane Previews (and distinct from the pane menu's Appearance).
            Label("Display", systemImage: "circle.lefthalf.filled")
        }
        .onChange(of: choice) { AppearanceChoice.applyToAllWindows() }
    }
}

/// The same choice as a submenu, inside another menu.
struct AppearancePicker: View {
    @AppStorage(AppearanceChoice.storageKey) private var choice = AppearanceChoice.system

    var body: some View {
        Picker(selection: $choice) {
            ForEach(AppearanceChoice.allCases) { Text($0.title).tag($0) }
        } label: {
            Label("Appearance", systemImage: "circle.lefthalf.filled")
        }
        .pickerStyle(.menu)
        .onChange(of: choice) { AppearanceChoice.applyToAllWindows() }
    }
}
