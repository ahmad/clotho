import Foundation

/// One answer to the question an Antigravity agent's picker shows (`agent.answer`, feature
/// `agent.answer`, clothod 0.1.40). The daemon turns it into the picker's own keys.
public enum AgentAnswer: Equatable, Sendable {
    /// The option at this place in the question's options and in the picker, from 1. Single-select only.
    case option(Int)
    /// The options at these places, from 1, each once, in any order: a multi-select step's checked boxes
    /// (feature `agent.answer.steps`, clothod 0.1.41). Never empty: an empty one is `skip`.
    case options([Int])
    /// A Write-in answer. Single-select only.
    case text(String)
    /// Skip the question (the picker's Escape).
    case skip

    /// The ways a question can be answered, as the agent's `question.answer` and `question.step.answer`
    /// name them.
    public enum Way: String, Hashable, Sendable, CaseIterable {
        case option, options, text, skip
    }

    /// Which way this answer goes.
    public var way: Way {
        switch self {
        case .option: return .option
        case .options: return .options
        case .text: return .text
        case .skip: return .skip
        }
    }

    /// How long `SessionBackend.answer(pane:target:_:retryingBusy:)` waits after `busy` before its one
    /// more try: the daemon's own 500 ms between two answers to a pane, by which time the terminal has
    /// usually caught up with the last input.
    public static let busyRetryDelay: TimeInterval = 0.5

    /// A Write-in as clothod cleans it before it is typed (`picker.rs`): the bracketed-paste markers
    /// (`ESC[200~`, `ESC[201~` and their 8-bit `U+009B` forms) stripped to a fixed point, every control
    /// character (general category Cc) made a space, and white space trimmed from both ends. Nil when
    /// nothing is left: the daemon refuses an empty Write-in. Its length is `writeInLength`'s business.
    public static func cleanedWriteIn(_ text: String) -> String? {
        let markers: [[Unicode.Scalar]] = (["\u{1B}[201~", "\u{1B}[200~", "\u{9B}201~", "\u{9B}200~"] as [String]).map { Array($0.unicodeScalars) }
        var stripped: [Unicode.Scalar] = []
        stripped.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            stripped.append(scalar)
            guard scalar == "~" else { continue }
            // As clothod's `strip_bracketed_paste_markers`: what a removal leaves may end in another marker.
            while let marker = markers.first(where: { stripped.count >= $0.count && stripped.suffix($0.count).elementsEqual($0) }) {
                stripped.removeLast(marker.count)
            }
        }
        let space: Unicode.Scalar = " "
        let spaced: [Unicode.Scalar] = stripped.map { $0.properties.generalCategory == .control ? space : $0 }
        var start = spaced.startIndex, end = spaced.endIndex
        while start < end, spaced[start].properties.isWhitespace { start += 1 }
        while end > start, spaced[end - 1].properties.isWhitespace { end -= 1 }
        guard start < end else { return nil }
        return String(String.UnicodeScalarView(spaced[start..<end]))
    }

    /// The longest Write-in the daemon takes, in Unicode scalars (clothod counts `char`s, after trimming);
    /// a longer one is refused with `unsupported`. A Write-in field stops here, so that refusal can't
    /// be reached by length.
    public static let writeInLimit = 512

    /// A Write-in's length as the daemon counts it.
    public static func writeInLength(_ text: String) -> Int { text.unicodeScalars.count }

    /// `text` cut to `writeInLimit`, for a field being typed in: what is over the limit is taken from
    /// just before `caret` (a UTF-16 offset: the end of what was just typed or pasted; nil is the end of
    /// the text), whole characters only, so the words after the caret stay. Returns the text and where
    /// the caret belongs in it; `text` itself when it fits.
    public static func clampedWriteIn(_ text: String, caret: Int? = nil) -> (text: String, caret: Int) {
        let utf16Count = text.utf16.count
        let over = writeInLength(text) - writeInLimit
        let offset = min(max(caret ?? utf16Count, 0), utf16Count)
        guard over > 0 else { return (text, offset) }
        // A caret inside a character counts as after it.
        var end = text.utf16.index(text.utf16.startIndex, offsetBy: offset)
        while end < text.endIndex, end.samePosition(in: text) == nil {
            end = text.utf16.index(after: end)
        }
        if end < text.endIndex { end = text.rangeOfComposedCharacterSequence(at: end).lowerBound }
        var start = end
        var removed = 0
        while removed < over, start > text.startIndex {
            start = text.index(before: start)
            removed += text[start].unicodeScalars.count
        }
        var cut = text
        cut.removeSubrange(start..<end)
        let caretAfter = text.utf16.distance(from: text.utf16.startIndex, to: start)
        if removed < over {
            // The caret was too near the start to give up enough: the rest comes off the end.
            var kept = 0
            var index = cut.startIndex
            while index < cut.endIndex, kept + cut[index].unicodeScalars.count <= writeInLimit {
                kept += cut[index].unicodeScalars.count
                index = cut.index(after: index)
            }
            cut = String(cut[..<index])
        }
        return (cut, min(caretAfter, cut.utf16.count))
    }
}

