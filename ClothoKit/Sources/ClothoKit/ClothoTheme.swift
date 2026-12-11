import Foundation

// Curated theme presets shared across macOS and iOS, each producing a full `ClothoPalette` and
// `TerminalColors` synced to `clothod` via `client.colors` (OSC 10/11/12/4 + mode 2031).

public enum ClothoThemeID: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case clothoDark = "clotho_dark"
    case clothoLight = "clotho_light"
    case tokyoNight = "tokyo_night"
    case catppuccinMocha = "catppuccin_mocha"
    case solarizedDark = "solarized_dark"
    case highContrast = "high_contrast"

    public var id: String { rawValue }
}

public struct ClothoTheme: Equatable, Sendable, Identifiable {
    public let id: ClothoThemeID
    public let name: String
    public let appearance: ClothoPalette.Appearance
    public let palette: ClothoPalette

    /// Ready for `SessionBackend.setTerminalColors(_:)` (`client.colors`).
    public var terminalColors: TerminalColors { TerminalColors(palette) }

    public init(id: ClothoThemeID, name: String, appearance: ClothoPalette.Appearance, palette: ClothoPalette) {
        self.id = id
        self.name = name
        self.appearance = appearance
        self.palette = palette
    }

    public static let clothoDark = ClothoTheme(
        id: .clothoDark,
        name: "Clotho Dark",
        appearance: .dark,
        palette: .dark
    )

    public static let clothoLight = ClothoTheme(
        id: .clothoLight,
        name: "Clotho Light",
        appearance: .light,
        palette: .light
    )

    public static let tokyoNight = ClothoTheme(
        id: .tokyoNight,
        name: "Tokyo Night",
        appearance: .dark,
        palette: ClothoPalette(
            background: 0x1A1B26, foreground: 0xC0CAF5, caret: 0x7AA2F7, selection: 0x33467C,
            chrome: 0x16161E, hover: 0x24283B, divider: 0x3B4261, dimText: 0x787C99, accent: 0x7AA2F7,
            ansi: [
                0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
                0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5,
            ]
        )
    )

    public static let catppuccinMocha = ClothoTheme(
        id: .catppuccinMocha,
        name: "Catppuccin Mocha",
        appearance: .dark,
        palette: ClothoPalette(
            background: 0x1E1E2E, foreground: 0xCDD6F4, caret: 0xF5E0DC, selection: 0x45475A,
            chrome: 0x181825, hover: 0x2A2B3D, divider: 0x45475A, dimText: 0x9399B2, accent: 0x89B4FA,
            ansi: [
                0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
                0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8,
            ]
        )
    )

    public static let solarizedDark = ClothoTheme(
        id: .solarizedDark,
        name: "Solarized Dark",
        appearance: .dark,
        palette: ClothoPalette(
            background: 0x002B36, foreground: 0x93A1A1, caret: 0x268BD2, selection: 0x073642,
            chrome: 0x00212B, hover: 0x073642, divider: 0x264B55, dimText: 0x657B83, accent: 0x2AA198,
            ansi: [
                0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
                0x586E75, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3,
            ]
        )
    )

    public static let highContrast = ClothoTheme(
        id: .highContrast,
        name: "High Contrast",
        appearance: .dark,
        palette: ClothoPalette(
            background: 0x000000, foreground: 0xFFFFFF, caret: 0x4FC3F7, selection: 0x264F78,
            chrome: 0x0A0A0A, hover: 0x1E1E1E, divider: 0x6E6E6E, dimText: 0xB8C0C8, accent: 0x64B5F6,
            ansi: [
                0x000000, 0xFF6B6B, 0x5CE68A, 0xFFD93D, 0x64B5F6, 0xEA80FC, 0x4DD0E1, 0xEAEAEA,
                0x666666, 0xFF8A80, 0x69F0AE, 0xFFE57F, 0x82B1FF, 0xF48FB1, 0x84FFFF, 0xFFFFFF,
            ]
        )
    )

    public static let all: [ClothoTheme] = [
        .clothoDark,
        .clothoLight,
        .tokyoNight,
        .catppuccinMocha,
        .solarizedDark,
        .highContrast,
    ]

    public static func theme(for id: ClothoThemeID) -> ClothoTheme {
        switch id {
        case .clothoDark: return .clothoDark
        case .clothoLight: return .clothoLight
        case .tokyoNight: return .tokyoNight
        case .catppuccinMocha: return .catppuccinMocha
        case .solarizedDark: return .solarizedDark
        case .highContrast: return .highContrast
        }
    }

    /// Resolves an optional user theme choice (nil = follow system dark/light Clotho defaults).
    public static func resolve(id: ClothoThemeID?, systemIsDark: Bool) -> ClothoTheme {
        if let id { return theme(for: id) }
        return systemIsDark ? .clothoDark : .clothoLight
    }
}
