import AppKit
import ClothoKit
import QuartzCore

// The one state every surface shows for an agent: the sidebar's inbox, a workspace row, a tab, the pane
// header, the ask bar and the command bar all draw from AgentMark, so they can't disagree about whether
// an agent needs the user, failed, finished or is working.

/// What an agent is to the user right now. An agent with nothing to show (idle, resolved, settling, or
/// muted and not running) has no mark.
enum AgentMark: Equatable, CaseIterable {
    /// It waits for the user: a permission request, a question, a bell.
    case needsYou
    /// Its turn failed.
    case error
    /// Its turn finished and nobody has looked yet.
    case done
    /// It's running.
    case working

    var color: NSColor {
        switch self {
        case .needsYou: return Theme.caution
        case .error: return Theme.danger
        case .done: return Theme.success
        case .working: return Theme.accent
        }
    }

    /// The colour's palette value, for the tint and for contrast checks.
    func hex(for appearance: ClothoPalette.Appearance) -> UInt32 {
        let palette = ClothoPalette.for(appearance)
        switch self {
        case .needsYou: return palette.ansi[3]
        case .error: return palette.ansi[1]
        case .done: return palette.ansi[2]
        case .working: return palette.accent
        }
    }

    var label: String {
        switch self {
        case .needsYou: return AgentStatusGroup.needsYou.title
        case .error: return "Error"
        case .done: return AgentStatusGroup.done.title
        case .working: return AgentStatusGroup.working.title
        }
    }

    /// How much of the mark's colour a chip's background takes, over whatever is behind it. Chip text is
    /// `Theme.foreground`, which stays above 4.5:1 on these over the chrome and over a pane (AgentMarkTests).
    static func tintAlpha(for appearance: ClothoPalette.Appearance) -> CGFloat {
        appearance == .dark ? 0.22 : 0.18
    }

    /// A chip's background in one appearance.
    func tint(for appearance: ClothoPalette.Appearance) -> NSColor {
        NSColor(hex: hex(for: appearance)).withAlphaComponent(Self.tintAlpha(for: appearance))
    }

    /// A chip's background, following the appearance it's drawn in.
    var tint: NSColor {
        NSColor(name: nil) { [self] in tint(for: $0.isDark ? .dark : .light) }
    }

    /// "waiting 2 min" for an agent that needs the user, "6 min" for one that's working, nothing for the
    /// rest (and when the daemon gave no time).
    func elapsedText(since: Double?, now: Date = Date()) -> String {
        guard let since, self == .needsYou || self == .working else { return "" }
        let seconds = max(0, Int(now.timeIntervalSince1970 - since))
        let time: String
        switch seconds {
        case ..<60: time = "<1 min"
        case ..<3600: time = "\(seconds / 60) min"
        case ..<86400: time = "\(seconds / 3600) h"
        default: time = "\(seconds / 86400) d"
        }
        return self == .needsYou ? "waiting \(time)" : time
    }

    /// The most urgent mark among some agents (by `AgentInfo.urgency`) and how many of them carry it; nil
    /// when none has a mark.
    static func summary(of agents: [AgentInfo]) -> AgentMarkCount? {
        let marked = agents.compactMap { info in info.mark.map { (mark: $0, urgency: info.urgency) } }
        guard let first = marked.min(by: { ($0.urgency, $0.mark.order) < ($1.urgency, $1.mark.order) }) else { return nil }
        return AgentMarkCount(mark: first.mark, count: marked.filter { $0.mark == first.mark }.count)
    }

    /// Between agents of the same urgency.
    private var order: Int { Self.allCases.firstIndex(of: self)! }
}

/// A place's mark (a workspace's, a tab's): its most urgent agent's, and how many of its agents carry it.
struct AgentMarkCount: Equatable {
    var mark: AgentMark
    var count: Int
}

extension AgentInfo {
    /// The agent's mark. Anything whose attention is raised shows, so nothing that wants the user
    /// disappears: a failed turn as Error, a finished turn that asks nothing as Done, and the rest (a
    /// wait, a finished turn that asks, a bell while it runs) as Needs you. With no attention only a
    /// running or starting agent has one. The grouping is ClothoKit's (`activeStatusGroup`), shared with
    /// iOS; Error is the Mac's own mark within Needs you.
    var mark: AgentMark? {
        switch activeStatusGroup {
        case .needsYou?: return state == .error ? .error : .needsYou
        case .done?: return .done
        case .working?: return .working
        case nil: return nil
        }
    }

    /// The agent's line in the inbox: the request it waits on ("Allow Bash: npm test"), else what it asks
    /// or last said, on one line. Nil when it said nothing.
    var inboxText: String? {
        pendingRequests.first?.askText ?? headline
    }
}