/// Which question of which call an answer is for: the agent's `question.id`, and the `step.index` the
/// buttons were drawn from (feature `agent.answer.steps`, clothod 0.1.41), nil for 0.1.40's request.
public struct AgentAnswerTarget: Hashable, Sendable {
    public var questionID: String
    public var index: Int?

    public init(questionID: String, index: Int? = nil) {
        self.questionID = questionID
        self.index = index
    }

    /// What to key a settle guard (`DecisionGuard`) by: "answer:<id>" for a nil index (0.1.40's key), and
    /// "answer:<id>#<index>" for one question of a call, so each new step settles on its own.
    public var settleID: String {
        guard let index else { return "answer:" + questionID }
        return "answer:\(questionID)#\(index)"
    }
}

/// How the question of an agent that `holdsPickerQuestion` may be answered from an app, and the words
/// every surface uses for it. Built by `AgentInfo.answerPolicy`; a surface draws from it and nothing
/// else: a button or the field only where the policy allows it, read-only otherwise.
public struct AgentAnswerPolicy: Equatable, Sendable {
    /// One option of the question drawn (the first question without `agent.answer.steps`), in the
    /// picker's order.
    public struct Option: Equatable, Sendable, Identifiable {
        /// Its place in the picker, from 1: what `AgentAnswer.option` takes.
        public var index: Int
        /// The label as Antigravity wrote it.
        public var label: String
        /// "Recommended" when the label starts with "(Recommended) "; nil otherwise.
        public var tag: String?
        /// The label without that prefix.
        public var title: String
        /// Whether this option may be chosen from here: picked on its own (`AgentAnswer.option`), or, on a
        /// multi-select step, checked to go with `AgentAnswer.options`. The question can be answered that
        /// way, the daemon hasn't refused it, and a single digit reaches this line (at most 9, and within
        /// the picker's own count).
        public var canPick: Bool

        public var id: Int { index }

        public init(index: Int, label: String, tag: String? = nil, title: String, canPick: Bool) {
            self.index = index
            self.label = label
            self.tag = tag
            self.title = title
            self.canPick = canPick
        }
    }

    /// Why the question is shown without anything to press.
    public enum ViewOnlyReason: Equatable, Sendable {
        /// The daemon has no `agent.answer` (or the caller can't send to it).
        case daemonTooOld
        /// The agent has no `question`: the picker isn't up yet, or the daemon couldn't offer this call.
        case notOffered
        /// An answer was sent from here; Antigravity hasn't moved on yet.
        case answered
        /// An answer from here is on its way and the daemon has already taken the `question` back (its
        /// `agent` event came before its reply).
        case sending
        /// A multi-select question.
        case multiSelect
        /// A call with more than one question.
        case severalQuestions
        /// The daemon lists no way this client knows to answer it.
        case notAnswerable
        /// An answer to this call's question went from here and the picker hasn't shown the next one yet
        /// (`agent.answer.steps`).
        case awaitingNextStep
        /// The daemon said the page had moved on (`stale` for an `index`): waiting for the `agent` event
        /// with the question that shows now (`agent.answer.steps`).
        case movedOn
        /// The question's list isn't provably on the Pane's screen: the Write-in field is open there, the
        /// Pane is too short, or (one multi-select question) the screen hasn't been read yet
        /// (`agent.answer.steps`).
        case pageNotShowing
        /// The picker is back on a question already answered from here (the user pressed `←` in the
        /// terminal): changing it is the terminal's (`agent.answer.steps`).
        case answeredFromHere
        /// A question past the ones the agent lists (the fifth and later) (`agent.answer.steps`).
        case notListed
    }

    /// What a tracker knows about a question, for `AgentInfo.answerPolicy(canAnswer:steps:known:)`
    /// (`AgentAnswerTracker.known(for:)`).
    public struct Known: Equatable, Sendable {
        /// The questions of the call (`step.index`) answered from here. 0.1.40's request counts as 1.
        public var answered: Set<Int>
        /// The question answered last from here, while no other question has shown since.
        public var lastAnswered: Int?
        /// The last `step.index` seen for this call, for while it has no `step`.
        public var lastShownIndex: Int?
        /// An answer from here is on its way.
        public var sending: Bool
        /// The daemon said the page had moved on, and the agent's `question` hasn't changed since.
        public var movedOn: Bool
        /// The ways the daemon refused with `unsupported` for the question showing.
        public var refused: Set<AgentAnswer.Way>

        public init(answered: Set<Int> = [], lastAnswered: Int? = nil, lastShownIndex: Int? = nil, sending: Bool = false,
                    movedOn: Bool = false, refused: Set<AgentAnswer.Way> = []) {
            self.answered = answered
            self.lastAnswered = lastAnswered
            self.lastShownIndex = lastShownIndex
            self.sending = sending
            self.movedOn = movedOn
            self.refused = refused
        }
    }

