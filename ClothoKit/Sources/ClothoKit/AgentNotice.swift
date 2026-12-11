import Foundation

/// The text of a notification about an agent: one renderer for the Mac's notifications, the iOS app's
/// banners and the iOS push extension.
///
///     title     Platform · Claude finished
///     subtitle  devbox · api-server · 4m
///     body      Allow Bash: npm test?   (or the start of the agent's last message)
///
/// The workspace is the pane's, from the client's model (the push record's `w`), and the project is the
/// last part of the pane's cwd (`pj`). The time is the turn's length, once it ended. With no workspace
/// (older daemons, a pane the model doesn't place) the machine moves into the title, as before:
/// "Claude finished on devbox", and the subtitle keeps the rest.
public struct AgentNotice: Equatable, Sendable {
    public var title: String
    public var subtitle: String
    public var body: String

    /// The longest body, in characters; longer results are cut at a word with an ellipsis.
    public static let bodyLimit = 240

    /// From plain fields, as a push record carries them (`k`, `s`, `w`, `pj`, `d`, `msg`, `tool`, `cmd`, `sm`).
    /// `state` is the raw state name; `result` is the agent's message (for done, its last reply), in
    /// Markdown. `summary` is the daemon's one-line summary of it. `fallback` is the body when there is
    /// neither (the prompt, a tab title).
    ///
    /// The body: for a permission ask, "Allow Bash: npm test?" whole, then the summary in the room left.
    /// Otherwise the summary, else the message as plain text (`PlainText`), else the fallback.
    ///
    /// `needsUser` is the agent's `needs_user` (a push record's `nu`): true reads "Claude needs you",
    /// false on a done turn "Claude is done", and nil (older daemons) words it by the state as before.
    ///
    /// With a `tab` (the tab's display name) the title is the place's, when `placeTitle` has one: "Needs
    /// you · Platform › cargo test". Without a tab the title is as above.
    ///
    /// `plainText` is for an agent with `source: "osc"` (clothod 0.1.33): its text is any program's
    /// output, plain by contract. Then `result`, `summary` and `fallback` go through `plainLine`, never
    /// through Markdown, the result is preferred to the summary, and nothing reads as a permission ask.
    public init(kind: String, state: String, machine: String, workspace: String?, project: String?, duration: TimeInterval?,
                result: String?, tool: String?, toolInput: String?, fallback: String? = nil, summary: String? = nil,
                needsUser: Bool? = nil, tab: String? = nil, plainText: Bool = false,
                gitChanges: String? = nil, includeAgentInSubtitle: Bool = false) {
        let rawState = state
        let state = AgentInfo.State(rawValue: state) ?? .unknown
        let shortName = AgentInfo.shortName(ofKind: kind)
        let what = "\(shortName) \(state.alertVerb(needsUser: needsUser))"
        let machine = machine.nonEmpty
        let agentPart = includeAgentInSubtitle ? shortName.nonEmpty : nil
        let gitPart = gitChanges?.nonEmpty
        if let workspace = workspace?.nonEmpty {
            title = "\(workspace) · \(what)"
            subtitle = [agentPart, machine, project?.nonEmpty, duration.flatMap(Self.duration), gitPart]
                .compactMap { $0 }.joined(separator: " · ")
        } else {
            title = machine.map { "\(what) on \($0)" } ?? what
            subtitle = [agentPart, project?.nonEmpty, duration.flatMap(Self.duration), gitPart]
                .compactMap { $0 }.joined(separator: " · ")
        }
        if let tab, let placed = Self.placeTitle(state: rawState, needsUser: needsUser, workspace: workspace, tab: tab) {
            title = placed
        }
        if plainText {
            let text = result.map(Self.plainLine)?.nonEmpty ?? summary.map(Self.plainLine)?.nonEmpty
                ?? fallback.map(Self.plainLine)?.nonEmpty ?? ""
            body = Self.clip(text, to: Self.bodyLimit)
            return
        }
        let summary = summary.map(PlainText.oneLine)?.nonEmpty
        if let ask = Self.permissionAsk(state: state, message: result, tool: tool, toolInput: toolInput) {
            let flat = Self.clip(ask, to: .max)
            let room = Self.bodyLimit - flat.count - 1
            body = flat + (summary.flatMap { room >= 8 ? " " + Self.clip($0, to: room) : nil } ?? "")
        } else {
            let text = summary ?? result.map(PlainText.oneLine)?.nonEmpty ?? fallback.map(PlainText.oneLine)?.nonEmpty ?? ""
            body = Self.clip(text, to: Self.bodyLimit)
        }
    }

