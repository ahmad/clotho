// ⌘P's commands, typed after ">" (phase 2), shared by the Mac and iOS: which commands there are, their
// titles and search words, which apply to the selected row, and which need a second pick in the tree
// (moving a tab: where to). Each app runs them its own way; an app leaves out what it doesn't have
// (`supported`), such as the Mac's sidebar on a phone.

public struct CommandListItem: Hashable, Sendable, Identifiable {
    public enum ID: String, CaseIterable, Sendable {
        case newTab, newWorkspace, closeTab, closeWorkspace, splitRight, splitDown
        case claudeHere, codexHere, resumeClaude
        case rename, moveTab, openBeside
        case files, settings, machines, toggleSidebar
        case appearanceSystem, appearanceLight, appearanceDark
        case machineOn, machineOff, reconnect
    }

    /// What the command needs picked before it runs.
    public enum Target: Hashable, Sendable {
        /// A workspace, picked in the same tree (moving a tab).
        case workspace
    }

    public var id: ID
    public var title: String
    /// More words it's found by ("terminal" finds New Tab).
    public var keywords: [String]
    public var target: Target?

    public init(id: ID, title: String, keywords: [String] = [], target: Target? = nil) {
        self.id = id
        self.title = title
        self.keywords = keywords
        self.target = target
    }

    /// Everything the matcher sees: title and keywords.
    public var searchText: String { ([title] + keywords).joined(separator: " ") }
}

/// What a command list is built for: the selected row (its machine, workspace, tab) and the machine's state.
public struct CommandContext: Sendable, Equatable {
    public var machine: String?
    public var machineName: String?
    /// The selected row's workspace (a tab's or an agent's, or the workspace itself).
    public var workspace: WorkspaceID?
    public var workspaceName: String?
    /// A tab row (or an agent's tab).
    public var tab: TabID?
    public var tabName: String?
    public var connected: Bool
    /// Switched on in Clotho (the user's machine list); this Mac always is.
    public var enabled: Bool
    public var isLocal: Bool
    /// The machine stopped retrying (Reconnect).
    public var unreachable: Bool
    /// The daemon can move panes (feature `pane.move`), and the tab is on the focused pane's machine
    /// and isn't the focused tab: Open Beside.
    public var canOpenBeside: Bool

    public init(machine: String? = nil, machineName: String? = nil, workspace: WorkspaceID? = nil, workspaceName: String? = nil,
                tab: TabID? = nil, tabName: String? = nil, connected: Bool = true, enabled: Bool = true, isLocal: Bool = true,
                unreachable: Bool = false, canOpenBeside: Bool = false) {
        self.machine = machine
        self.machineName = machineName
        self.workspace = workspace
        self.workspaceName = workspaceName
        self.tab = tab
        self.tabName = tabName
        self.connected = connected
        self.enabled = enabled
        self.isLocal = isLocal
        self.unreachable = unreachable
        self.canOpenBeside = canOpenBeside
    }
}

public enum CommandList {
    /// The commands that apply to `context`, in a stable order, among the ones the app has. Titles name
    /// the place ("New Tab in api", "Close Tab “zsh”").
    public static func items(for context: CommandContext, supported: Set<CommandListItem.ID> = Set(CommandListItem.ID.allCases)) -> [CommandListItem] {
        var items: [CommandListItem] = []
        func add(_ id: CommandListItem.ID, _ title: String, _ keywords: [String], target: CommandListItem.Target? = nil) {
            guard supported.contains(id) else { return }
            items.append(CommandListItem(id: id, title: title, keywords: keywords, target: target))
        }
        let place = context.workspaceName.map { " in \($0)" } ?? ""
        let live = context.connected && context.enabled

        if live, context.machine != nil {
            add(.newTab, "New Tab" + place, ["terminal", "shell", "open"])
            add(.newWorkspace, "New Workspace" + (context.machineName.map { " on \($0)" } ?? ""), ["create", "project"])
        }
        if live, context.tab != nil {
            add(.splitRight, "Split Right", ["pane", "vertical", "side"])
            add(.splitDown, "Split Down", ["pane", "horizontal", "below"])
        }
        if live, context.workspace != nil {
            add(.claudeHere, "Claude Here", ["agent", "claude code", "ai"])
            add(.codexHere, "Codex Here", ["agent", "openai", "ai"])
            add(.resumeClaude, "Resume Last Claude in This Folder", ["agent", "continue", "claude code", "session"])
        }
        if live, let name = context.tabName, context.tab != nil {
            add(.rename, "Rename Tab “\(name)”", ["title", "name"])
            add(.moveTab, "Move Tab “\(name)” to…", ["workspace", "send"], target: .workspace)
            if context.canOpenBeside { add(.openBeside, "Open “\(name)” Beside This Pane", ["split", "join", "side by side"]) }
            add(.closeTab, "Close Tab “\(name)”", ["quit", "kill", "remove"])
        } else if live, let name = context.workspaceName, context.workspace != nil {
            add(.rename, "Rename Workspace “\(name)”", ["title", "name"])
            add(.closeWorkspace, "Close Workspace “\(name)”", ["quit", "kill", "remove"])
        }

        add(.files, "Open Files", ["browser", "transfer", "upload", "download", "finder"])
        add(.settings, "Open Settings", ["preferences", "options"])
        add(.machines, "Open Machines", ["hosts", "ssh", "servers", "settings"])
        add(.toggleSidebar, "Toggle Sidebar", ["hide", "show", "panel"])
        add(.appearanceSystem, "Appearance: Match System", ["theme", "auto", "mode"])
        add(.appearanceLight, "Appearance: Light", ["theme", "day", "mode"])
        add(.appearanceDark, "Appearance: Dark", ["theme", "night", "mode"])

        if let name = context.machineName, !context.isLocal {
            if context.enabled {
                add(.machineOff, "Turn \(name) Off", ["disable", "disconnect", "machine"])
                if !context.connected || context.unreachable { add(.reconnect, "Reconnect to \(name)", ["connect", "retry", "ssh"]) }
            } else {
                add(.machineOn, "Turn \(name) On", ["enable", "connect", "machine"])
            }
        }
        return items
    }

