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

    public init(questionID: String?, prompt: String, questions: [AskQuestion], options: [Option], allowsWriteIn: Bool,
                allowsSkip: Bool, viewOnly: ViewOnlyReason?, unlistedOptions: Int) {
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

    /// What a view-only question says in place of its controls; nil when it can be answered.
    public var viewOnlyText: String? {
        switch viewOnly {
        case nil: return nil
        case .answered?: return "Answered. Waiting for Antigravity."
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
    /// there that this client doesn't know are ignored.
    public func answerPolicy(canAnswer: Bool, answered: Bool = false) -> AgentAnswerPolicy? {
        guard holdsPickerQuestion, let questions, let first = questions.first else { return nil }
        let ways = Set(question?.answer ?? [])
        let (byOption, byText, bySkip) = (ways.contains("option"), ways.contains("text"), ways.contains("skip"))

        let viewOnly: AgentAnswerPolicy.ViewOnlyReason?
        if !canAnswer {
            viewOnly = .daemonTooOld
        } else if answered {
            viewOnly = .answered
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
                canPick: answerable && byOption && index <= 9 && index <= inPicker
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
            unlistedOptions: question == nil ? 0 : max(0, inPicker - options.count)
        )
    }
}

/// Why an answer (or a typed reply) didn't go, in the user's words. From the daemon's error codes for
/// `agent.answer` and `pane.keys`; on every one of them nothing was sent.
public enum AgentAnswerFailure: Equatable, Sendable {
    /// `stale`: the question was answered (here or in the terminal) or is gone.
    case changed
    /// `not_showing`: the picker isn't on the pane's screen right now.
    case notShowing
    /// `unsupported`: this question can't be answered that way from here.
    case unsupported
    /// `busy`: an answer went to that pane less than 500 ms ago. The only one worth trying again.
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
        case .notShowing: return "The question isn't on the Pane's screen right now. Answer it in the terminal."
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

    /// Whether the user may send the same answer again. Never done for them.
    public var canRetry: Bool { self == .busy }
}

extension BackendError {
    /// `pane.keys`' refusal of typed text while the pane's agent asks with its picker (clothod 0.1.40):
    /// "the agent is asking a question", not a failure to retry.
    public var isQuestionPending: Bool { code == "question_pending" }
}

/// What one surface knows about answering one agent's picker question: whether an answer is on its way,
/// how the last one failed, and which questions it already answered. One answer per question: after a
/// send nothing more goes for that id, except after `busy`, and then only when the user asks again.
/// Nothing here retries. (The 0.5 s settle before a new question takes an answer is `DecisionGuard`'s,
/// keyed by the question id.)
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

    /// Call before sending an answer for `questionID`; send only when this returns true. False while an
    /// answer is on its way, for a question already answered from here, and after a refusal for the
    /// same question unless it was `busy`.
    @discardableResult
    public mutating func begin(questionID: String) -> Bool {
        switch phase {
        case .sending:
            return false
        case .failed(let failedID, let failure) where failedID == questionID && !failure.canRetry:
            return false
        case .idle, .failed:
            break
        }
        if answeredID == questionID { return false }
        phase = .sending(questionID: questionID)
        failedQuestions = nil
        return true
    }

    /// Records how the answer begun for `questionID` ended. `questions` are the agent's when it was sent:
    /// with no error they are remembered as answered (`isAnswered`). Ignored unless that answer is the
    /// one on its way.
    public mutating func finish(questionID: String, error: Error?, questions: [AskQuestion]) {
        guard phase == .sending(questionID: questionID) else { return }
        if let error {
            phase = .failed(questionID: questionID, AgentAnswerFailure(error))
            failedQuestions = questions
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
    }

    /// Whether what `info` asks now was answered from here (so its policy is `.answered`, with nothing
    /// to press, until Antigravity moves on).
    public func isAnswered(_ info: AgentInfo) -> Bool {
        guard let answeredID, let answeredQuestions, info.holdsPickerQuestion, info.questions == answeredQuestions else { return false }
        return info.question == nil || info.question?.id == answeredID
    }

    /// Forgets everything (the surface now shows another agent).
    public mutating func reset() {
        self = AgentAnswerTracker()
    }
}