    /// The agent's `question.id`, for `agent.answer` and to key a settle guard by; nil without `question`.
    public var questionID: String?
    /// The text of the question drawn (the first without `agent.answer.steps`); empty when it isn't listed.
    public var prompt: String
    /// Every question asked, as the agent has them.
    public var questions: [AskQuestion]
    /// The listed options of the question drawn.
    public var options: [Option]
    /// Whether a Write-in field may be shown (`AgentAnswer.text`). The daemon can still refuse one with
    /// `unsupported`.
    public var allowsWriteIn: Bool
    /// Whether Skip may be shown (`AgentAnswer.skip`).
    public var allowsSkip: Bool
    /// Non-nil when nothing may be sent: show the options read-only with `viewOnlyText`.
    public var viewOnly: ViewOnlyReason?
    /// How many of the picker's options aren't in `options` (the list is capped); 0 without `question`
    /// (with `agent.answer.steps`: without `step`, or when no listed question is drawn).
    public var unlistedOptions: Int
    /// The ways the daemon refused for this question with `unsupported` (`AgentAnswerTracker.refusedWays`):
    /// their controls stay in sight and take no press, while every other way stays usable. In practice
    /// only `.text`: a Write-in while the application has bracketed paste off.
    public var refusedWays: Set<AgentAnswer.Way>

    // MARK: One question at a time (`agent.answer.steps`, clothod 0.1.41)
    //
    // Set only by `AgentInfo.answerPolicy(canAnswer:steps:known:)` with `steps`; 0.1.40's policy leaves
    // them as they start.

    /// What `agent.answer` answers (with the step's `index`) and the settle guard's key; nil without a
    /// `step`.
    public var target: AgentAnswerTarget?
    /// Which question of the call is drawn, from 1: the `step`'s, or the last one shown; nil when unknown.
    public var stepIndex: Int?
    /// How many questions the call has (`question.count`, or how many are listed).
    public var questionCount: Int
    /// Whether the question drawn is multi-select: its options are checked and sent together.
    public var isMultiSelect: Bool
    /// Whether a Submit button may be shown for the checked options (`AgentAnswer.options`).
    public var allowsSubmit = false
    /// Whether answering (or skipping) this question submits the whole call: the last of several.
    public var submitsAll = false
    /// Answerable, yet none of the options can be chosen from here (a multi-select step that takes only
    /// Skip): show them read-only.
    public var optionsReadOnly = false
    /// Why only Skip goes for a multi-select step; nil otherwise.
    public var skipOnlyText: String?
    /// For an answerable step that takes no Write-in from here: where to write one; nil otherwise.
    public var writeInTerminalText: String?
    /// The view-only words when they depend on the call (which question, how many); nil for the usual ones.
    var stepViewOnlyText: String?

    public init(questionID: String?, prompt: String, questions: [AskQuestion], options: [Option], allowsWriteIn: Bool,
                allowsSkip: Bool, viewOnly: ViewOnlyReason?, unlistedOptions: Int, refusedWays: Set<AgentAnswer.Way> = []) {
        self.refusedWays = refusedWays
        self.questionID = questionID
        self.prompt = prompt
        self.questions = questions
        self.options = options
        self.allowsWriteIn = allowsWriteIn
        self.allowsSkip = allowsSkip
        self.viewOnly = viewOnly
        self.unlistedOptions = unlistedOptions
        self.questionCount = questions.count
        self.isMultiSelect = questions.first?.multiSelect ?? false
    }

    /// Whether anything at all can be sent.
    public var canAnswer: Bool { viewOnly == nil }

    /// "Question 2 of 3" for a call of several questions when which one is known; nil otherwise.
    public var positionText: String? {
        guard questionCount > 1, let stepIndex else { return nil }
        return "Question \(stepIndex) of \(questionCount)"
    }

    /// Whether the Submit button takes a press: it is shown and the daemon hasn't refused `options` for
    /// this question. (The view also wants at least one option checked.)
    public var canSubmit: Bool { allowsSubmit && !refusedWays.contains(.options) }

    /// The Submit button's title.
    public var submitTitle: String { submitsAll ? "Submit All Answers" : "Submit" }

    /// Said beside the controls of the last question of several: its answer ends the call.
    public var submitsAllText: String? { submitsAll && canAnswer ? "Last question: your answer submits all answers." : nil }

    /// Whether the Pane is where this question is answered (offer to open it): every view-only reason but
    /// an answer of ours that is on its way or went, and a page that is changing.
    public var answersInTerminal: Bool {
        switch viewOnly {
        case nil, .answered?, .sending?, .awaitingNextStep?, .movedOn?: return false
        case .daemonTooOld?, .notOffered?, .multiSelect?, .severalQuestions?, .notAnswerable?, .pageNotShowing?,
             .answeredFromHere?, .notListed?: return true
        }
    }

    /// Whether the Write-in field takes an answer: it is shown and the daemon hasn't refused a Write-in
    /// for this question.
    public var canSendWriteIn: Bool { allowsWriteIn && !refusedWays.contains(.text) }

    /// Whether Skip takes a press: it is shown and the daemon hasn't refused it for this question.
    public var canSkip: Bool { allowsSkip && !refusedWays.contains(.skip) }

    /// What to say while the Write-in is refused: the other ways still go.
    public var writeInRefusedText: String { "The Write-in can't be sent from here. Type it in the terminal." }

    /// What to tell the user about `failure` for this question: the failure's own words, or, after a
    /// refused Write-in, that only the Write-in can't go from here.
    /// With `agent.answer.steps`, `busy` also means the terminal hadn't caught up with the last input.
    public func failureText(_ failure: AgentAnswerFailure) -> String {
        if failure == .busy, stepIndex != nil { return "The terminal was still catching up. Try again." }
        return failure == .unsupported && refusedWays.contains(.text) ? writeInRefusedText : failure.message
    }