    /// The commands matching `query` (what follows ">"): every word typed must start a word of the title
    /// or the keywords ("cla" finds Claude Here, "new tab" New Tab, "ren" Rename…), case and accents
    /// aside; scattered letters don't count. Commands whose words all start title words come first, then
    /// by how many matched only in keywords; the list's own order breaks ties. Empty: all of them, in
    /// order.
    public static func matching(_ items: [CommandListItem], query: String) -> [CommandListItem] {
        matching(items, query: query, title: { $0.title }, keywords: { $0.keywords })
    }

    /// The same match and order for any rows with a title and keywords, so an app can rank a command of
    /// its own among the shared ones.
    public static func matching<T>(_ items: [T], query: String, title: (T) -> String, keywords: (T) -> [String]) -> [T] {
        let needles = words(query)
        guard !needles.isEmpty else { return items }
        let ranked: [(item: T, keywordOnly: Int, order: Int)] = items.enumerated().compactMap { order, item in
            let titleWords = words(title(item)), keywordWords = keywords(item).flatMap(words)
            var keywordOnly = 0
            for needle in needles {
                if titleWords.contains(where: { $0.hasPrefix(needle) }) { continue }
                guard keywordWords.contains(where: { $0.hasPrefix(needle) }) else { return nil }
                keywordOnly += 1
            }
            return (item, keywordOnly, order)
        }
        return ranked.sorted { ($0.keywordOnly, $0.order) < ($1.keywordOnly, $1.order) }.map(\.item)
    }

    /// Lowercased words without accents, split at anything that isn't a letter or digit ("Tab “zsh”"
    /// gives "tab", "zsh").
    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    /// Text after the command prefix (">"), or nil when the query isn't a command.
    public static func commandQuery(_ text: String) -> String? {
        let trimmed = text.drop { $0 == " " }
        guard trimmed.first == ">" else { return nil }
        return String(trimmed.dropFirst())
    }

    // MARK: Phase 2 Extended Palette Commands (All 9 AgentKinds + Triage + Inspector)

    /// Launch specification for each of Clotho's 8 built-in coding agents.
    public struct AgentLaunch: Equatable, Hashable, Sendable, Identifiable {
        public var id: String { kind }
        public var kind: String
        public var title: String
        public var command: String
        public var keywords: [String]
        public var symbolName: String

        public init(kind: String, title: String, command: String, keywords: [String], symbolName: String) {
            self.kind = kind
            self.title = title
            self.command = command
            self.keywords = keywords
            self.symbolName = symbolName
        }
    }

