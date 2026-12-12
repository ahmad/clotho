import AppKit
import ClothoKit

// "Agent Status…": clothod's hooks for the coding agents on a machine (Claude Code, Codex, Antigravity,
// GitHub Copilot CLI, and whatever a later clothod lists), so they report exactly when they're waiting,
// done or failing instead of being detected from the terminal. Each agent has its own Install, Update and
// Remove (AgentHooksList.swift). Nothing is installed, updated or removed until the user has seen what it
// does (`clothod hooks print <agent>`) and confirmed, one agent at a time.
//
// The status comes from the `hooks.status` RPC on a daemon with the `hooks` feature (only it says
// `conflict` and `invalid`), else from `clothod hooks status`. `hooks print` and the confirmed install and
// uninstall always go through the CLI. Gemini CLI's hooks are retired (Antigravity replaced it): an older
// clothod's `gemini` line shows only while its hooks are still there, and then only with Remove.

/// One agent's hook status (`hooks.status`, or a line of `clothod hooks status`): whether its hooks are there.
struct HookLine: Equatable {
    /// `conflict`: the agent's file already has a hook named "clotho" that isn't Clotho's. `invalid`: the
    /// file can't be read as what it should be. Neither can be installed over, and neither is installed.
    enum State: Equatable { case installed, outdated, notInstalled, conflict, invalid }
    /// The agent's name as clothod printed it. Always a valid kind name (`AgentKind.isValidName`), so it
    /// can be handed back to `clothod hooks print|install|uninstall` as one word.
    var agent: String
    var state: State
    /// clothod's hook is called by another program's (Codex's `notify` chained by Computer Use): it runs.
    var chained = false
    /// The file the hooks live in, as the RPC gave it; nil from the CLI.
    var file: String?
    /// The daemon's own words for a conflict or an invalid file; nil from the CLI.
    var error: String?

    /// Clotho's hooks are in the agent's settings, current or from an older clothod.
    var isThere: Bool { state == .installed || state == .outdated }

    /// Where each known agent keeps its hooks, as the user would type it.
    static let displayFiles = [
        "claude": "~/.claude/settings.json",
        "codex": "~/.codex/config.toml",
        "antigravity": "~/.gemini/config/hooks.json",
        "copilot": "~/.copilot/hooks/clotho.json",
    ]

    /// The file to name in a caption: the kind's known path, else the RPC's.
    var displayFile: String {
        if let known = Self.displayFiles[agent] { return known }
        if let file, case let text = Self.oneLine(file), !text.isEmpty { return text }
        return "its settings file"
    }

    /// A path from the daemon, safe to show on one line (no control or format characters).
    private static func oneLine(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse: return false
            default: return true
            }
        })).trimmingCharacters(in: .whitespaces)
    }

    /// "Installed", "Installed (chained)", "Update available", "Not installed", or why it can't be installed.
    var caption: String {
        switch state {
        case .installed: return chained ? "Installed (chained)" : "Installed"
        case .outdated: return "Update available"
        case .notInstalled: return "Not installed"
        case .conflict: return "Can\u{2019}t install: another hook named \u{201C}clotho\u{201D} is already in \(displayFile)"
        case .invalid: return "Can\u{2019}t install: \(displayFile) isn\u{2019}t valid \(displayFile.hasSuffix(".toml") ? "TOML" : "JSON")"
        }
    }
}

extension HookLine {
    /// One agent of `hooks.status`. Nil unless the name is a valid kind name: it later goes to a command
    /// line. A status this app doesn't know (a later clothod's) reads by its `installed` and `up_to_date`.
    init?(_ status: AgentHookStatus) {
        guard AgentKind.isValidName(status.agent) else { return nil }
        let state: State
        switch status.status {
        case .installed: state = .installed
        case .outdated: state = .outdated
        case .notInstalled: state = .notInstalled
        case .conflict: state = .conflict
        case .invalid: state = .invalid
        case .unknown: state = status.installed ? (status.upToDate ? .installed : .outdated) : .notInstalled
        }
        self.init(agent: status.agent, state: state, chained: status.chained,
                  file: status.file.isEmpty ? nil : status.file, error: status.error)
    }
}