extension PermissionRequest {
    /// Human-readable request line for a row, ask bar, or button beside Allow and Deny.
    /// Drops a trailing "?" only for legacy `"Allow <Tool>...?"` prompts so tool-aware copy
    /// (`"Run: npm test"`, `"Edit file.swift"`, `"Which DB?"`, `"Plan ready to review"`) stays intact.
    var askText: String {
        let q = question
        if q.hasPrefix("Allow "), q.hasSuffix("?") {
            return String(q.dropLast())
        }
        return q
    }
}

/// The sidebar's inbox: every agent with a mark, in three sections.
enum AgentInbox {
    /// Needs you holds the agents that wait and the ones that failed, the longest wait first (one with no
    /// time last). Done and Working have the most recent first (no time last). Uses ClothoKit's
    /// `AgentDirectory.comesBeforeWithinGroup` so Mac and iOS share identical deterministic ordering.
    static func sections(_ entries: [AgentEntry]) -> (needsYou: [AgentEntry], done: [AgentEntry], working: [AgentEntry]) {
        func sort(_ items: [AgentEntry], group: AgentStatusGroup) -> [AgentEntry] {
            items.sorted {
                AgentDirectory.comesBeforeWithinGroup(
                    group: group,
                    aSince: $0.info.since, aKey: AlertPaneKey(machine: $0.machine, pane: $0.pane),
                    bSince: $1.info.since, bKey: AlertPaneKey(machine: $1.machine, pane: $1.pane)
                )
            }
        }
        let needsYou = sort(entries.filter { $0.info.mark == .needsYou || $0.info.mark == .error }, group: .needsYou)
        let done = sort(entries.filter { $0.info.mark == .done }, group: .done)
        let working = sort(entries.filter { $0.info.mark == .working }, group: .working)
        return (needsYou, done, working)
    }
}

extension AppDelegate {
    /// The most urgent agent mark for a workspace's or a tab's panes on a machine, and how many of their
    /// agents carry it. Nil when no agent there has a mark, or the machine's agents aren't watched.
    func agentMark(machine: MachineKey, panes: [PaneID]) -> AgentMarkCount? {
        guard monitorsAgents(machine), let state = connections[machine]?.store.state else { return nil }
        return AgentMark.summary(of: panes.compactMap { state.pane($0)?.agent })
    }

    /// The agent whose mark `agentMark` gives: the most urgent among the panes' agents that have a mark.
    func mostUrgentAgent(machine: MachineKey, panes: [PaneID]) -> AgentInfo? {
        guard monitorsAgents(machine), let state = connections[machine]?.store.state else { return nil }
        return panes.compactMap { state.pane($0)?.agent }.filter { $0.mark != nil }.min { $0.urgency < $1.urgency }
    }

    /// Whether a machine's progress is drawn: its daemon has `pane.progress`, and it is connected (the
    /// model keeps the last progress it heard of, and a bar must not stand still for a machine that is gone).
    func showsProgress(_ store: ModelStore) -> Bool {
        store.isConnected && store.features.contains(.paneProgress)
    }

    /// Each Tab's progress, on a machine whose daemon has `pane.progress`: `PaneProgress.forTab` over the
    /// Tab's panes in layout order. Tabs with none aren't in it.
    func tabProgress(_ tabs: [Tab], in store: ModelStore) -> [TabID: PaneProgress] {
        guard showsProgress(store) else { return [:] }
        var result: [TabID: PaneProgress] = [:]
        for tab in tabs {
            let all = tab.layout.panes.compactMap { store.state.pane($0) }.filter { $0.exited == nil }.compactMap(\.progress)
            if let one = PaneProgress.forTab(all) { result[tab.id] = one }
        }
        return result
    }

    /// The progress of the panes these agents are in, for their rows and cards: only on machines whose
    /// daemon has `pane.progress`.
    func agentProgress(_ agents: [AgentEntry]) -> [PaneKey: PaneProgress] {
        var result: [PaneKey: PaneProgress] = [:]
        for entry in agents {
            guard let store = connections[entry.machine]?.store, showsProgress(store),
                  let progress = store.state.pane(entry.pane)?.progress else { continue }
            result[PaneKey(machine: entry.machine, pane: entry.pane)] = progress
        }
        return result
    }
}

/// An agent's mark, 8 pt: a dot in the mark's colour, or for a working agent a three-quarter ring that
/// turns. The turn's phase comes from the clock, so every ring is in step, including one in a row that
/// was just rebuilt. Under Reduce Motion, and outside a window, the ring stands still.
final class AgentMarkView: NSView {
    static var side: CGFloat { s(8) }
    /// One turn of the ring, in seconds.
    static let period: CFTimeInterval = 1
    /// Tests set this; otherwise the system's Reduce Motion.
    static var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    var mark: AgentMark {
        didSet { if mark != oldValue { apply() } }
    }