    /// All 9 built-in coding agents supported by Clotho, ready for command palettes on Mac and iOS.
    public static let allAgentLaunches: [AgentLaunch] = [
        AgentLaunch(kind: "claude", title: "Claude Here", command: "claude",
                    keywords: ["agent", "claude code", "anthropic", "ai"], symbolName: AgentKind.of("claude").symbolName),
        AgentLaunch(kind: "codex", title: "Codex Here", command: "codex",
                    keywords: ["agent", "openai", "ai"], symbolName: AgentKind.of("codex").symbolName),
        AgentLaunch(kind: "antigravity", title: "Antigravity Here", command: "agy",
                    keywords: ["agent", "agy", "google", "ai"], symbolName: AgentKind.of("antigravity").symbolName),
        AgentLaunch(kind: "opencode", title: "OpenCode Here", command: "opencode",
                    keywords: ["agent", "open code", "ai"], symbolName: AgentKind.of("opencode").symbolName),
        AgentLaunch(kind: "gemini", title: "Gemini Here", command: "gemini",
                    keywords: ["agent", "gemini cli", "google", "ai"], symbolName: AgentKind.of("gemini").symbolName),
        AgentLaunch(kind: "copilot", title: "Copilot Here", command: "copilot",
                    keywords: ["agent", "github copilot", "ai"], symbolName: AgentKind.of("copilot").symbolName),
        AgentLaunch(kind: "aider", title: "Aider Here", command: "aider",
                    keywords: ["agent", "ai", "pair"], symbolName: AgentKind.of("aider").symbolName),
        AgentLaunch(kind: "amp", title: "Amp Here", command: "amp",
                    keywords: ["agent", "sourcegraph", "ai"], symbolName: AgentKind.of("amp").symbolName),
        AgentLaunch(kind: "cursor", title: "Cursor Agent Here", command: "cursor-agent",
                    keywords: ["agent", "cursor", "ai"], symbolName: AgentKind.of("cursor").symbolName),
    ]

    /// Extended Phase 2 palette actions (additive alongside `CommandListItem.ID` so older iOS switches stay compatible).
    public enum PaletteAction: Hashable, Sendable {
        case legacy(CommandListItem.ID)
        case launchAgent(kind: String, command: String)
        case inspectorChanges
        case inspectorFiles
        case inspectorActivity
        case resolveAgent
        case toggleMuteAgent
        case snooze15m
        case toggleZenMode
        case toggleOverview
        case newWorktreeTab
        case clearPane
        case turnReview
    }

    public struct PaletteItem: Hashable, Sendable, Identifiable {
        public var id: String
        public var action: PaletteAction
        public var title: String
        public var keywords: [String]
        public var symbolName: String
        public var target: CommandListItem.Target?

        public init(id: String, action: PaletteAction, title: String, keywords: [String] = [],
                    symbolName: String = "command", target: CommandListItem.Target? = nil) {
            self.id = id
            self.action = action
            self.title = title
            self.keywords = keywords
            self.symbolName = symbolName
            self.target = target
        }
    }

    /// Context for building Phase 2 extended palette commands (extends `CommandContext`).
    public struct PaletteContext: Equatable, Sendable {
        public var base: CommandContext
        public var hasAttention: Bool
        public var hasAgent: Bool
        public var isMuted: Bool
        public var canWorktree: Bool
        public var canInspectChanges: Bool
        public var canInspectActivity: Bool
        public var canTurnReview: Bool
        public var isZenMode: Bool

        public init(base: CommandContext, hasAttention: Bool = false, hasAgent: Bool = false,
                    isMuted: Bool = false, canWorktree: Bool = false, canInspectChanges: Bool = false,
                    canInspectActivity: Bool = false, canTurnReview: Bool = false, isZenMode: Bool = false) {
            self.base = base
            self.hasAttention = hasAttention
            self.hasAgent = hasAgent
            self.isMuted = isMuted
            self.canWorktree = canWorktree
            self.canInspectChanges = canInspectChanges
            self.canInspectActivity = canInspectActivity
            self.canTurnReview = canTurnReview
            self.isZenMode = isZenMode
        }
    }