    /// What a view-only question says in place of its controls; nil when it can be answered.
    public var viewOnlyText: String? {
        guard viewOnly != nil else { return nil }
        if let stepViewOnlyText { return stepViewOnlyText }
        switch viewOnly {
        case .answered?: return "Answered. Waiting for Antigravity."
        case .sending?: return "Sending your answer…"
        default: return "Answer in the terminal"
        }
    }

    /// "2 more options in the terminal", when the picker has options that aren't listed; nil otherwise.
    public var moreOptionsText: String? {
        guard unlistedOptions > 0 else { return nil }
        return unlistedOptions == 1 ? "1 more option in the terminal" : "\(unlistedOptions) more options in the terminal"
    }

    /// The Write-in field's placeholder.
    public var writeInPlaceholder: String { "Write-in…" }

    /// The prefix Antigravity puts on its recommended option's label.
    static let recommendedPrefix = "(Recommended) "
}

extension AgentInfo {
    /// How this agent's picker question may be answered; nil unless it `holdsPickerQuestion`.
    /// `canAnswer`: the agent's daemon has `agent.answer` (hello's `features`, never its version) and
    /// this surface may send to it. `answered`: an answer was already sent from here
    /// (`AgentAnswerTracker.isAnswered`). A way is offered only when `question.answer` lists it; names
    /// there that this client doesn't know are ignored. `sending`: an answer from here is on its way
    /// (`AgentAnswerTracker.isSending(to:)`); it matters once the daemon has taken the `question` back.
    /// `refused`: the ways the daemon refused for this question (`AgentAnswerTracker.refusedWays`).
    /// A surface with a tracker asks `AgentAnswerTracker.policy(for:canAnswer:)` instead. This is 0.1.40's
    /// policy, for a daemon without `agent.answer.steps`.
    public func answerPolicy(canAnswer: Bool, answered: Bool = false, sending: Bool = false,
                             refused: Set<AgentAnswer.Way> = []) -> AgentAnswerPolicy? {
        guard holdsPickerQuestion, let questions, let first = questions.first else { return nil }
        let ways = Set(question?.answer ?? [])
        let (byOption, byText, bySkip) = (ways.contains("option"), ways.contains("text"), ways.contains("skip"))

        let viewOnly: AgentAnswerPolicy.ViewOnlyReason?
        if !canAnswer {
            viewOnly = .daemonTooOld
        } else if answered {
            viewOnly = .answered
        } else if sending, question == nil {
            viewOnly = .sending
        } else if question == nil {
            viewOnly = .notOffered
        } else if byOption || byText || bySkip {
            viewOnly = nil
        } else if questions.count > 1 {
            viewOnly = .severalQuestions
        } else if first.multiSelect {
            viewOnly = .multiSelect
        } else {
            viewOnly = .notAnswerable
        }

        let inPicker = question?.options ?? 0
        let answerable = viewOnly == nil
        let options = first.options.enumerated().map { offset, option -> AgentAnswerPolicy.Option in
            let index = offset + 1
            let prefix = AgentAnswerPolicy.recommendedPrefix
            let rest = option.label.hasPrefix(prefix) ? String(option.label.dropFirst(prefix.count)) : ""
            let recommended = !rest.trimmingCharacters(in: .whitespaces).isEmpty
            return AgentAnswerPolicy.Option(
                index: index,
                label: option.label,
                tag: recommended ? "Recommended" : nil,
                title: recommended ? rest : option.label,
                canPick: answerable && byOption && !refused.contains(.option) && index <= 9 && index <= inPicker
            )
        }
        return AgentAnswerPolicy(
            questionID: question?.id,
            prompt: first.question,
            questions: questions,
            options: options,
            allowsWriteIn: answerable && byText,
            allowsSkip: answerable && bySkip,
            viewOnly: viewOnly,
            unlistedOptions: question == nil ? 0 : max(0, inPicker - options.count),
            refusedWays: answerable ? refused : []
        )
    }