    private let shape = CAShapeLayer()
    /// Expanding beacon ring behind the dot for urgent marks (`.needsYou` / `.error`).
    private let pulseRing = CAShapeLayer()
    private static let spinKey = "spin"
    private static let pulseKey = "pulse"
    private let customSide: CGFloat?

    init(_ mark: AgentMark, side: CGFloat? = nil) {
        self.mark = mark
        self.customSide = side
        let sVal = side ?? Self.side
        super.init(frame: NSRect(x: 0, y: 0, width: sVal, height: sVal))
        wantsLayer = true
        layer?.masksToBounds = false
        pulseRing.opacity = 0
        layer?.addSublayer(pulseRing)
        layer?.addSublayer(shape)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(motionChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        apply()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let side = customSide ?? Self.side
        return NSSize(width: side, height: side)
    }

    /// Whether the ring is turning now.
    var isSpinning: Bool { shape.animation(forKey: Self.spinKey) != nil }
    /// Whether the urgent beacon ring is pulsing now.
    var isPulsing: Bool { pulseRing.animation(forKey: Self.pulseKey) != nil }

    override func layout() {
        super.layout()
        apply()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSpin()
        updatePulse()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply()
    }

    @objc private func motionChanged() {
        updateSpin()
        updatePulse()
    }

    private func apply() {
        setAccessibilityLabel(mark.label)
        let side = min(bounds.width, bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        shape.position = CGPoint(x: bounds.midX, y: bounds.midY)
        pulseRing.bounds = shape.bounds
        pulseRing.position = shape.position
        let color = resolved(mark.color)
        if mark == .working {
            let width = min(s(1.5), max(1, side * 0.2))
            let path = CGMutablePath()
            path.addArc(center: CGPoint(x: side / 2, y: side / 2), radius: max(0, (side - width) / 2),
                        startAngle: 0, endAngle: .pi * 1.5, clockwise: false)
            shape.path = path
            shape.lineWidth = width
            shape.lineCap = .round
            shape.strokeColor = color
            shape.fillColor = nil
        } else {
            shape.path = CGPath(ellipseIn: shape.bounds, transform: nil)
            shape.lineWidth = 0
            shape.strokeColor = nil
            shape.fillColor = color
        }
        pulseRing.path = CGPath(ellipseIn: pulseRing.bounds, transform: nil)
        pulseRing.fillColor = nil
        pulseRing.strokeColor = color
        pulseRing.lineWidth = max(1.2, side * 0.18)
        CATransaction.commit()
        updateSpin()
        updatePulse()
    }

    private func resolved(_ color: NSColor) -> CGColor {
        var result = color.cgColor
        withAppearance { result = color.cgColor }
        return result
    }

    private func updateSpin() {
        let spins = mark == .working && window != nil && !Self.reducesMotion()
        guard spins != isSpinning else { return }
        guard spins else { return shape.removeAnimation(forKey: Self.spinKey) }
        // Clockwise, from where the clock says every ring is now.
        let phase = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.period) / Self.period
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = -2 * Double.pi * phase
        spin.toValue = -2 * Double.pi * (phase + 1)
        spin.duration = Self.period
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        shape.add(spin, forKey: Self.spinKey)
    }

    private func updatePulse() {
        let pulses = (mark == .needsYou || mark == .error) && window != nil && !Self.reducesMotion()
        guard pulses != isPulsing else { return }
        guard pulses else {
            pulseRing.removeAnimation(forKey: Self.pulseKey)
            pulseRing.opacity = 0
            return
        }
        let duration: CFTimeInterval = 1.5
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 2.15
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.85
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = duration
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        pulseRing.add(group, forKey: Self.pulseKey)
    }
}

/// A place's agents in one semantic chip, for workspace rows, collapsed machine headers and the pane header:
/// a spinning ring + count for working agents, `!` + count for Needs you / Error, and a check circle for Done.
final class AgentChip: NSView {
    enum Content: Equatable {
        case count(Int)
        case check
    }

    /// What the chip says: a check for Done, else the number of agents.
    static func content(_ value: AgentMarkCount) -> Content {
        value.mark == .done ? .check : .count(value.count)
    }

    /// "Needs you", or "Needs you: 3 agents".
    static func description(_ value: AgentMarkCount) -> String {
        value.count > 1 ? "\(value.mark.label): \(value.count) agents" : value.mark.label
    }

    static var height: CGFloat { s(15) }
    private static var glyphSide: CGFloat { s(7) }

