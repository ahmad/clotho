import AppKit
import ClothoKit
import XCTest
@testable import Clotho

/// Selection in the tab bar and the sidebar has its own look: an accent fill clearly stronger than hover, a
/// semibold foreground title and a marker, by brightness and never by hue alone; grey while the window isn't
/// key. A highlighted Workspace keeps its colour under the selection. Contrast is measured with each fill
/// composited over the chrome.
@MainActor
final class SelectionLookTests: XCTestCase {
    private var savedTheme: Any?

    override func setUp() {
        _ = NSApplication.shared
        savedTheme = UserDefaults.standard.object(forKey: Theme.themeDefaultsKey)
    }

    override func tearDown() {
        ChromeItem.keyWindowOverride = nil
        UserDefaults.standard.set(savedTheme, forKey: Theme.themeDefaultsKey)
    }

    // MARK: Colour helpers

    private static func rgb(_ color: NSColor) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let c = color.usingColorSpace(.sRGB) ?? color
        return (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
    }

    /// `color` (with its alpha) over the opaque `base`, as 0xRRGGBB. Call with the appearance current.
    private static func over(_ color: NSColor, _ base: UInt32) -> UInt32 {
        let c = rgb(color), b = rgb(NSColor(hex: base))
        func channel(_ x: CGFloat, _ y: CGFloat) -> UInt32 { UInt32((x * c.a + y * (1 - c.a)) * 255 + 0.5) }
        return channel(c.r, b.r) << 16 | channel(c.g, b.g) << 8 | channel(c.b, b.b)
    }

    private static func hex(_ color: NSColor) -> UInt32 { over(color, 0) }

    private static func contrast(_ a: UInt32, _ b: UInt32) -> Double { ClothoPalette.contrast(a, b) }

    /// The automatic light and dark palettes, then every theme, each in its own appearance.
    private var palettes: [(name: String, theme: ClothoThemeID?, dark: Bool)] {
        [("light", nil, false), ("dark", nil, true)]
            + ClothoThemeID.allCases.map { ($0.rawValue, $0, ClothoTheme.theme(for: $0).appearance == .dark) }
    }

    /// Runs `body` with the theme chosen (nil: Automatic) and its appearance current, so tokens resolve to it.
    private func with(_ theme: ClothoThemeID?, dark: Bool, _ body: () -> Void) {
        if let theme { UserDefaults.standard.set(theme.rawValue, forKey: Theme.themeDefaultsKey) } else {
            UserDefaults.standard.removeObject(forKey: Theme.themeDefaultsKey)
        }
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance(body)
    }

    /// Where a third-party theme's own colours fall short of the bar with the shared tokens, the floor it
    /// does reach (measured), so it can't get worse. Solarized's accent is nearly as light as its text and its
    /// red; Tokyo Night's and Solarized's hover is already strong, so the grey inactive fill sits near it.
    private static let shortfalls: [String: Double] = [
        "solarized_dark title active": 3.3, "solarized_dark mark 1 active": 1.9,
        "solarized_dark title inactive": 4.35, "solarized_dark vs hover inactive": 1.1,
        "tokyo_night vs hover inactive": 1.2,
    ]

    private static func bar(_ check: String, _ palette: String, active: Bool, _ threshold: Double) -> Double {
        shortfalls["\(palette) \(check) \(active ? "active" : "inactive")"] ?? threshold
    }

    // MARK: The look, as a pure function