    /// How this agent's picker question may be answered; nil unless it `holdsPickerQuestion`. `steps`:
    /// the agent's daemon has `agent.answer.steps` (hello's `features`); without it this is exactly
    /// `answerPolicy(canAnswer:answered:sending:refused:)`. `known`: what the surface's tracker knows
    /// (`AgentAnswerTracker.known(for:)`). With `steps`, `question.answer` is ignored and the question
    /// drawn is the one the picker shows (`question.step`), answered by `step.answer`'s ways only; names
    /// there that this client doesn't know, or that don't fit the step (`option` or `text` on a
    /// multi-select one, `options` on a single-select one), are ignored.
    /// A surface with a tracker asks `AgentAnswerTracker.policy(for:canAnswer:steps:)` instead.
    public func answerPolicy(canAnswer: Bool, steps: Bool, known: AgentAnswerPolicy.Known) -> AgentAnswerPolicy? {
        guard steps else {
            return answerPolicy(canAnswer: canAnswer, answered: !known.answered.isEmpty, sending: known.sending, refused: known.refused)
        }
        guard holdsPickerQuestion, let questions, !questions.isEmpty else { return nil }
        let step = question?.step
        let count = question?.count ?? questions.count
        let shown = step?.index ?? known.lastShownIndex
        let drawnIndex = shown ?? 1
        let drawn: AskQuestion? = drawnIndex >= 1 && drawnIndex <= questions.count ? questions[drawnIndex - 1] : nil
        let multi = step?.multi ?? drawn?.multiSelect ?? false
        let ways = Set(step?.answer ?? [])
        let byOption = !multi && ways.contains(AgentAnswer.Way.option.rawValue)
        let byOptions = multi && ways.contains(AgentAnswer.Way.options.rawValue)
        let byText = !multi && ways.contains(AgentAnswer.Way.text.rawValue)
        let bySkip = ways.contains(AgentAnswer.Way.skip.rawValue)

        typealias Reason = AgentAnswerPolicy.ViewOnlyReason
        let viewOnly: Reason?
        if !canAnswer {
            viewOnly = .daemonTooOld
        } else if question == nil, known.sending {
            viewOnly = .sending
        } else if question == nil, !known.answered.isEmpty {
            viewOnly = .answered
        } else if question == nil {
            viewOnly = .notOffered
        } else if let step {
            if known.movedOn {
                viewOnly = .movedOn
            } else if step.index == known.lastAnswered {
                // Our answer went and the picker hasn't moved on yet.
                viewOnly = step.index < count ? Reason.awaitingNextStep : Reason.answered
            } else if known.answered.contains(step.index) {
                viewOnly = .answeredFromHere
            } else if step.index < 1 {
                viewOnly = .notAnswerable
            } else if step.index > questions.count {
                viewOnly = .notListed
            } else if !(byOption || byOptions || byText || bySkip) {
                viewOnly = count == 1 && step.multi ? Reason.pageNotShowing : Reason.notAnswerable
            } else {
                viewOnly = nil
            }
        } else if known.sending {
            viewOnly = .sending
        } else if known.movedOn {
            viewOnly = .movedOn
        } else if let answered = known.lastAnswered {
            viewOnly = answered < count ? Reason.awaitingNextStep : Reason.answered
        } else if count > 1 {
            viewOnly = .pageNotShowing
        } else {
            viewOnly = .notOffered
        }

        let answerable = viewOnly == nil
        let pickWay: AgentAnswer.Way = multi ? .options : .option
        let picks = answerable && (multi ? byOptions : byOption) && !known.refused.contains(pickWay)
        let inPicker = step?.options ?? 0
        let options = (drawn?.options ?? []).enumerated().map { offset, option in
            AgentAnswerPolicy.option(index: offset + 1, label: option.label, canPick: picks && offset + 1 <= 9 && offset + 1 <= inPicker)
        }
        var policy = AgentAnswerPolicy(
            questionID: question?.id,
            prompt: drawn?.question ?? "",
            questions: questions,
            options: options,
            allowsWriteIn: answerable && byText,
            allowsSkip: answerable && bySkip,
            viewOnly: viewOnly,
            // Nothing drawn (a step past what `questions` lists): no option is "more" than none.
            unlistedOptions: drawn == nil ? 0 : step.map { max(0, $0.options - options.count) } ?? 0,
            refusedWays: answerable ? known.refused : []
        )
        if let question, let step { policy.target = AgentAnswerTarget(questionID: question.id, index: step.index) }
        policy.stepIndex = shown
        policy.questionCount = count
        policy.isMultiSelect = multi
        policy.allowsSubmit = answerable && byOptions
        policy.submitsAll = count > 1 && shown == count
        policy.optionsReadOnly = answerable && !(multi ? byOptions : byOption)
        if answerable, multi, !byOptions, bySkip {
            policy.skipOnlyText = "Finish this one in the terminal: an option is already ticked there, or the Pane is too short to show them all. Untick it there to answer here, or skip."
        }
        if answerable, !byText { policy.writeInTerminalText = "To write your own answer, type it in the terminal." }

        let position = count > 1 ? shown.map { "Question \($0) of \(count)" } : nil
        switch viewOnly {
        case .awaitingNextStep?:
            policy.stepViewOnlyText = "Answer sent. The next question shows here once it's up in the terminal."
        case .answered? where count > 1:
            policy.stepViewOnlyText = "All answers sent. Waiting for Antigravity."
        case .movedOn?:
            policy.stepViewOnlyText = "The question changed in the terminal. Waiting for what it shows now…"
        case .pageNotShowing?:
            policy.stepViewOnlyText = "\(position ?? "This question") is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller."
        case .answeredFromHere?:
            policy.stepViewOnlyText = "You already answered question \(drawnIndex) from here. To change it, use the terminal."
        case .notListed?:
            let first = questions.count == 1 ? "Only the first question" : "Only the first \(questions.count) questions"
            policy.stepViewOnlyText = "\(position ?? "This question") is in the terminal. \(first) can be answered from here."
        case .notAnswerable?:
            policy.stepViewOnlyText = "This question can't be answered from here. Answer it in the terminal."
        default:
            break
        }
        return policy
    }
}

