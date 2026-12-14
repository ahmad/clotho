import Foundation

/// One answer to the question an Antigravity agent's picker shows (`agent.answer`, feature
/// `agent.answer`, clothod 0.1.40). The daemon turns it into the picker's own keys.
public enum AgentAnswer: Equatable, Sendable {
    /// The option at this place in `questions[0].options` and in the picker, from 1.
    case option(Int)
    /// A Write-in answer.
    case text(String)
    /// Skip the question (the picker's Escape).
    case skip

    /// The ways a question can be answered, as the agent's `question.answer` names them.
    public enum Way: String, Hashable, Sendable, CaseIterable {
        case option, text, skip
    }

    /// Which way this answer goes.
    public var way: Way {
        switch self {
        case .option: return .option
        case .text: return .text
        case .skip: return .skip
        }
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

/// How the question of an agent that `holdsPickerQuestion` may be answered from an app, and the words
/// every surface uses for it. Built by `AgentInfo.answerPolicy`; a surface draws from it and nothing
/// else: a button or the field only where the policy allows it, read-only otherwise.
public struct AgentAnswerPolicy: Equatable, Sendable {
    /// One option of the first question, in the picker's order.
    public struct Option: Equatable, Sendable, Identifiable {
        /// Its place in the picker, from 1: what `AgentAnswer.option` takes.
        public var index: Int
        /// The label as Antigravity wrote it.
        public var label: String
        /// "Recommended" when the label starts with "(Recommended) "; nil otherwise.
        public var tag: String?
        /// The label without that prefix.
        public var title: String
        /// Whether a button may send this option: the question can be answered by option, and a single
        /// digit reaches this line (at most 9, and within the picker's own count).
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
    }

    /// The agent's `question.id`, for `agent.answer` and to key a settle guard by; nil without `question`.
    public var questionID: String?
    /// The first question's text.
    public var prompt: String
    /// Every question asked, as the agent has them.
    public var questions: [AskQuestion]
    /// The first question's listed options.
    public var options: [Option]
    /// Whether a Write-in field may be shown (`AgentAnswer.text`). The daemon can still refuse one with
    /// `unsupported`.
    public var allowsWriteIn: Bool
    /// Whether Skip may be shown (`AgentAnswer.skip`).
    public var allowsSkip: Bool
    /// Non-nil when nothing may be sent: show the options read-only with `viewOnlyText`.
    public var viewOnly: ViewOnlyReason?
    /// How many of the picker's options aren't in `options` (the list is capped); 0 without `question`.
    public var unlistedOptions: Int
    /// The ways the daemon refused for this question with `unsupported` (`AgentAnswerTracker.refusedWays`):
    /// their controls stay in sight and take no press, while every other way stays usable. In practice
    /// only `.text`: a Write-in while the application has bracketed paste off.
    public var refusedWays: Set<AgentAnswer.Way>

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
    }

    /// Whether anything at all can be sent.
    public var canAnswer: Bool { viewOnly == nil }

    /// Whether the Write-in field takes an answer: it is shown and the daemon hasn't refused a Write-in
    /// for this question.
    public var canSendWriteIn: Bool { allowsWriteIn && !refusedWays.contains(.text) }

    /// Whether Skip takes a press: it is shown and the daemon hasn't refused it for this question.
    public var canSkip: Bool { allowsSkip && !refusedWays.contains(.skip) }

    /// What to say while the Write-in is refused: the other ways still go.
    public var writeInRefusedText: String { "The Write-in can't be sent from here. Type it in the terminal." }

    /// What to tell the user about `failure` for this question: the failure's own words, or, after a
    /// refused Write-in, that only the Write-in can't go from here.
    public func failureText(_ failure: AgentAnswerFailure) -> String {
        failure == .unsupported && refusedWays.contains(.text) ? writeInRefusedText : failure.message
    }

    /// What a view-only question says in place of its controls; nil when it can be answered.
    public var viewOnlyText: String? {
        switch viewOnly {
        case nil: return nil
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
    /// A surface with a tracker asks `AgentAnswerTracker.policy(for:canAnswer:)` instead.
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
/// - `stale`: the question was answered or is gone. Nothing more goes for that id.
/// - `unsupported`: that way (in practice a Write-in) is refused for that id; the other ways still go.
/// - `not_showing`, `busy` and anything else: nothing is turned off. The user may press again.
///
/// All of it is forgotten once the question changes (`sync`). (The 0.5 s settle before a new question
/// takes an answer is `DecisionGuard`'s, keyed by the question id.)
public struct AgentAnswerTracker: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// An `agent.answer` for this question is on its way.
        case sending(questionID: String)
        /// The last answer for this question was refused.
        case failed(questionID: String, AgentAnswerFailure)
    }

    public private(set) var phase: Phase = .idle
    /// The question answered from here, and the `questions` it was asked with.
    private var answeredID: String?
    private var answeredQuestions: [AskQuestion]?
    /// The `questions` the shown failure belongs to.
    private var failedQuestions: [AskQuestion]?
    /// The way of the answer that is on its way.
    private var sendingWay: AgentAnswer.Way?
    /// The ways refused with `unsupported`, the question they were refused for and its `questions`.
    private var refused: Set<AgentAnswer.Way> = []
    private var refusedID: String?
    private var refusedQuestions: [AskQuestion]?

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

    /// Call before sending `answer` for `questionID`; send only when this returns true. False while an
    /// answer is on its way, for a question already answered from here, after `stale` for the same
    /// question, and for a way the daemon refused with `unsupported` for it. True after any other
    /// refusal: the user pressed again, and the daemon decides again.
    @discardableResult
    public mutating func begin(questionID: String, _ answer: AgentAnswer) -> Bool {
        switch phase {
        case .sending:
            return false
        case .failed(let failedID, let failure) where failedID == questionID && failure.locksQuestion:
            return false
        case .idle, .failed:
            break
        }
        if answeredID == questionID { return false }
        if refusedWays(for: questionID).contains(answer.way) { return false }
        phase = .sending(questionID: questionID)
        sendingWay = answer.way
        failedQuestions = nil
        return true
    }

    /// Records how the answer begun for `questionID` ended. `questions` are the agent's when it was sent:
    /// with no error they are remembered as answered (`isAnswered`). Ignored unless that answer is the
    /// one on its way.
    public mutating func finish(questionID: String, error: Error?, questions: [AskQuestion]) {
        guard phase == .sending(questionID: questionID) else { return }
        let way = sendingWay
        sendingWay = nil
        if let error {
            let failure = AgentAnswerFailure(error)
            phase = .failed(questionID: questionID, failure)
            failedQuestions = questions
            if failure == .unsupported, let way {
                if refusedID != questionID { refused = [] }
                refused.insert(way)
                refusedID = questionID
                refusedQuestions = questions
            }
        } else {
            phase = .idle
            answeredID = questionID
            answeredQuestions = questions
        }
    }

    /// Call with the agent whenever it changes (nil when it is gone). Forgets the answered mark and the
    /// failure once they are about another question: the agent's `questions` changed or cleared, or a
    /// `question` with a new id appeared.
    public mutating func sync(with info: AgentInfo?) {
        let questions = info?.holdsPickerQuestion == true ? info?.questions ?? [] : []
        let offeredID = info?.question?.id
        if answeredID != nil, questions != answeredQuestions || (offeredID != nil && offeredID != answeredID) {
            answeredID = nil
            answeredQuestions = nil
        }
        if case .failed(let failedID, _) = phase,
           questions.isEmpty || (failedQuestions != nil && questions != failedQuestions) || (offeredID != nil && offeredID != failedID) {
            phase = .idle
            failedQuestions = nil
        }
        if refusedID != nil,
           questions.isEmpty || (refusedQuestions != nil && questions != refusedQuestions) || (offeredID != nil && offeredID != refusedID) {
            refused = []
            refusedID = nil
            refusedQuestions = nil
        }
    }

    /// Whether what `info` asks now was answered from here (so its policy is `.answered`, with nothing
    /// to press, until Antigravity moves on).
    public func isAnswered(_ info: AgentInfo) -> Bool {
        guard let answeredID, let answeredQuestions, info.holdsPickerQuestion, info.questions == answeredQuestions else { return false }
        return info.question == nil || info.question?.id == answeredID
    }

    /// Whether an answer from here to what `info` asks is on its way. It still is when the daemon has
    /// taken the `question` back already: its `agent` event can come before its reply.
    public func isSending(to info: AgentInfo) -> Bool {
        guard case .sending(let id) = phase, info.holdsPickerQuestion else { return false }
        return info.question == nil || info.question?.id == id
    }

    /// How `info`'s picker question may be answered right now, with everything this tracker knows about
    /// it; nil unless it holds one. Call `sync(with:)` first. What every surface draws from.
    public func policy(for info: AgentInfo, canAnswer: Bool) -> AgentAnswerPolicy? {
        info.answerPolicy(canAnswer: canAnswer, answered: isAnswered(info), sending: isSending(to: info),
                          refused: refusedWays(for: info.question?.id))
    }

    /// Forgets everything (the surface now shows another agent).
    public mutating func reset() {
        self = AgentAnswerTracker()
    }
}