    func testSelectionIsStrongerThanHoverInEveryPalette() {
        for (name, theme, dark) in palettes {
            with(theme, dark: dark) {
                let chrome = Self.hex(Theme.sidebar)
                let hover = Self.over(Theme.hover, chrome)
                let marks = [Theme.accent, Theme.danger, Theme.success, Theme.caution].map(Self.hex)
                for style in [ChromeItem.SelectionStyle.row, .tab] {
                    var strength: [Bool: Double] = [:]
                    for active in [true, false] {
                        let look = { (selected: Bool, hovering: Bool) in
                            ChromeItem.look(style: style, selected: selected, hovering: hovering, active: active, highlight: nil, dark: dark)
                        }
                        let selected = look(true, false)
                        let fill = Self.over(selected.fill, chrome)
                        let where_ = "\(name) \(style) \(active ? "active" : "inactive")"
                        strength[active] = Self.contrast(fill, chrome)
                        if active {
                            XCTAssertGreaterThanOrEqual(Self.contrast(fill, hover), 1.4, "selected vs hover, \(where_)")
                            XCTAssertGreaterThanOrEqual(Self.contrast(fill, chrome), 1.5, "selected vs the chrome, \(where_)")
                        } else {
                            XCTAssertGreaterThanOrEqual(Self.contrast(fill, hover), Self.bar("vs hover", name, active: false, 1.25),
                                                        "selected vs hover, \(where_)")
                        }
                        XCTAssertGreaterThanOrEqual(Self.contrast(Self.hex(Theme.foreground), fill), Self.bar("title", name, active: active, 4.5),
                                                    "the title, \(where_)")
                        for (index, mark) in marks.enumerated() {
                            XCTAssertGreaterThanOrEqual(Self.contrast(mark, fill), Self.bar("mark \(index)", name, active: active, 2.0),
                                                        "mark \(index) on the fill, \(where_)")
                        }
                        XCTAssertEqual(look(true, true), selected, "hover changes nothing on a selected item, \(where_)")
                        XCTAssertEqual(selected.text, Theme.foreground)
                        XCTAssertEqual(selected.weight, .semibold, "semibold on rows and Tabs alike")
                        XCTAssertEqual(selected.marker, active ? Theme.accent : Theme.dimText)
                        for (hovering, unselected) in [(false, look(false, false)), (true, look(false, true))] {
                            XCTAssertEqual(unselected.weight, .regular, where_)
                            XCTAssertNil(unselected.marker, "the marker only when selected, \(where_)")
                            XCTAssertEqual(unselected.text, Theme.dimText)
                            XCTAssertEqual(unselected.fill, hovering ? Theme.hover : .clear, "hover is the faint neutral hover, \(where_)")
                        }
                    }
                    XCTAssertLessThan(strength[false]!, strength[true]!, "inactive is weaker than active, \(name) \(style)")
                }
            }
        }
    }

    func testRestingTextAndThePlainStyle() {
        let resting = ChromeItem.look(style: .row, selected: false, hovering: true, active: true, highlight: nil, dark: false, restingText: Theme.foreground)
        XCTAssertEqual(resting.text, Theme.foreground)
        XCTAssertEqual(ChromeItem.look(style: .row, selected: true, hovering: false, active: true, highlight: nil, dark: false,
                                       restingText: Theme.secondaryText).text, Theme.foreground)
        // .plain keeps its own colours and only its old text rule.
        let plain = (selected: NSColor.red, hover: NSColor.blue)
        XCTAssertEqual(ChromeItem.look(style: .plain, selected: false, hovering: true, active: true, highlight: nil, dark: false, plain: plain).fill, .blue)
        XCTAssertEqual(ChromeItem.look(style: .plain, selected: true, hovering: true, active: true, highlight: nil, dark: false, plain: plain).fill, .red)
        XCTAssertEqual(ChromeItem.look(style: .plain, selected: false, hovering: false, active: true, highlight: nil, dark: false, plain: plain).fill, .clear)
        XCTAssertNil(ChromeItem.look(style: .plain, selected: true, hovering: false, active: true, highlight: nil, dark: false).marker)
    }