/// What the app knows of the machines' agent hooks.
@MainActor
final class AgentHooksState {
    /// `hooks status` per machine, in clothod's order. No entry: not asked yet, or it couldn't say.
    var lines: [MachineKey: [HookLine]] = [:]
    /// Machines whose clothod couldn't say (it is too old, or the command failed): nothing to press there.
    var unanswered: Set<MachineKey> = []
    /// The agents a command is running for, as "machine/agent": their buttons are off meanwhile.
    var busy: Set<String> = []
    /// Tests put their own clothod here: every `clothod` command of the app goes through it instead.
    var runner: ((MachineKey, [String]) async throws -> RemoteCommandResult)?

    /// Posted (object: the machine's key) when a machine's lines or busy agents change.
    static let changed = Notification.Name("ClothoAgentHooksChanged")
    func announce(_ key: MachineKey) { NotificationCenter.default.post(name: Self.changed, object: key) }
}

extension AppDelegate {
    /// `hooks status` per machine: agent → installed (an outdated one isn't).
    var hookStatus: [MachineKey: [String: Bool]] {
        agentHooks.lines.mapValues { lines in
            Dictionary(lines.map { ($0.agent, $0.state == .installed) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// Runs `clothod <arguments>` on a machine, off the main thread.
    func runClothod(on key: MachineKey, _ arguments: [String]) async throws -> RemoteCommandResult {
        if let runner = agentHooks.runner { return try await runner(key, arguments) }
        if key == Self.localKey {
            guard let daemon = localDaemon else { throw RemoteInstaller.Failure(message: "This Mac's shells don't run on clothod.") }
            return try await Task.detached {
                let result = try daemon.runClothod(arguments)
                return RemoteCommandResult(status: result.status, stdout: result.stdout, stderr: result.stderr)
            }.value
        }
        guard let installer = remoteInstallers[key] else {
            throw RemoteInstaller.Failure(message: "Connect to the machine first.")
        }
        return try await Task.detached { try installer.runClothod(arguments) }.value
    }

    /// Runs a read-only shell command on a machine (here, or over ssh), for showing the user what's there.
    func runShell(on key: MachineKey, _ command: String) async throws -> RemoteCommandResult {
        if key == Self.localKey {
            return try await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", command]
                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                try process.run()
                let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
                process.waitUntilExit()
                return RemoteCommandResult(status: process.terminationStatus, stdout: String(decoding: data, as: UTF8.self), stderr: "")
            }.value
        }
        guard let installer = remoteInstallers[key] else { throw RemoteInstaller.Failure(message: "Connect to the machine first.") }
        let runner = installer.runner
        return try await Task.detached { try runner.run(command, input: nil) }.value
    }

    /// The hooks (or notify command) already there for one agent that aren't Clotho's, which installing
    /// keeps. Read-only. Antigravity's file holds named entries, of which Clotho sets only `clotho`;
    /// Copilot's file is Clotho's own, and for any other agent nothing is known.
    func existingAgentHooks(_ agent: String, on key: MachineKey) async -> [String] {
        // A test's clothod: the user's own files are none of its business.
        guard agentHooks.runner == nil else { return [] }
        var kept: [String] = []
        let name = AgentKind.of(agent).name
        switch agent {
        case "claude":
            if let result = try? await runShell(on: key, "cat ~/.claude/settings.json 2>/dev/null"),
               let json = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
               let hooks = json["hooks"] as? [String: Any] {
                for (event, groups) in hooks.sorted(by: { $0.key < $1.key }) {
                    for group in groups as? [[String: Any]] ?? [] {
                        for hook in group["hooks"] as? [[String: Any]] ?? [] {
                            guard let command = hook["command"] as? String, !command.contains("clotho-agent-status") else { continue }
                            kept.append("\(name) \(event): \(command.count > 90 ? command.prefix(90) + "…" : command)")
                        }
                    }
                }
            }
        case "antigravity":
            if let result = try? await runShell(on: key, "cat ~/.gemini/config/hooks.json 2>/dev/null"),
               let json = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any] {
                kept += Self.keptAntigravityEntries(json).map { "\(name) hook: \($0)" }
            }
        case "codex":
            if let result = try? await runShell(on: key, "grep -E '^[[:space:]]*notify[[:space:]]*=' ~/.codex/config.toml 2>/dev/null"),
               let line = result.stdout.split(separator: "\n").first.map(String.init), !line.contains("clotho-notify") {
                kept.append("Codex notify: \(line.trimmingCharacters(in: .whitespaces)) (still runs, after Clotho's)")
            }
        default:
            break
        }
        return kept
    }

    /// The other top-level entries of Antigravity's hooks file, which installing leaves alone: every key
    /// but `clotho`, sorted, each safe to show on one line.
    nonisolated static func keptAntigravityEntries(_ json: [String: Any]) -> [String] {
        json.keys.filter { $0 != "clotho" }.sorted().map { AgentKind.safeText($0) }
    }

    /// Whether agent status is set up on the machine: at least one agent's hooks are installed there, or a
    /// coding agent there has already reported through its hooks (a script's `clothod report` doesn't count).
    func hasHookSourcedAgents(_ key: MachineKey) -> Bool {
        if agentHooks.lines[key]?.contains(where: \.isThere) == true { return true }
        return hookSourcedMachines.contains(key)
            || connections[key]?.store.state.panes.contains { $0.agent.map(Self.showsHooksAreSetUp) == true } == true
    }

    /// Asks the machine's clothod which agents have hooks: the `hooks.status` RPC on a daemon with the
    /// `hooks` feature (it alone says `conflict` and `invalid`), else, or when the RPC fails or names
    /// nobody, `clothod hooks status` ("claude: installed" lines). Read-only.
    func refreshHookStatus(_ key: MachineKey) {
        // Asked again: "couldn't say" was the last try's answer, not this one's.
        if agentHooks.unanswered.remove(key) != nil { agentHooks.announce(key) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var answer: [HookLine] = []
            if let store = connections[key]?.store, store.features.contains(.hooks) {
                // Another client's install or removal (a `hooks` event) shows here too.
                if store.onHooks == nil { store.onHooks = { [weak self] _ in self?.refreshHookStatus(key) } }
                if let statuses = try? await store.loadHooks() { answer = Self.hookLines(statuses) }
            }
            if answer.isEmpty, let result = try? await runClothod(on: key, ["hooks", "status"]), result.status == 0 {
                answer = Self.parseHookLines(result.stdout)
            }
            // An answer with no line the app can list (exit 0, nothing it knows) says as little as a
            // failed call.
            guard case let lines = Self.listedHookLines(answer), !lines.isEmpty else {
                // Said in the list, which otherwise would go on "Checking…" for good.
                if agentHooks.lines[key]?.isEmpty != false, agentHooks.unanswered.insert(key).inserted { agentHooks.announce(key) }
                return
            }
            guard agentHooks.lines[key] != lines || agentHooks.unanswered.contains(key) else { return }
            agentHooks.unanswered.remove(key)
            agentHooks.lines[key] = lines
            agentHooks.announce(key)
            onboarding?.refreshHooks()
        }
    }

    /// `hooks.status` agents as lines, in the daemon's order, each agent once; a name that isn't a kind's
    /// is dropped.
    nonisolated static func hookLines(_ statuses: [AgentHookStatus]) -> [HookLine] {
        var lines: [HookLine] = []
        for status in statuses {
            guard let line = HookLine(status), !lines.contains(where: { $0.agent == line.agent }) else { continue }
            lines.append(line)
        }
        return lines
    }

    /// The lines the app keeps, from either source. A retired agent (Gemini CLI, which an older clothod
    /// still lists) stays only while its hooks are there, to be removed; it can't be installed any more.
    nonisolated static func listedHookLines(_ lines: [HookLine]) -> [HookLine] {
        lines.filter { !AgentKind.retiredHookable.contains($0.agent) || $0.isThere }
    }

    /// `hooks status` output, in its order: one line per agent, "<name>: installed", "outdated" or "not
    /// installed", with an optional qualifier after ("installed (chained)", clothod 0.1.17+: clotho's
    /// Codex hook called by another `notify` program, and it still runs). "outdated" (0.1.11+) is an older
    /// clothod's hooks, which `hooks install` replaces in place. Any agent a clothod names is kept (0.1.33
    /// has four; a later one may have more). A line that isn't `<valid name>: <status>` is dropped: the
    /// name later goes to a command line.
    nonisolated static func parseHookLines(_ output: String) -> [HookLine] {
        var lines: [HookLine] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, AgentKind.isValidName(parts[0]), !lines.contains(where: { $0.agent == parts[0] }) else { continue }
            let words = parts[1].split(separator: " ", maxSplits: 1).map(String.init)
            let state: HookLine.State
            switch words.first {
            case "installed": state = .installed
            case "outdated": state = .outdated
            case "not" where words.count == 2 && words[1].hasPrefix("installed"): state = .notInstalled
            default: continue
            }
            lines.append(HookLine(agent: parts[0], state: state, chained: words.count == 2 && words[1].contains("(chained)")))
        }
        return lines
    }

    /// The same as two lookups: whether each agent's hooks are installed, and which are outdated.
    nonisolated static func parseHookStatus(_ output: String) -> (installed: [String: Bool], outdated: Set<String>) {
        let lines = parseHookLines(output)
        return (Dictionary(lines.map { ($0.agent, $0.state == .installed) }, uniquingKeysWith: { first, _ in first }),
                Set(lines.filter { $0.state == .outdated }.map(\.agent)))
    }

    /// Whether an agent's hooks on the machine came from an older clothod, to update.
    func hooksNeedUpdate(_ key: MachineKey) -> Bool {
        agentHooks.lines[key]?.contains { $0.state == .outdated } == true
    }

    /// The machine menu's item, always there for a machine that can be asked: "Update Agent Status…" when
    /// any hook is outdated, "Set Up Agent Status…" while nothing is installed and no coding agent has
    /// reported through hooks, else "Agent Status…".
    nonisolated static func hooksMenuTitle(lines: [HookLine]?, seenHookAgent: Bool) -> String {
        if lines?.contains(where: { $0.state == .outdated }) == true { return "Update Agent Status…" }
        if lines?.contains(where: { $0.state == .installed }) == true || seenHookAgent { return "Agent Status…" }
        return "Set Up Agent Status…"
    }

    func hooksMenuTitle(_ key: MachineKey) -> String {
        Self.hooksMenuTitle(lines: agentHooks.lines[key], seenHookAgent: hasHookSourcedAgents(key))
    }

    /// The rows a machine's list shows: clothod's lines, or before it answered the agents every clothod
    /// since 0.1.33 knows (nil states: not known yet).
    func hookRows(_ key: MachineKey) -> [(agent: String, line: HookLine?)] {
        if let lines = agentHooks.lines[key], !lines.isEmpty { return lines.map { ($0.agent, $0) } }
        return AgentKind.hookable.map { ($0, nil) }
    }

    /// Opens the machine's agent status sheet: every agent with its own Install, Update and Remove.
    func setUpAgentHooks(on key: MachineKey, in parent: NSWindow? = nil) {
        let window: NSWindow = parent ?? self.window
        guard let session = connections[key], window.attachedSheet == nil else { return }
        refreshHookStatus(key)
        let sheet = AgentHooksSheet(app: self, key: key, machineName: session.title)
        log("hooks: agent status sheet for \(session.title)")
        window.beginSheet(sheet) { _ in }
    }

    /// What `clothod hooks install <agent>` is about to do, in words, above its own preview.
    nonisolated static func hooksPreviewLead(_ agent: String) -> String {
        switch agent {
        case "claude": return "Claude Code: adds these hooks (including PostToolUseFailure for repeated tool-error loop alerts) to ~/.claude/settings.json:"
        case "codex": return "Codex: sets `notify` in ~/.codex/config.toml:"
        case "antigravity": return "Antigravity: sets one entry named `clotho` in ~/.gemini/config/hooks.json; other hooks there stay:"
        case "copilot": return "GitHub Copilot CLI: writes ~/.copilot/hooks/clotho.json, a file of Clotho\u{2019}s own:"
        default: return "`clothod hooks install \(agent)` makes these changes:"
        }
    }

    /// The install confirmation's words. Antigravity is tracked without its hook too, so there the hook
    /// adds detail instead of replacing a guess.
    nonisolated static func hooksInstallText(agent: String, machine: String) -> String {
        let name = AgentKind.of(agent).name
        let runs = "Clotho runs `clothod hooks install \(agent)` on \(machine), which makes the changes below and keeps "
            + "a backup of any file it edits. Remove undoes it."
        if agent == "antigravity" {
            return "\(name) will also report its prompt, the tool it runs and the conversation to resume. "
                + "Without the hook Clotho still shows running, waiting and done. " + runs
        }
        return "\(name) will report when it starts, waits for you, finishes or fails"
            + (agent == "claude" ? " (including PostToolUseFailure for repeated tool-error loops)" : "")
            + ", instead of Clotho guessing from the terminal. " + runs
            + (agent == "copilot" ? "\n\n" + AgentHookRow.copilotNote : "")
    }

    /// The removal confirmation's words: what the agent's status is like afterwards.
    nonisolated static func hooksRemoveText(agent: String, machine: String) -> String {
        let name = AgentKind.of(agent).name
        let runs = "Clotho runs `clothod hooks uninstall \(agent)` on \(machine)"
        if agent == "antigravity" {
            return runs + ". Clotho still shows running, waiting and done for \(name), without the prompt, the tool or "
                + "the conversation to resume. Anything else in its hooks file stays."
        }
        if AgentKind.retiredHookable.contains(agent) {
            return runs + ", which removes the hooks an older clothod installed for \(name). They are retired and "
                + "can\u{2019}t be installed again. Anything else in its settings stays."
        }
        return runs + ". \(name) is then detected from the terminal again, which is less exact. Anything else in its settings stays."
    }

    /// Install (or Update, for outdated hooks) for one agent: asks clothod what would change, shows it,
    /// and runs `hooks install <agent>` only on the confirming click. Never for a retired agent, and
    /// never over a conflict or an invalid file.
    func installHooks(agent: String, on key: MachineKey, in window: NSWindow) {
        guard AgentKind.isValidName(agent), !AgentKind.retiredHookable.contains(agent),
              let session = connections[key], window.attachedSheet == nil,
              !agentHooks.busy.contains("\(key)/\(agent)") else { return }
        let line = agentHooks.lines[key]?.first { $0.agent == agent }
        guard line?.state != .conflict, line?.state != .invalid else { return }
        let machine = session.title
        let name = AgentKind.of(agent).name
        let updating = line?.state == .outdated
        setHooksBusy(agent, on: key, true)
        Task { @MainActor [self] in
            let preview: String
            do {
                let result = try await runClothod(on: key, ["hooks", "print", agent])
                guard result.status == 0 else {
                    setHooksBusy(agent, on: key, false)
                    return showHooksFailure(machine, "clothod on \(machine) can't set up \(name) yet.", detail: result.stderr, in: window)
                }
                preview = result.stdout
            } catch {
                setHooksBusy(agent, on: key, false)
                return showHooksFailure(machine, "Couldn't ask clothod on \(machine) what would change.", detail: error.localizedDescription, in: window)
            }
            let kept = await existingAgentHooks(agent, on: key)
            setHooksBusy(agent, on: key, false)
            guard window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = updating ? "Update the status hooks for \(name) on \(machine)?" : "Install status hooks for \(name) on \(machine)?"
            alert.informativeText = Self.hooksInstallText(agent: agent, machine: machine)
            alert.addButton(withTitle: updating ? "Update" : "Install")
            alert.addButton(withTitle: "Cancel")
            let keptText = kept.isEmpty ? "" : "Already set up on \(machine), and kept as they are:\n" + kept.map { "  • " + $0 }.joined(separator: "\n") + "\n\n"
            alert.accessoryView = Self.preview(keptText + Self.hooksPreviewLead(agent) + "\n\n" + preview)
            log("hooks: asking to \(updating ? "update" : "install") \(agent) on \(machine)")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return log("hooks: install of \(agent) cancelled on \(machine)") }
                self.runHooks("install", agent: agent, on: key, machine: machine, failure: "Installing the status hooks for \(name) on \(machine) didn't finish.", in: window)
            }
        }
    }

    /// Remove for one agent: asks, and runs `hooks uninstall <agent>` only on the confirming click.
    func removeHooks(agent: String, on key: MachineKey, in window: NSWindow) {
        guard AgentKind.isValidName(agent), let session = connections[key], window.attachedSheet == nil,
              !agentHooks.busy.contains("\(key)/\(agent)") else { return }
        let machine = session.title
        let name = AgentKind.of(agent).name
        let alert = NSAlert()
        alert.messageText = "Remove Clotho\u{2019}s status hooks for \(name) on \(machine)?"
        alert.informativeText = Self.hooksRemoveText(agent: agent, machine: machine)
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        log("hooks: asking to remove \(agent) on \(machine)")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return log("hooks: removal of \(agent) cancelled on \(machine)") }
            self.runHooks("uninstall", agent: agent, on: key, machine: machine, failure: "Removing the status hooks for \(name) on \(machine) didn't finish.", in: window)
        }
    }

    /// The confirmed command, for one agent; then the status again, and clothod's words if it failed.
    private func runHooks(_ verb: String, agent: String, on key: MachineKey, machine: String, failure: String, in window: NSWindow) {
        guard AgentKind.isValidName(agent), verb != "install" || !AgentKind.retiredHookable.contains(agent) else { return }
        setHooksBusy(agent, on: key, true)
        Task { @MainActor in
            var report = ""
            var failed = false
            do {
                let result = try await runClothod(on: key, ["hooks", verb, agent])
                failed = result.status != 0
                report = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            } catch {
                failed = true
                report = error.localizedDescription
            }
            log("hooks \(verb) \(agent) on \(machine): \(report)")
            setHooksBusy(agent, on: key, false)
            refreshHookStatus(key)
            if failed {
                showHooksFailure(machine, failure, detail: report, in: window, changedNothing: false)
            } else {
                if verb == "install" { hookSourcedMachines.insert(key) }
                sync()
            }
        }
    }

    private func setHooksBusy(_ agent: String, on key: MachineKey, _ busy: Bool) {
        if busy { agentHooks.busy.insert("\(key)/\(agent)") } else { agentHooks.busy.remove("\(key)/\(agent)") }
        agentHooks.announce(key)
    }

    private func showHooksFailure(_ name: String, _ message: String, detail: String, in window: NSWindow, changedNothing: Bool = true) {
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = changedNothing ? "Nothing was changed on \(name)." : "This is what clothod on \(name) said."
        if !detail.isEmpty { alert.accessoryView = Self.preview(detail) }
        alert.beginSheetModal(for: window)
    }

    /// A scrolling, selectable monospaced text box for command output.
    static func preview(_ text: String) -> NSView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 480, height: 220)
        scroll.borderType = .bezelBorder
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.isEditable = false
            view.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        }
        return scroll
    }
}