    var value: AgentMarkCount {
        didSet { if value != oldValue { apply() } }
    }

    let label = NSTextField(labelWithString: "")
    let check = NSImageView()
    private let spinner = AgentMarkView(.working, side: AgentChip.glyphSide)
    private let bang = NSImageView()
    private let countStack = NSStackView()

    init(_ value: AgentMarkCount) {
        self.value = value
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.monospacedDigitSystemFont(ofSize: s(9.5), weight: .semibold)
        label.textColor = Theme.foreground
        label.alignment = .center
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: s(8), weight: .bold))
        check.contentTintColor = Theme.foreground

        bang.image = NSImage(systemSymbolName: "exclamationmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: s(7.5), weight: .bold))
        bang.contentTintColor = Theme.foreground
        bang.setContentHuggingPriority(.required, for: .horizontal)
        bang.setContentCompressionResistancePriority(.required, for: .horizontal)
        bang.setAccessibilityElement(false)
        spinner.setAccessibilityElement(false)

        countStack.orientation = .horizontal
        countStack.alignment = .centerY
        countStack.spacing = s(3)
        countStack.addArrangedSubview(spinner)
        countStack.addArrangedSubview(bang)
        countStack.addArrangedSubview(label)

        for view in [countStack, check] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.centerXAnchor.constraint(equalTo: centerXAnchor),
                view.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            spinner.widthAnchor.constraint(equalToConstant: Self.glyphSide),
            spinner.heightAnchor.constraint(equalToConstant: Self.glyphSide),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(motionChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        apply()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static let pulseKey = "urgentChipPulse"

    @objc private func motionChanged() { updateUrgentPulse() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateUrgentPulse()
    }

    override var isHidden: Bool {
        didSet { if isHidden != oldValue { updateUrgentPulse() } }
    }

    /// A circle for the check, a pill with leading indicator + digits for counts.
    override var intrinsicContentSize: NSSize {
        if check.isHidden == false {
            return NSSize(width: Self.height, height: Self.height)
        }
        let iconW: CGFloat = !spinner.isHidden ? Self.glyphSide : (!bang.isHidden ? bang.intrinsicContentSize.width : 0)
        let inner = label.intrinsicContentSize.width + (iconW > 0 ? iconW + s(3) : 0)
        return NSSize(width: max(Self.height, (inner + s(10)).rounded(.up)), height: Self.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    private func apply() {
        switch Self.content(value) {
        case .count(let count):
            label.stringValue = "\(count)"
            label.isHidden = false
            check.isHidden = true
            countStack.isHidden = false
            spinner.isHidden = value.mark != .working
            bang.isHidden = !(value.mark == .needsYou || value.mark == .error)
            bang.contentTintColor = value.mark.color
        case .check:
            label.isHidden = true
            check.isHidden = false
            countStack.isHidden = true
            spinner.isHidden = true
            bang.isHidden = true
        }
        layer?.cornerRadius = Self.height / 2
        applyTint()
        setAccessibilityLabel(Self.description(value))
        toolTip = Self.description(value)
        invalidateIntrinsicContentSize()
    }

    private func applyTint() {
        let urgent = value.mark == .needsYou || value.mark == .error
        withAppearance {
            layer?.backgroundColor = value.mark.tint.cgColor
            if urgent {
                layer?.borderWidth = 1
                layer?.borderColor = value.mark.color.withAlphaComponent(0.75).cgColor
                layer?.shadowColor = value.mark.color.cgColor
                layer?.shadowRadius = 4
                layer?.shadowOffset = .zero
                layer?.shadowOpacity = 0.45
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
                layer?.shadowOpacity = 0
            }
        }
        updateUrgentPulse()
    }

    private func updateUrgentPulse() {
        guard let layer else { return }
        let urgent = value.mark == .needsYou || value.mark == .error
        let shouldPulse = urgent && !isHidden && window != nil && !AgentMarkView.reducesMotion()
        layer.removeAnimation(forKey: Self.pulseKey)
        guard shouldPulse else { return }
        withAppearance {
            let border = CABasicAnimation(keyPath: "borderColor")
            border.fromValue = value.mark.color.withAlphaComponent(0.45).cgColor
            border.toValue = value.mark.color.withAlphaComponent(1.0).cgColor
            let glow = CABasicAnimation(keyPath: "shadowOpacity")
            glow.fromValue = 0.18
            glow.toValue = 0.72
            let group = CAAnimationGroup()
            group.animations = [border, glow]
            group.duration = 1.15
            group.autoreverses = true
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            group.isRemovedOnCompletion = false
            layer.add(group, forKey: Self.pulseKey)
        }
    }
}