extension AgentAnswerPolicy {
    /// An option as a policy lists it: "(Recommended) " becomes a tag when words follow it.
    static func option(index: Int, label: String, canPick: Bool) -> Option {
        let prefix = recommendedPrefix
        let rest = label.hasPrefix(prefix) ? String(label.dropFirst(prefix.count)) : ""
        let recommended = !rest.trimmingCharacters(in: .whitespaces).isEmpty
        return Option(index: index, label: label, tag: recommended ? "Recommended" : nil, title: recommended ? rest : label, canPick: canPick)
    }
}

/// Why an answer (or a typed reply) didn't go, in the user's words. From the daemon's error codes for
/// `agent.answer` and `pane.keys`; on every one of them nothing was sent, and the daemon marked
/// nothing: the question stays to be answered. So a refusal never turns off a way the daemon would
/// still take (`AgentAnswerTracker` keeps that rule).
public enum AgentAnswerFailure: Equatable, Sendable {
    /// `stale`: the question was answered (here or in the terminal) or is gone.
    case changed
    /// `not_showing`: the picker's list isn't on the pane's screen right now (the user may be in its
    /// Write-in screen in the terminal). It goes again once the list is back.
    case notShowing
    /// `unsupported`: this question can't be answered that way from here. The other ways still go.
    case unsupported
    /// `busy`: an answer went to that pane less than 500 ms ago.
    case busy
    /// `question_pending`: a typed reply was refused because the agent is asking a question.
    case questionPending
    /// Anything else (`bad_request`, `not_found`, a lost connection), with the error's own words.
    case other(String)

    public init(_ error: Error) {
        guard let backend = error as? BackendError else {
            self = .other(error.localizedDescription)
            return
        }
        switch backend.code {
        case "stale": self = .changed
        case "not_showing": self = .notShowing
        case "unsupported": self = .unsupported
        case "busy": self = .busy
        case "question_pending": self = .questionPending
        default: self = .other(backend.message)
        }
    }

