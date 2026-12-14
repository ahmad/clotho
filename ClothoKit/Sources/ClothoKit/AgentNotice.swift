import Foundation

/// The text of a notification about an agent: one renderer for the Mac's notifications, the iOS app's
/// banners and the iOS push extension.
///
///     title     Platform › api-server   (or "Done · Platform › api-server" for plain Done)
///     subtitle  Claude · devbox · api-server · 4m
///     body      Run: npm test           (or the question + compact choices, plan review, or summary)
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

    /// From plain fields, as a push record carries them (`k`, `s`, `w`, `pj`, `d`, `msg`, `tool`, `cmd`,
    /// `sm`, `rk`, `qs`, `choices`).
    /// `state` is the raw state name; `result` is the agent's message (for done, its last reply), in
    /// Markdown. `summary` is the daemon's one-line summary of it. `fallback` is the body when there is
    /// neither (the prompt, a tab title).
    ///
    /// Tool-aware copy:
    /// - `question` / `AskUserQuestion`: leads directly with the question text + compact choices preview
    ///   (`1. A · 2. B · 3. C`). Never `"Allow AskUserQuestion:"`.
    /// - `plan` / `ExitPlanMode`: `"Plan ready to review"` (plus short context if present).
    /// - `Bash`: `"Run: <cmd>"`.
    /// - `Edit` / `Write` / `MultiEdit`: `"Edit <file>"` / `"Write <file>"`.
    /// - Never doubles `??` and never appends redundant `"Claude needs your permission..."` /
    ///   `"Waiting for your input"` boilerplate.
    ///
    /// With a `tab` (the tab's display name) the title is the place's, when `placeTitle` has one:
    /// `"Platform › cargo test"` for needs-you alerts and `"Done · Platform › cargo test"` for plain Done.
    ///
    /// `plainText` is for an agent whose text is plain by contract (`AgentInfo.drawsPlainText`): the
    /// daemon flagged it `plain_text`, or it has `source: "osc"` (clothod 0.1.33, any program's output).
    /// Then `result`, `summary` and `fallback` go through `plainLine`, never through Markdown, the result
    /// is preferred to the summary, and nothing reads as a permission ask (a hooked agent's `tool` and
    /// `tool_input` can be set during such a wait).
    ///
    /// `idle` is for an agent that rests with nothing for the user (`AgentInfo.isIdle`): the title says
    /// "is idle", never "is done" or "finished", and takes no place title (no "Done · " prefix).
    public init(kind: String, state: String, machine: String, workspace: String?, project: String?, duration: TimeInterval?,
                result: String?, tool: String?, toolInput: String?, fallback: String? = nil, summary: String? = nil,
                needsUser: Bool? = nil, tab: String? = nil, plainText: Bool = false,
                gitChanges: String? = nil, includeAgentInSubtitle: Bool = false,
                reqKind: PermissionRequestKind? = nil, questions: [AskQuestion]? = nil, choices: [String]? = nil,
                idle: Bool = false) {
        let rawState = state
        let state = AgentInfo.State(rawValue: state) ?? .unknown
        let shortName = AgentInfo.shortName(ofKind: kind)
        let what = "\(shortName) \(idle ? "is idle" : state.alertVerb(needsUser: needsUser))"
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
        if !idle, let tab, let placed = Self.placeTitle(state: rawState, needsUser: needsUser, workspace: workspace, tab: tab) {
            title = placed
        }
        if plainText {
            let text = result.map(Self.plainLine)?.nonEmpty ?? summary.map(Self.plainLine)?.nonEmpty
                ?? fallback.map(Self.plainLine)?.nonEmpty ?? ""
            body = Self.clip(text, to: Self.bodyLimit)
            return
        }
        let cleanSummary = Self.stripBoilerplate(summary.map(PlainText.oneLine))
        let cleanResult = Self.stripBoilerplate(result.map(PlainText.oneLine))
        let cleanFallback = Self.stripBoilerplate(fallback.map(PlainText.oneLine))
        let resolvedKind = reqKind ?? ((questions?.isEmpty == false) ? .question : PermissionRequestKind.inferred(fromTool: tool))

        if let ask = Self.permissionAsk(
            state: state,
            message: result,
            tool: tool,
            toolInput: toolInput,
            reqKind: reqKind,
            questions: questions,
            choices: choices,
            context: cleanSummary ?? cleanResult
        ) {
            if resolvedKind == .question || resolvedKind == .plan {
                body = Self.clip(ask, to: Self.bodyLimit)
            } else {
                let flat = Self.clip(ask, to: .max)
                let sep = (flat.last.map { "?!.…".contains($0) } == true) ? " " : " · "
                let room = Self.bodyLimit - flat.count - sep.count
                let extra = cleanSummary.flatMap { extra -> String? in
                    guard extra.caseInsensitiveCompare(flat) != .orderedSame, room >= 8 else { return nil }
                    return sep + Self.clip(extra, to: room)
                }
                body = flat + (extra ?? "")
            }
        } else {
            let text = cleanSummary ?? cleanResult ?? cleanFallback ?? ""
            body = Self.clip(text, to: Self.bodyLimit)
        }
    }

    /// From a pane's agent. `cwd` is the pane's; its last part names the project. With no result the body
    /// is the turn's prompt. A pending permission request (the oldest) names the tool/question/plan it asks about.
    /// `tab` is the tab's display name (see the other init).
    public init(info: AgentInfo, machine: String, workspace: String? = nil, cwd: String? = nil, tab: String? = nil,
                gitChanges: PaneGit.Changes? = nil, includeAgentInSubtitle: Bool = false) {
        let head = info.pendingRequests.first
        let questions = info.pendingQuestions
        let choices = info.pendingChoices
        let reqKind: PermissionRequestKind? = head?.reqKind ?? (questions.isEmpty ? nil : .question)
        self.init(
            kind: info.kind,
            state: info.state.rawValue,
            machine: machine,
            workspace: workspace,
            project: cwd.flatMap(Self.project),
            duration: info.turnDuration,
            result: info.message,
            tool: head?.tool ?? info.tool,
            toolInput: head?.summary ?? info.toolInput,
            fallback: info.prompt,
            summary: info.summary,
            needsUser: info.needsUser,
            tab: tab,
            plainText: info.drawsPlainText,
            gitChanges: ChangeCountText.compact(gitChanges),
            includeAgentInSubtitle: includeAgentInSubtitle,
            reqKind: reqKind,
            questions: questions.isEmpty ? nil : questions,
            choices: choices.isEmpty ? nil : choices,
            idle: info.isIdle
        )
    }

    /// A title that leads cleanly with where the alert comes from:
    /// - Needs-you (`needsUser == true`, `waiting`, or `error`): `"Platform › cargo test"` (drops the old
    ///   `"Needs you · "` prefix so titles fit cleanly without truncating; without a tab, `"Platform"`).
    /// - Plain Done (`state == "done"` and `needsUser == false`): `"Done · Platform › cargo test"`
    ///   (without a tab, `"Done · Platform"`).
    /// Nil when `needsUser` isn't known (older daemon), there is no workspace, or the state is neither.
    public static func placeTitle(state: String, needsUser: Bool?, workspace: String?, tab: String?) -> String? {
        guard let needsUser, let workspace, !workspace.isEmpty else { return nil }
        let place = (tab?.isEmpty == false) ? "\(workspace) › \(tab!)" : workspace
        if needsUser || state == "waiting" || state == "error" {
            return place
        } else if state == "done" {
            return "\(AgentStatusGroup.done.title) · \(place)"
        } else {
            return nil
        }
    }

    /// What the agent came to: tool-aware ask for waiting permission/question/plan prompts, else the
    /// cleaned message with redundant boilerplate stripped.
    public static func result(state: AgentInfo.State, message: String?, tool: String?, toolInput: String?,
                              reqKind: PermissionRequestKind? = nil, questions: [AskQuestion]? = nil,
                              choices: [String]? = nil) -> String? {
        let cleanMessage = stripBoilerplate(message.map(PlainText.oneLine))
        return permissionAsk(state: state, message: message, tool: tool, toolInput: toolInput,
                             reqKind: reqKind, questions: questions, choices: choices, context: cleanMessage)
            ?? cleanMessage
    }

    /// Tool-aware copy for a waiting permission, question, or plan prompt, or nil when not a permission wait.
    public static func permissionAsk(state: AgentInfo.State, message: String?, tool: String?, toolInput: String?,
                                     reqKind: PermissionRequestKind? = nil, questions: [AskQuestion]? = nil,
                                     choices: [String]? = nil, context: String? = nil) -> String? {
        guard state == .waiting else { return nil }
        let rawMessage = message?.nonEmpty
        let hasStructuredQuestions = questions?.isEmpty == false
        let normalizedTool = tool?.nonEmpty
        let isSpecialTool = normalizedTool == "AskUserQuestion"
            || normalizedTool == "ExitPlanMode"
            || normalizedTool == "EnterPlanMode"
        if reqKind == nil && !hasStructuredQuestions {
            guard normalizedTool != nil else { return nil }
            guard isSpecialTool || rawMessage == nil || isPermissionMessage(rawMessage!) else { return nil }
        }
        return formatPermissionAsk(
            tool: normalizedTool,
            toolInput: toolInput,
            reqKind: reqKind,
            questions: questions,
            choices: choices,
            context: context ?? stripBoilerplate(rawMessage.map(PlainText.oneLine))
        )
    }

    /// Formats a permission, question, or plan request into crisp, tool-aware human copy:
    /// - `.question` / `AskUserQuestion`: `<question>` (+ compact `1. A · 2. B · 3. C` options preview).
    /// - `.plan` / `ExitPlanMode` / `EnterPlanMode`: `"Plan ready to review"` (+ short context if present).
    /// - `Bash`: `"Run: <cmd>"` (or `"Run command"`).
    /// - `Edit` / `MultiEdit`: `"Edit <file>"` (or `"Edit file"`).
    /// - `Write`: `"Write <file>"` (or `"Write file"`).
    /// - Other tools: `"Allow <Tool>: <input>?"` without ever doubling `?` after `?`, `!`, `.`, or `…`.
    public static func formatPermissionAsk(tool: String?, toolInput: String?,
                                           reqKind: PermissionRequestKind? = nil,
                                           questions: [AskQuestion]? = nil,
                                           choices: [String]? = nil,
                                           context: String? = nil) -> String? {
        let input = toolInput.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }?.nonEmpty
        let cleanContext = stripBoilerplate(context.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") })
        let kind = reqKind ?? ((questions?.isEmpty == false) ? .question : PermissionRequestKind.inferred(fromTool: tool))

        switch kind {
        case .question:
            let primaryQuestion = questions?.first?.question
                .split(whereSeparator: \.isWhitespace).joined(separator: " ").nonEmpty
                ?? input
                ?? cleanContext
                ?? "Question for you"
            let rawOptions: [String]
            if let qOpts = questions?.first?.options, !qOpts.isEmpty {
                rawOptions = qOpts.map { $0.label.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
            } else if let choices, !choices.isEmpty {
                rawOptions = choices.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
            } else {
                rawOptions = []
            }
            guard !rawOptions.isEmpty else { return primaryQuestion }
            let preview = rawOptions.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: " · ")
            if let last = primaryQuestion.last, "?!.…:".contains(last) {
                return "\(primaryQuestion) \(preview)"
            }
            return "\(primaryQuestion): \(preview)"

        case .plan:
            let base = "Plan ready to review"
            let note = input ?? cleanContext
            if let note, note.caseInsensitiveCompare(base) != .orderedSame {
                return "\(base): \(note)"
            }
            return base

        case .permission:
            guard let tool = tool?.nonEmpty else { return nil }
            switch tool {
            case "Bash":
                return input.map { "Run: \($0)" } ?? "Run command"
            case "Edit", "MultiEdit":
                return input.map { "Edit \($0)" } ?? "Edit file"
            case "Write":
                return input.map { "Write \($0)" } ?? "Write file"
            default:
                let base = "Allow \(tool)" + (input.map { ": \($0)" } ?? "")
                return appendQuestionMarkIfNeeded(base)
            }
        }
    }

    /// Appends `?` only when `text` does not already end with `?`, `!`, `.`, or `…` (never double `??`).
    public static func appendQuestionMarkIfNeeded(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        if "?!.…".contains(last) { return trimmed }
        return trimmed + "?"
    }

    /// True if `message` looks like a daemon/hook permission prompt notification (used to tell a
    /// waiting tool permission apart from a freeform question after a previous tool call).
    public static func isPermissionMessage(_ message: String) -> Bool {
        message.lowercased().contains("permission")
    }

    /// True when the entire string is redundant agent prompt boilerplate such as
    /// `"Claude needs your permission"`, `"Claude needs your permission to use Bash"`,
    /// `"Claude needs your input"`, `"Claude is waiting for your input"`, or `"Waiting for your input"`.
    public static func isRedundantBoilerplate(_ text: String) -> Bool {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?…"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
        guard !normalized.isEmpty else { return false }
        return matchesBoilerplateSentence(normalized)
    }

    private static let sentenceTerminators = ".!?…"

    /// True when `index` ends a sentence boundary inside `text`: the character at `index` is a
    /// sentence terminator (`.`, `!`, `?`, `…`) and is at EOF or immediately followed by whitespace.
    /// Runs of terminators (e.g. `...` or `?!`) only split after the final terminator when followed
    /// by whitespace or EOF, keeping filenames (`push.rs`), versions (`0.1.37`), URLs, and ellipses
    /// (`foo...`) intact.
    private static func isSentenceBoundary(in text: String, at index: String.Index) -> Bool {
        guard sentenceTerminators.contains(text[index]) else { return false }
        let next = text.index(after: index)
        return next == text.endIndex || text[next].isWhitespace
    }

    /// Removes redundant permission/input boilerplate sentences from `text`, returning `nil` if nothing
    /// meaningful remains. Works cleanly for both 0.1.37 and older daemons.
    public static func stripBoilerplate(_ text: String?) -> String? {
        guard let raw = text?.nonEmpty else { return nil }
        let flat = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if isRedundantBoilerplate(flat) { return nil }

        // Split on sentence boundaries (a `.!?…` run followed by whitespace or EOF) and drop any
        // sentence that is pure boilerplate.
        var kept: [String] = []
        var sentenceStart = flat.startIndex
        var idx = flat.startIndex
        while idx < flat.endIndex {
            let next = flat.index(after: idx)
            if isSentenceBoundary(in: flat, at: idx) {
                let piece = flat[sentenceStart..<next].trimmingCharacters(in: .whitespaces)
                if !piece.isEmpty && !isRedundantBoilerplate(piece) {
                    kept.append(piece)
                }
                sentenceStart = next
            }
            idx = next
        }
        if sentenceStart < flat.endIndex {
            let tail = flat[sentenceStart..<flat.endIndex].trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty && !isRedundantBoilerplate(tail) {
                kept.append(tail)
            }
        }
        let joined = kept.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return joined.isEmpty ? nil : joined
    }

    private static func matchesBoilerplateSentence(_ lower: String) -> Bool {
        let exact: Set<String> = [
            "claude needs your permission",
            "claude needs your input",
            "claude is waiting for your input",
            "waiting for your input",
            "waiting for input",
            "needs your permission",
            "needs your input",
            "agent needs your permission",
            "agent needs your input",
            "agent is waiting for your input",
        ]
        if exact.contains(lower) { return true }

        // Only match prefix forms when this is a single sentence (no internal `.!?…` followed by
        // whitespace), so dotted tool names like `mcp.server.tool` still match boilerplate while
        // "Claude needs your permission to use Bash. Run the full suite." splits cleanly into two sentences.
        let isSingleSentence = !lower.indices.contains { index in
            let next = lower.index(after: index)
            return next < lower.endIndex && isSentenceBoundary(in: lower, at: index)
        }
        guard isSingleSentence else { return false }

        let prefixes = [
            "claude needs your permission to use ",
            "claude needs your permission for ",
            "needs your permission to use ",
            "needs your permission for ",
            "agent needs your permission to use ",
            "agent needs your permission for ",
        ]
        if prefixes.contains(where: { lower.hasPrefix($0) }) { return true }

        // Also match "<agent> needs your permission[ to use ...]" / "<agent> is waiting for your input"
        // / "<agent> needs your input" for any single-word agent prefix (Codex, Gemini, Copilot, etc.).
        if let space = lower.firstIndex(of: " ") {
            let rest = String(lower[lower.index(after: space)...])
            if rest == "needs your permission" || rest == "needs your input" || rest == "is waiting for your input"
                || rest.hasPrefix("needs your permission to use ") || rest.hasPrefix("needs your permission for ") {
                return true
            }
        }
        return false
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

    /// Whether `message` and `summary` are plain text, never Markdown: the daemon says so (`plainText`,
    /// the wire's `plain_text`), or the agent is osc-sourced (older daemons send no flag for those).
    /// Only those two fields: turn text and "who can answer" checks stay on `source`.
    public var drawsPlainText: Bool { plainText == true || isOscSourced }

    /// Inferred from the pane's processes and output (`source: "detected"`, or no source at all).
    public var isDetected: Bool { source == nil || source == "detected" }

    /// Whether a reply typed in an app can go to it: a coding agent that reports through its hooks. A
    /// script's report or a program's notification has nobody to answer. Never an agent that
    /// `holdsPickerQuestion` (Antigravity asking with its picker): typed text would pick whichever line
    /// is highlighted there, so it is answered through `answerPolicy` and `agent.answer` only.
    public var acceptsReplies: Bool { isHookSourced && AgentKind.of(kind).isCodingAgent && !holdsPickerQuestion }

    /// What the agent came to (see `AgentNotice.result`): tool-aware ask for a waiting permission/question/plan,
    /// else its cleaned message. A plain-text agent's message (`drawsPlainText`) stays plain text
    /// (`AgentNotice.plainLine`) and never reads as a permission ask.
    public var result: String? {
        if drawsPlainText { return message.map(AgentNotice.plainLine).flatMap { $0.isEmpty ? nil : $0 } }
        let head = pendingRequests.first
        let qs = pendingQuestions
        let ch = pendingChoices
        return AgentNotice.result(
            state: state,
            message: message,
            tool: head?.tool ?? tool,
            toolInput: head?.summary ?? toolInput,
            reqKind: head?.reqKind ?? (qs.isEmpty ? nil : .question),
            questions: qs.isEmpty ? nil : qs,
            choices: ch.isEmpty ? nil : ch
        )
    }

    /// Whether a notification about this agent plays its sound: not for a plain Done (done, with
    /// `needsUser` false). Anything that needs the user keeps it, and so does everything from an older
    /// daemon (`needsUser` nil).
    public var playsSound: Bool { !(state == .done && needsUser == false) }

    /// What the agent is at, on one line, for rows and subtitles: a tool-aware permission/question/plan ask
    /// ("Run: npm test", "Plan ready to review", question + options), else the daemon's summary, else
    /// the message as plain text (with redundant boilerplate stripped). Nil when there's none.
    ///
    /// A plain-text agent's (`drawsPlainText`) is its message, else its summary, through
    /// `AgentNotice.plainLine` only. The message goes first: clothod 0.1.33 strips Markdown from an osc
    /// summary, which the text isn't.
    public var headline: String? {
        if drawsPlainText {
            return message.map(AgentNotice.plainLine).flatMap { $0.isEmpty ? nil : $0 }
                ?? summary.map(AgentNotice.plainLine).flatMap { $0.isEmpty ? nil : $0 }
        }
        let head = pendingRequests.first
        let qs = pendingQuestions
        let ch = pendingChoices
        let cleanSummary = AgentNotice.stripBoilerplate(summary.map(PlainText.oneLine))
        let cleanMessage = AgentNotice.stripBoilerplate(message.map(PlainText.oneLine))
        return AgentNotice.permissionAsk(
            state: state,
            message: message,
            tool: head?.tool ?? tool,
            toolInput: head?.summary ?? toolInput,
            reqKind: head?.reqKind ?? (qs.isEmpty ? nil : .question),
            questions: qs.isEmpty ? nil : qs,
            choices: ch.isEmpty ? nil : ch,
            context: cleanSummary ?? cleanMessage
        )
            ?? cleanSummary
            ?? cleanMessage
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