    /// From a pane's agent. `cwd` is the pane's; its last part names the project. With no result the body
    /// is the turn's prompt. A pending permission request (the oldest) names the tool it asks about.
    /// `tab` is the tab's display name (see the other init).
    public init(info: AgentInfo, machine: String, workspace: String? = nil, cwd: String? = nil, tab: String? = nil,
                gitChanges: PaneGit.Changes? = nil, includeAgentInSubtitle: Bool = false) {
        self.init(kind: info.kind, state: info.state.rawValue, machine: machine, workspace: workspace,
                  project: cwd.flatMap(Self.project), duration: info.turnDuration, result: info.message,
                  tool: info.pendingRequests.first?.tool ?? info.tool,
                  toolInput: info.pendingRequests.first.map(\.summary) ?? info.toolInput, fallback: info.prompt,
                  summary: info.summary, needsUser: info.needsUser, tab: tab, plainText: info.isOscSourced,
                  gitChanges: ChangeCountText.compact(gitChanges), includeAgentInSubtitle: includeAgentInSubtitle)
    }

    /// A title that leads with what the notification asks and says where: "Needs you · Platform › cargo
    /// test" when the user has to act (`needsUser`, or a waiting or failed agent), "Done · Platform ›
    /// cargo test" for a turn that just finished; without a tab, "Needs you · Platform". Nil when there
    /// is no such title: `needsUser` isn't known (an older daemon), there is no workspace, or the state
    /// is neither. `state` is the raw state name.
    public static func placeTitle(state: String, needsUser: Bool?, workspace: String?, tab: String?) -> String? {
        guard let needsUser, let workspace, !workspace.isEmpty else { return nil }
        let lead: AgentStatusGroup
        if needsUser || state == "waiting" || state == "error" {
            lead = .needsYou
        } else if state == "done" {
            lead = .done
        } else {
            return nil
        }
        guard let tab, !tab.isEmpty else { return "\(lead.title) · \(workspace)" }
        return "\(lead.title) · \(workspace) › \(tab)"
    }

    /// What the agent came to. A permission wait (waiting, with a tool, and a message that mentions
    /// permission or is empty) reads "Allow Bash: npm test?" ("Allow Bash?" without input). The check
    /// matters because the tool is the turn's last one: a question ("Which database should I use?")
    /// must not read as "Allow Bash: ls?". Anything else, done turns included, is the message.
    /// The message comes back as plain text (`PlainText.oneLine`).
    public static func result(state: AgentInfo.State, message: String?, tool: String?, toolInput: String?) -> String? {
        permissionAsk(state: state, message: message, tool: tool, toolInput: toolInput) ?? message.map(PlainText.oneLine)?.nonEmpty
    }

    /// "Allow Bash: npm test?" for a permission wait, else nil. The command stays exactly as given
    /// (only its whitespace is collapsed): it's what the user is asked to allow.
    public static func permissionAsk(state: AgentInfo.State, message: String?, tool: String?, toolInput: String?) -> String? {
        let message = message?.nonEmpty
        guard state == .waiting, let tool = tool?.nonEmpty, message == nil || message!.lowercased().contains("permission") else { return nil }
        let input = toolInput.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }?.nonEmpty
        return "Allow \(tool)" + (input.map { ": \($0)" } ?? "") + "?"
    }

    /// The project a cwd is in: its last component ("/home/me/api-server/" is "api-server"); nil for
    /// the root and the home directory alone ("~").
    public static func project(_ cwd: String) -> String? {
        let parts = cwd.split(separator: "/", omittingEmptySubsequences: true)
        guard let last = parts.last, last != "~" else { return nil }
        return String(last)
    }

    /// "4m", "1h 5m", "12s"; nil under a second.
    public static func duration(_ seconds: TimeInterval) -> String? {
        let s = Int(seconds.rounded())
        switch s {
        case ..<1: return nil
        case ..<60: return "\(s)s"
        case ..<3600: return "\(s / 60)m"
        default:
            let minutes = (s % 3600) / 60
            return minutes == 0 ? "\(s / 3600)h" : "\(s / 3600)h \(minutes)m"
        }
    }

    /// Text that is plain by contract (an agent with `source: "osc"`), on one line: runs of whitespace
    /// become one space, control characters are dropped, and the ends are trimmed. Nothing else changes:
    /// no Markdown is read ("**bold**" stays as typed) and nothing becomes a link.
    public static func plainLine(_ text: String) -> String {
        var line = String.UnicodeScalarView()
        var gap = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                gap = true
            } else if scalar.properties.generalCategory != .control {
                if gap, !line.isEmpty { line.append(" ") }
                gap = false
                line.append(scalar)
            }
        }
        return String(line)
    }

    /// The text on one paragraph (runs of whitespace become one space), cut at a word to `limit` characters.
    public static func clip(_ text: String, to limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > limit else { return flat }
        let cut = flat.prefix(limit - 1)
        let atWord = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return atWord.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }
}