    /// What to tell the user.
    public var message: String {
        switch self {
        case .changed: return "This question was already answered or is gone."
        case .notShowing: return "The question isn't on the Pane's screen right now. Try again once it is, or answer it in the terminal."
        case .unsupported: return "This one can't be answered from here. Answer it in the terminal."
        case .busy: return "An answer was just sent. Try again in a moment."
        case .questionPending: return "The agent is asking a question. Answer it in the Pane."
        case .other(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "The answer couldn't be sent." : trimmed
        }
    }

    /// Whether to offer opening the Pane beside the message.
    public var offersOpenPane: Bool {
        switch self {
        case .changed, .notShowing, .unsupported, .questionPending: return true
        case .busy, .other: return false
        }
    }

    /// Whether the user may send the same answer again, by pressing again. Never done for them.
    /// Not after `stale` (the question is over) and not after `unsupported` (that way is refused; the
    /// other ways still go). After anything else, a lost connection included, the daemon decides again:
    /// it marks a question answered before its keys go, so a second send can't answer twice.
    public var canRetry: Bool {
        switch self {
        case .notShowing, .busy, .other: return true
        case .changed, .unsupported, .questionPending: return false
        }
    }

    /// Whether nothing more may go for the question: only after `stale`, when it was answered or is gone.
    public var locksQuestion: Bool { self == .changed }
}

extension BackendError {
    /// `pane.keys`' refusal of typed text while the pane's agent asks with its picker (clothod 0.1.40):
    /// "the agent is asking a question", not a failure to retry.
    public var isQuestionPending: Bool { code == "question_pending" }
}

/// What one surface knows about answering one agent's picker question: whether an answer is on its way,
/// how the last one failed, and which questions it already answered. One press is one send, and nothing
/// here retries. A refusal turns off only what the daemon would refuse again:
///
/// - `stale`: the question was answered or is gone. Nothing more goes for that id. For one question of a
///   call (an `index`, `agent.answer.steps`) it is no failure: the page moved on, and nothing goes until
///   the agent's `question` changes (`AgentAnswerPolicy.ViewOnlyReason.movedOn`).
/// - `unsupported`: that way (in practice a Write-in) is refused for that id (and index); the other ways
///   still go.
/// - `not_showing`, `busy` and anything else: nothing is turned off. The user may press again.
///
/// All of it is forgotten once the question changes (`sync`); a failure and a refusal for one question
/// of a call also once another question shows. The questions answered from here are kept for the call,
/// so going back to one in the terminal reads as answered from here. (The 0.5 s settle before a new
/// question takes an answer is `DecisionGuard`'s, keyed by `AgentAnswerTarget.settleID`.)
public struct AgentAnswerTracker: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// An `agent.answer` for this question is on its way.
        case sending(questionID: String)
        /// The last answer for this question was refused.
        case failed(questionID: String, AgentAnswerFailure)
    }

    public private(set) var phase: Phase = .idle
    /// The question answered from here, the `questions` it was asked with, and which of its questions
    /// (`step.index`; 0.1.40's request counts as 1, as the daemon counts it).
    private var answeredID: String?
    private var answeredQuestions: [AskQuestion]?
    private var answeredIndices: Set<Int> = []
    /// The question of the call answered last from here, until another question shows.
    private var lastAnsweredIndex: Int?
    /// The `questions` and the index the shown failure belongs to.
    private var failedQuestions: [AskQuestion]?
    private var failedIndex: Int?
    /// The way and the index of the answer that is on its way, and the agent's `question` when it began.
    private var sendingWay: AgentAnswer.Way?
    private var sendingIndex: Int?
    private var sendingQuestion: AgentQuestion?
    /// The ways refused with `unsupported`, the question (and index) they were refused for and its
    /// `questions`.
    private var refused: Set<AgentAnswer.Way> = []
    private var refusedID: String?
    private var refusedIndex: Int?
    private var refusedQuestions: [AskQuestion]?
    /// The agent's `question` at the last `sync`, and the last `step.index` seen for its id.
    private var lastQuestion: AgentQuestion?
    private var shownID: String?
    private var lastShownIndex: Int?
    /// After `stale` for an index: the `question` it was refused against. Nothing goes until it changes.
    private var movedOn = false
    private var movedOnQuestion: AgentQuestion?

    public init() {}

    /// Whether an answer is on its way.
    public var isSending: Bool {
        if case .sending = phase { return true }
        return false
    }

    /// How the last answer failed, until the question changes or another answer begins.
    public var failure: AgentAnswerFailure? {
        if case .failed(_, let failure) = phase { return failure }
        return nil
    }

    /// The ways the daemon refused with `unsupported` for `questionID`: those take no press until the
    /// question changes. Empty for any other question.
    public func refusedWays(for questionID: String?) -> Set<AgentAnswer.Way> {
        questionID != nil && questionID == refusedID ? refused : []
    }

    /// The ways the daemon refused with `unsupported` for exactly this question of the call.
    public func refusedWays(for target: AgentAnswerTarget) -> Set<AgentAnswer.Way> {
        target.questionID == refusedID && target.index == refusedIndex ? refused : []
    }

    /// Call before sending `answer` for `questionID` (0.1.40's request, without `index`); send only when
    /// this returns true. False while an answer is on its way, for a question already answered from here,
    /// after `stale` for the same question, and for a way the daemon refused with `unsupported` for it.
    /// True after any other refusal: the user pressed again, and the daemon decides again.
    @discardableResult
    public mutating func begin(questionID: String, _ answer: AgentAnswer) -> Bool {
        begin(AgentAnswerTarget(questionID: questionID), answer)
    }

    /// Call before sending `answer` for `target`; send only when this returns true. False while an answer
    /// is on its way, for a question (and index) already answered from here, after `stale` without an
    /// index for the same question, while the page has moved on (`stale` for an index, until the
    /// `question` changes), and for a way the daemon refused with `unsupported` for that question and
    /// index. True after any other refusal.
    @discardableResult
    public mutating func begin(_ target: AgentAnswerTarget, _ answer: AgentAnswer) -> Bool {
        switch phase {
        case .sending:
            return false
        case .failed(let failedID, let failure) where failedID == target.questionID && failure.locksQuestion:
            return false
        case .idle, .failed:
            break
        }
        if movedOn { return false }
        if answeredID == target.questionID, answeredIndices.contains(target.index ?? 1) { return false }
        if refusedWays(for: target).contains(answer.way) { return false }
        phase = .sending(questionID: target.questionID)
        sendingWay = answer.way
        sendingIndex = target.index
        sendingQuestion = lastQuestion
        failedQuestions = nil
        failedIndex = nil
        return true
    }

    /// Records how the answer begun for `questionID` ended. `questions` are the agent's when it was sent:
    /// with no error they are remembered as answered (`isAnswered`). Ignored unless that answer is the
    /// one on its way.
    public mutating func finish(questionID: String, error: Error?, questions: [AskQuestion]) {
        finish(AgentAnswerTarget(questionID: questionID), error: error, questions: questions)
    }

    /// Records how the answer begun for `target` ended; ignored unless that answer is the one on its way.
    /// No error: that question of the call is answered from here. `stale` with an index: the page moved
    /// on, which is no failure; nothing goes until the agent's `question` changes (unless it already has).
    /// `stale` without one locks the question. `unsupported` refuses that way for that question and index.
    /// Anything else is kept as the failure, with every control left on.
    public mutating func finish(_ target: AgentAnswerTarget, error: Error?, questions: [AskQuestion]) {
        guard phase == .sending(questionID: target.questionID), sendingIndex == target.index else { return }
        let way = sendingWay
        let began = sendingQuestion
        sendingWay = nil
        sendingIndex = nil
        sendingQuestion = nil
        if let error {
            let failure = AgentAnswerFailure(error)
            if failure == .changed, target.index != nil {
                phase = .idle
                // The `agent` event with the page that shows now may have come first.
                if lastQuestion == began {
                    movedOn = true
                    movedOnQuestion = began
                }
                return
            }
            phase = .failed(questionID: target.questionID, failure)
            failedQuestions = questions
            failedIndex = target.index
            if failure == .unsupported, let way {
                if refusedID != target.questionID || refusedIndex != target.index { refused = [] }
                refused.insert(way)
                refusedID = target.questionID
                refusedIndex = target.index
                refusedQuestions = questions
            }
        } else {
            phase = .idle
            let index = target.index ?? 1
            if answeredID != target.questionID || answeredQuestions != questions { answeredIndices = [] }
            answeredID = target.questionID
            answeredQuestions = questions
            answeredIndices.insert(index)
            // Only while no other question has shown since it was sent.
            lastAnsweredIndex = lastShownIndex == nil || lastShownIndex == index ? index : nil
        }
    }

    /// Call with the agent whenever it changes (nil when it is gone). Forgets the answered marks and the
    /// failure once they are about another question: the agent's `questions` changed or cleared, or a
    /// `question` with a new id appeared. Remembers which question of the call shows (`step.index`); a
    /// failure and a refusal for another question of the call go once it shows, and the page having moved
    /// on goes once `question` changes.
    public mutating func sync(with info: AgentInfo?) {
        let questions = info?.holdsPickerQuestion == true ? info?.questions ?? [] : []
        let offeredID = info?.question?.id
        if answeredID != nil, questions != answeredQuestions || (offeredID != nil && offeredID != answeredID) {
            answeredID = nil
            answeredQuestions = nil
            answeredIndices = []
            lastAnsweredIndex = nil
        }
        if case .failed(let failedID, _) = phase,
           questions.isEmpty || (failedQuestions != nil && questions != failedQuestions) || (offeredID != nil && offeredID != failedID) {
            phase = .idle
            failedQuestions = nil
            failedIndex = nil
        }
        if refusedID != nil,
           questions.isEmpty || (refusedQuestions != nil && questions != refusedQuestions) || (offeredID != nil && offeredID != refusedID) {
            refused = []
            refusedID = nil
            refusedIndex = nil
            refusedQuestions = nil
        }

        let question = info?.holdsPickerQuestion == true ? info?.question : nil
        lastQuestion = question
        if questions.isEmpty || (offeredID != nil && offeredID != shownID) {
            shownID = nil
            lastShownIndex = nil
        }
        if let question, let step = question.step {
            shownID = question.id
            lastShownIndex = step.index
            if lastAnsweredIndex != step.index { lastAnsweredIndex = nil }
            if case .failed = phase, let failedIndex, failedIndex != step.index {
                phase = .idle
                failedQuestions = nil
                self.failedIndex = nil
            }
            if let refusedIndex, refusedIndex != step.index {
                refused = []
                refusedID = nil
                self.refusedIndex = nil
                refusedQuestions = nil
            }
        }
        if movedOn, question != movedOnQuestion {
            movedOn = false
            movedOnQuestion = nil
        }
    }

    /// Whether what `info` asks now was answered from here (so its policy is `.answered`, with nothing
    /// to press, until Antigravity moves on). 0.1.40's meaning: its question 1 was.
    public func isAnswered(_ info: AgentInfo) -> Bool {
        guard let answeredID, let answeredQuestions, answeredIndices.contains(1), info.holdsPickerQuestion,
              info.questions == answeredQuestions else { return false }
        return info.question == nil || info.question?.id == answeredID
    }

    /// Whether an answer from here to what `info` asks is on its way. It still is when the daemon has
    /// taken the `question` (or its `step`) back already: its `agent` event can come before its reply.
    public func isSending(to info: AgentInfo) -> Bool {
        guard case .sending(let id) = phase, info.holdsPickerQuestion else { return false }
        return info.question == nil || info.question?.id == id
    }

    /// What this tracker knows about what `info` asks, for `AgentInfo.answerPolicy(canAnswer:steps:known:)`.
    /// Call `sync(with:)` first.
    public func known(for info: AgentInfo) -> AgentAnswerPolicy.Known {
        let id = info.question?.id
        let sameAnswered = answeredID != nil && info.holdsPickerQuestion && info.questions == answeredQuestions
            && (id == nil || id == answeredID)
        let stepIndex = info.question?.step?.index
        let refusedHere = id != nil && id == refusedID && (refusedIndex == nil || refusedIndex == stepIndex)
        return AgentAnswerPolicy.Known(
            answered: sameAnswered ? answeredIndices : [],
            lastAnswered: sameAnswered ? lastAnsweredIndex : nil,
            lastShownIndex: id == nil || id == shownID ? lastShownIndex : nil,
            sending: isSending(to: info),
            movedOn: movedOn && info.question == movedOnQuestion,
            refused: refusedHere ? refused : []
        )
    }

    /// How `info`'s picker question may be answered right now, with everything this tracker knows about
    /// it; nil unless it holds one. Call `sync(with:)` first. What every surface draws from. 0.1.40's
    /// policy, for a daemon without `agent.answer.steps`.
    public func policy(for info: AgentInfo, canAnswer: Bool) -> AgentAnswerPolicy? {
        info.answerPolicy(canAnswer: canAnswer, answered: isAnswered(info), sending: isSending(to: info),
                          refused: refusedWays(for: info.question?.id))
    }

    /// The same, for a daemon with `agent.answer.steps` when `steps` is true (hello's `features`);
    /// exactly `policy(for:canAnswer:)` otherwise.
    public func policy(for info: AgentInfo, canAnswer: Bool, steps: Bool) -> AgentAnswerPolicy? {
        guard steps else { return policy(for: info, canAnswer: canAnswer) }
        return info.answerPolicy(canAnswer: canAnswer, steps: true, known: known(for: info))
    }

    /// Forgets everything (the surface now shows another agent).
    public mutating func reset() {
        self = AgentAnswerTracker()
    }
}