    /// Returns the full Phase 2 command palette list: all legacy commands, all 8 `AgentKind`s,
    /// Inspector views, Resolve, Mute, Snooze 15m, Zen Mode, Overview, New Worktree Tab, Turn Review, and Clear.
    public static func paletteItems(for context: PaletteContext,
                                    supportedLegacy: Set<CommandListItem.ID> = Set(CommandListItem.ID.allCases)) -> [PaletteItem] {
        var out: [PaletteItem] = []
        let base = context.base
        let live = base.connected && base.enabled

        // Legacy items (excluding claudeHere/codexHere which we replace with the unified 9-agent list).
        let legacySupported = supportedLegacy.subtracting([.claudeHere, .codexHere])
        for item in items(for: base, supported: legacySupported) {
            out.append(PaletteItem(id: "legacy.\(item.id.rawValue)", action: .legacy(item.id),
                                   title: item.title, keywords: item.keywords,
                                   symbolName: defaultSymbol(for: item.id), target: item.target))
        }

        // All 9 coding agents
        if live, base.workspace != nil {
            for launch in allAgentLaunches {
                out.append(PaletteItem(id: "agent.\(launch.kind)",
                                       action: .launchAgent(kind: launch.kind, command: launch.command),
                                       title: launch.title, keywords: launch.keywords, symbolName: launch.symbolName))
            }
        }

        if live, context.canWorktree {
            out.append(PaletteItem(id: "worktree.new", action: .newWorktreeTab,
                                   title: "New Worktree Tab", keywords: ["git", "branch", "worktree", "tab"],
                                   symbolName: "arrow.triangle.branch"))
        }

        // Agent triage actions
        if live, context.hasAttention {
            out.append(PaletteItem(id: "agent.resolve", action: .resolveAgent,
                                   title: "Resolve Agent", keywords: ["ack", "dismiss", "done", "clear", "agent"],
                                   symbolName: "checkmark.circle"))
        }
        if live, context.hasAgent {
            out.append(PaletteItem(id: "agent.mute", action: .toggleMuteAgent,
                                   title: context.isMuted ? "Unmute Agent" : "Mute Agent",
                                   keywords: ["silence", "quiet", "notifications", "agent"],
                                   symbolName: context.isMuted ? "bell" : "bell.slash"))
            out.append(PaletteItem(id: "agent.snooze15", action: .snooze15m,
                                   title: "Snooze Notifications 15m",
                                   keywords: ["pause", "quiet", "mute", "snooze", "alerts"],
                                   symbolName: "moon.zzz"))
        }

        // Inspector views & drawers
        if context.canInspectChanges {
            out.append(PaletteItem(id: "inspector.changes", action: .inspectorChanges,
                                   title: "Show Inspector: Changes", keywords: ["git", "diff", "inspector", "changes"],
                                   symbolName: "doc.text.magnifyingglass"))
        }
        out.append(PaletteItem(id: "inspector.files", action: .inspectorFiles,
                               title: "Show Inspector: Files", keywords: ["files", "tree", "inspector", "sidebar"],
                               symbolName: "folder"))
        if context.canInspectActivity {
            out.append(PaletteItem(id: "inspector.activity", action: .inspectorActivity,
                                   title: "Show Inspector: Activity", keywords: ["turns", "history", "activity", "inspector"],
                                   symbolName: "clock.arrow.circlepath"))
        }
        if context.canTurnReview {
            out.append(PaletteItem(id: "turn.review", action: .turnReview,
                                   title: "Turn Review Drawer", keywords: ["summary", "diff", "review", "turn", "briefing"],
                                   symbolName: "text.bubble"))
        }

        // Workspace & pane controls
        out.append(PaletteItem(id: "view.overview", action: .toggleOverview,
                               title: "Toggle Overview", keywords: ["agents", "grid", "mission", "control", "overview"],
                               symbolName: "square.grid.2x2"))
        out.append(PaletteItem(id: "view.zen", action: .toggleZenMode,
                               title: context.isZenMode ? "Exit Zen Mode" : "Enter Zen Mode",
                               keywords: ["focus", "maximize", "distraction", "zen"],
                               symbolName: "arrow.up.left.and.arrow.down.right"))
        if live, base.tab != nil {
            out.append(PaletteItem(id: "pane.clear", action: .clearPane,
                                   title: "Clear Terminal", keywords: ["scrollback", "cls", "clear", "pane"],
                                   symbolName: "eraser"))
        }

        return out
    }

    public static func defaultSymbol(for id: CommandListItem.ID) -> String {
        switch id {
        case .newTab: return "plus.rectangle"
        case .newWorkspace: return "plus.rectangle.on.rectangle"
        case .closeTab, .closeWorkspace: return "xmark.rectangle"
        case .splitRight: return "rectangle.split.2x1"
        case .splitDown: return "rectangle.split.1x2"
        case .claudeHere, .codexHere: return "sparkles"
        case .resumeClaude: return "arrow.uturn.backward"
        case .rename: return "pencil"
        case .moveTab: return "arrow.right.square"
        case .openBeside: return "rectangle.righthalf.inset.filled"
        case .files: return "folder"
        case .settings: return "gearshape"
        case .machines: return "server.rack"
        case .toggleSidebar: return "sidebar.left"
        case .appearanceSystem, .appearanceLight, .appearanceDark: return "circle.lefthalf.filled"
        case .machineOn, .machineOff: return "power"
        case .reconnect: return "arrow.clockwise"
        }
    }
}