extension AgentInfo {
    /// "Claude", "Codex": the agent's short name, for notification titles (`AgentKind`).
    public var shortKindName: String { Self.shortName(ofKind: kind) }

    /// The kind's short name from the `AgentKind` table. "other" and "" read "Agent"; a kind the table
    /// doesn't know reads as its own text, made safe and not capitalised.
    public static func shortName(ofKind kind: String) -> String { AgentKind.of(kind).shortName }

    /// "Claude Code", "GitHub Copilot CLI": the kind's full name.
    public var kindName: String { AgentKind.of(kind).name }

    /// The kind's SF Symbol; the generic one for a kind the table doesn't know.
    public var kindSymbolName: String { AgentKind.of(kind).symbolName }

    /// A program in the pane sent a terminal notification or status sequence (`source: "osc"`, clothod
    /// 0.1.33, feature `agent.osc`). Its text is that program's output: plain, never Markdown.
    public var isOscSourced: Bool { source == "osc" }

    /// Inferred from the pane's processes and output (`source: "detected"`, or no source at all).
    public var isDetected: Bool { source == nil || source == "detected" }

    /// Whether a reply typed in an app can go to it: a coding agent that reports through its hooks. A
    /// script's report or a program's notification has nobody to answer.
    public var acceptsReplies: Bool { isHookSourced && AgentKind.of(kind).isCodingAgent }

    /// What the agent came to (see `AgentNotice.result`): "Allow Bash: npm test?" for a permission wait,
    /// else its message. An osc agent's message stays plain text (`AgentNotice.plainLine`).
    public var result: String? {
        if isOscSourced { return message.map(AgentNotice.plainLine).flatMap { $0.isEmpty ? nil : $0 } }
        return AgentNotice.result(state: state, message: message, tool: tool, toolInput: toolInput)
    }

    /// Whether a notification about this agent plays its sound: not for a plain Done (done, with
    /// `needsUser` false). Anything that needs the user keeps it, and so does everything from an older
    /// daemon (`needsUser` nil).
    public var playsSound: Bool { !(state == .done && needsUser == false) }

    /// What the agent is at, on one line, for rows and subtitles: a permission ask ("Allow Bash: npm
    /// test?") exactly, else the daemon's summary, else the message as plain text. Nil when there's none.
    ///
    /// An osc agent's is its message, else its summary, through `AgentNotice.plainLine` only. The
    /// message goes first: clothod 0.1.33 strips Markdown from an osc summary, which the text isn't.
    public var headline: String? {
        if isOscSourced {
            return message.map(AgentNotice.plainLine).flatMap { $0.isEmpty ? nil : $0 }
                ?? summary.map(AgentNotice.plainLine).flatMap { $0.isEmpty ? nil : $0 }
        }
        return AgentNotice.permissionAsk(state: state, message: message, tool: tool, toolInput: toolInput)
            ?? summary.map(PlainText.oneLine).flatMap { $0.isEmpty ? nil : $0 }
            ?? message.map(PlainText.oneLine).flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension AgentInfo.State {
    /// The verb with the daemon's `needs_user`: "needs you" when the user has to act (whatever the
    /// state), "is done" for a turn that only finished, and `noticeVerb` when it isn't known.
    public func alertVerb(needsUser: Bool?) -> String {
        switch (needsUser, self) {
        case (true?, _): return "needs you"
        case (false?, .done): return "is done"
        default: return noticeVerb
        }
    }

    /// What a notification says happened: "finished", "is waiting", "hit an error".
    public var noticeVerb: String {
        switch self {
        case .waiting: return "is waiting"
        case .done: return "finished"
        case .error: return "hit an error"
        case .running: return "is working"
        case .starting: return "is starting"
        case .unknown: return "changed"
        }
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