    /// One colour, composited in sRGB: alpha a2 + a1(1 − a2).
    func testTheCompositeIsTheOverOperator() {
        let base = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.2)
        let mixed = Self.rgb(ChromeItem.composite(NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), alpha: 0.4, over: base))
        XCTAssertEqual(mixed.a, 0.4 + 0.2 * 0.6, accuracy: 0.0001)
        XCTAssertEqual(mixed.r, 0.12 / 0.52, accuracy: 0.0001)
        XCTAssertEqual(mixed.b, 0.4 / 0.52, accuracy: 0.0001)
        XCTAssertEqual(Self.rgb(ChromeItem.composite(.white, alpha: 0.3, over: .clear)).a, 0.3, accuracy: 0.0001)
    }

    /// A highlighted Workspace keeps its colour under the selection, and still reads as selected.
    func testHighlightedRowsShowTheSelectionOverTheirColour() {
        for dark in [false, true] {
            with(nil, dark: dark) {
                let chrome = Self.hex(Theme.sidebar)
                for color in WorkspaceHighlight.allCases {
                    for active in [true, false] {
                        let look = { (selected: Bool, hovering: Bool) in
                            ChromeItem.look(style: .row, selected: selected, hovering: hovering, active: active, highlight: color.color, dark: dark)
                        }
                        let where_ = "\(color) \(dark ? "dark" : "light") \(active ? "active" : "inactive")"
                        let selected = Self.over(look(true, false).fill, chrome)
                        let hovered = Self.over(look(false, true).fill, chrome)
                        let resting = Self.over(look(false, false).fill, chrome)
                        if active {
                            // Yellow in dark is the closest, at 1.247 (the plan's estimate: 1.25).
                            XCTAssertGreaterThanOrEqual(Self.contrast(selected, hovered), color == .yellow && dark ? 1.24 : 1.25,
                                                        "selected vs hovered, \(where_)")
                            XCTAssertGreaterThanOrEqual(Self.contrast(selected, resting), 1.5, "selected vs resting, \(where_)")
                        }
                        XCTAssertGreaterThanOrEqual(Self.contrast(Self.hex(Theme.foreground), selected), 4.0, "the title, \(where_)")
                        XCTAssertEqual(look(true, true), look(true, false), where_)
                        // Not selected: the plain highlight, key window or not.
                        for hovering in [false, true] {
                            let fill = Self.rgb(look(false, hovering).fill)
                            let plain = Self.rgb(color.color.withAlphaComponent(WorkspaceHighlights.alpha(dark: dark, hovering: hovering)))
                            XCTAssertEqual(fill.r, plain.r, accuracy: 0.001, where_)
                            XCTAssertEqual(fill.g, plain.g, accuracy: 0.001, where_)
                            XCTAssertEqual(fill.b, plain.b, accuracy: 0.001, where_)
                            XCTAssertEqual(fill.a, plain.a, accuracy: 0.001, where_)
                        }
                    }
                }
            }
        }
    }

    // MARK: The views

    private func fill(_ item: ChromeItem) -> CGColor? { item.layer?.backgroundColor }

    private func expected(_ item: ChromeItem, active: Bool) -> CGColor {
        var color: CGColor!
        item.effectiveAppearance.performAsCurrentDrawingAppearance {
            color = ChromeItem.look(style: item.selectionStyle, selected: item.isSelected, hovering: item.isHovering, active: active,
                                    highlight: item.highlight, dark: item.effectiveAppearance.isDark, restingText: item.restingTextColor).fill.cgColor
        }
        return color
    }

    private func marker(_ item: ChromeItem, radius: CGFloat) -> NSView? {
        item.subviews.first { $0.layer?.cornerRadius == radius && !($0 is NSTextField) && !($0 is NSButton) }
    }

    func testTabsAndRowsDrawTheLook() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let tab = ChromeItem(closable: true)
            tab.appearance = NSAppearance(named: name)
            tab.selectionStyle = .tab
            tab.label.font = NSFont.systemFont(ofSize: s(13))
            let row = WorkspaceRow()
            row.appearance = NSAppearance(named: name)
            row.set(mark: nil, tabs: 3)
            for (item, radius) in [(tab as ChromeItem, s(1)), (row, s(1.5))] {
                for active in [true, false] {
                    ChromeItem.keyWindowOverride = active
                    for (selected, hovering) in [(false, false), (false, true), (true, false), (true, true)] {
                        item.isSelected = selected
                        item.setHovering(hovering)
                        item.isSelected = selected
                        let where_ = "\(name) \(item.selectionStyle) selected \(selected) hovering \(hovering) active \(active)"
                        XCTAssertEqual(fill(item), expected(item, active: active), where_)
                        XCTAssertEqual(item.isAccessibilitySelected(), selected, where_)
                        XCTAssertEqual(item.label.font, NSFont.systemFont(ofSize: item.label.font!.pointSize, weight: selected ? .semibold : .regular), where_)
                        XCTAssertEqual(marker(item, radius: radius)?.isHidden, !selected, where_)
                    }
                    let tint = try XCTUnwrap(marker(item, radius: radius)?.layer?.backgroundColor)
                    var grey: CGColor!, accent: CGColor!
                    item.effectiveAppearance.performAsCurrentDrawingAppearance {
                        grey = Theme.dimText.cgColor
                        accent = Theme.accent.cgColor
                    }
                    XCTAssertEqual(tint, active ? accent : grey, "the marker greys in an inactive window")
                }
            }
            XCTAssertEqual(row.tabCount.textColor, Theme.secondaryText, "the tab count steps up on the selected fill")
            row.isSelected = false
            XCTAssertEqual(row.tabCount.textColor, Theme.faintText)
        }
    }

    func testTheUnderlineIsThreePoints() throws {
        let tab = ChromeItem(closable: true)
        tab.frame = NSRect(x: 0, y: 0, width: 160, height: 32)
        tab.selectionStyle = .tab
        tab.isSelected = true
        tab.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(marker(tab, radius: s(1))).frame.height, s(3), accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(marker(tab, radius: s(1))).frame.minY, 0, accuracy: 0.01)
    }

    /// An inactive window: the same structure, in grey, weaker.
    func testKeyWindowOverrideFalseGivesTheGreyLook() throws {
        let row = WorkspaceRow()
        row.appearance = NSAppearance(named: .darkAqua)
        ChromeItem.keyWindowOverride = true
        row.isSelected = true
        let active = try XCTUnwrap(fill(row))
        ChromeItem.keyWindowOverride = false
        row.isSelected = true
        let inactive = try XCTUnwrap(fill(row))
        XCTAssertNotEqual(active, inactive)
        var grey: NSColor!
        row.effectiveAppearance.performAsCurrentDrawingAppearance {
            grey = ChromeItem.composite(Theme.dimText, alpha: Theme.inactiveSelectionAlpha, over: .clear)
        }
        XCTAssertEqual(inactive, grey.cgColor)
    }

    func testVoiceOverSaysSelectedOnTabsAndRowsOnly() {
        let plain = ChromeItem(closable: false)
        plain.isSelected = true
        XCTAssertFalse(plain.isAccessibilitySelected(), "plain items (agent rows, disclosure rows) aren't selectable")
        let tab = ChromeItem(closable: true)
        tab.selectionStyle = .tab
        XCTAssertFalse(tab.isAccessibilitySelected())
        tab.isSelected = true
        XCTAssertTrue(tab.isAccessibilitySelected())
        let row = WorkspaceRow()
        row.isSelected = true
        XCTAssertTrue(row.isAccessibilitySelected())
        XCTAssertEqual(row.accessibilityRole(), .button, "still a button")
    }

    // MARK: Review images

    private func refresh(_ view: NSView) {
        (view as? ChromeItem)?.viewDidChangeEffectiveAppearance()
        view.subviews.forEach(refresh)
    }

    private func write(_ view: NSView, _ path: String) throws {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return XCTFail("no image") }
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// Review images: the tab bar and the sidebar's Workspace rows in every state, light and dark, in an active
    /// and an inactive window. Runs only with CLOTHO_SNAPSHOT_DIR set.
    func testSnapshotsForReview() throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        let saved = NSApp.appearance
        defer {
            NSApp.appearance = saved
            Theme.followAppAppearance()
        }
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            Theme.followAppAppearance()
            for active in [true, false] {
                ChromeItem.keyWindowOverride = active
                let state = active ? "active" : "inactive"
                // The tab bar: the selected Tab beside a hovered one, and a Tab whose agent needs you, selected
                // and not.
                let barWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
                barWindow.isReleasedWhenClosed = false
                barWindow.appearance = NSApp.appearance
                let bar = TabBarView(frame: barWindow.contentView!.bounds)
                bar.autoresizingMask = [.width]
                barWindow.contentView!.addSubview(bar)
                typealias Spec = (id: TabID, title: String, custom: String?, maximized: Bool, mark: AgentMark?, agent: String?)
                for (label, selected) in [("needsyou-selected", TabID(1)), ("plain-selected", TabID(3))] {
                    let tabs: [Spec] = [(1, "alerts", nil, false, .needsYou, nil), (2, "build", nil, false, nil, nil),
                                        (3, "zsh", nil, false, nil, nil), (4, "tests", nil, false, .needsYou, nil)]
                    bar.update(tabs: tabs, selected: selected)
                    bar.layoutSubtreeIfNeeded()
                    bar.tabItems.forEach { $0.setHovering(false) }
                    bar.tabItems[1].setHovering(true)
                    refresh(bar)
                    try write(bar, "\(folder)/selection-tabs-\(label)-\(state)-\(name).png")
                }
                barWindow.close()

                // Sidebar Workspace rows: plain resting, hovered, selected, selected and hovered; then each
                // highlight resting, hovered and selected.
                let rowWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 16 * 30 + 8), styleMask: [.titled], backing: .buffered, defer: false)
                rowWindow.isReleasedWhenClosed = false
                rowWindow.appearance = NSApp.appearance
                let column = NSView(frame: rowWindow.contentView!.bounds)
                column.wantsLayer = true
                column.layer?.backgroundColor = Theme.sidebar.cgColor
                rowWindow.contentView!.addSubview(column)
                var specs: [(String, WorkspaceHighlight?, Bool, Bool)] = [
                    ("resting", nil, false, false), ("hovered", nil, false, true),
                    ("selected", nil, true, false), ("selected+hovered", nil, true, true),
                ]
                for color in [WorkspaceHighlight.red, .yellow, .blue, .gray] {
                    specs += [("\(color.rawValue) resting", color, false, false), ("\(color.rawValue) hovered", color, false, true),
                              ("\(color.rawValue) selected", color, true, false)]
                }
                for (index, (title, color, selected, hovering)) in specs.enumerated() {
                    let row = WorkspaceRow()
                    row.label.stringValue = title
                    row.set(mark: index % 5 == 0 ? AgentMarkCount(mark: .needsYou, count: 1) : nil, tabs: 3)
                    row.frame = NSRect(x: 8, y: column.bounds.height - 4 - CGFloat(index + 1) * 30, width: 224, height: 28)
                    column.addSubview(row)
                    row.highlight = color?.color
                    row.isSelected = selected
                    row.setHovering(hovering)
                }
                refresh(column)
                try write(column, "\(folder)/selection-rows-\(state)-\(name).png")
                rowWindow.close()
            }
        }
    }
}
