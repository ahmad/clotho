import ClothoFake
import Darwin
import Foundation
import XCTest
@testable import ClothoKit

/// Antigravity's picker questions (feature `agent.answer`, clothod 0.1.40), without a daemon: the
/// agent's `question`, the one rule (`holdsPickerQuestion`) and what follows from it, the answer policy,
/// the failures' words, the tracker, the request `ClothodBackend` sends, and the fake.
final class AgentAnswerTests: XCTestCase {
    // MARK: Helpers

    static let labels = ["(Recommended) SQLite", "PostgreSQL", "Plain JSON files"]

    static func ask(_ labels: [String] = AgentAnswerTests.labels, multiSelect: Bool = false,
                    _ text: String = "Which database should the notes app use?") -> AskQuestion {
        AskQuestion(question: text, multiSelect: multiSelect, options: labels.map { AskQuestionOption(label: $0) })
    }

    /// A hook-reported Antigravity that waits with `questions`, and `question` when given.
    static func agy(questions: [AskQuestion]? = [AgentAnswerTests.ask()], question: AgentQuestion? = nil,
                    source: String? = "hook", kind: String = "antigravity") -> AgentInfo {
        AgentInfo(kind: kind, state: .waiting, source: source, message: "Which database should the notes app use?",
                  attention: true, needsUser: true, questions: questions, question: question)
    }

    static let allWays = AgentQuestion(id: "q-1", answer: ["option", "text", "skip"], options: 3)

    func decode(_ more: String) throws -> AgentInfo {
        let json = #"{"kind":"antigravity","state":"waiting","source":"hook","attention":true,"questions":[{"question":"Which?","multi_select":false,"options":[{"label":"A"},{"label":"B"}]}]"# + more + "}"
        return try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    // MARK: Decoding

    func testQuestionDecodes() throws {
        let present = try decode(#","question":{"id":"4502bbef-09dc","answer":["option","text","skip"],"options":2}"#)
        XCTAssertEqual(present.question, AgentQuestion(id: "4502bbef-09dc", answer: ["option", "text", "skip"], options: 2))
        XCTAssertEqual(present.questions?.count, 1)

        let absent = try decode("")
        XCTAssertNil(absent.question)
        XCTAssertTrue(absent.holdsPickerQuestion, "questions alone make it one")

        let viewOnly = try decode(#","question":{"id":"q","answer":[],"options":2}"#)
        XCTAssertEqual(viewOnly.question, AgentQuestion(id: "q", answer: [], options: 2))

        let bare = try decode(#","question":{"id":"q"}"#)
        XCTAssertEqual(bare.question, AgentQuestion(id: "q", answer: [], options: 0), "a missing answer is none, missing options 0")

        let unknownWay = try decode(#","question":{"id":"q","answer":["option","voice"],"options":2,"later":true}"#)
        XCTAssertEqual(unknownWay.question?.answer, ["option", "voice"], "kept as sent; the policy ignores it")

        for garbage in [#","question":"nope""#, #","question":{"id":5}"#, #","question":{"answer":["option"]}"#, #","question":[1,2]"#] {
            let agent = try decode(garbage)
            XCTAssertNil(agent.question, garbage)
            XCTAssertEqual(agent.questions?.count, 1, "the rest of the agent still decodes: \(garbage)")
        }
    }

    func testQuestionRoundTripsAndTheFeatureHasItsName() throws {
        let agent = Self.agy(question: Self.allWays)
        let again = try JSONDecoder().decode(AgentInfo.self, from: JSONEncoder().encode(agent))
        XCTAssertEqual(again.question, Self.allWays)
        XCTAssertEqual(again, agent)
        XCTAssertEqual(Hello.Feature(rawValue: "agent.answer"), .agentAnswer)
        XCTAssertEqual(Hello.Feature.agentAnswer.rawValue, "agent.answer")
    }

    // MARK: The rule

    func testHoldsPickerQuestionOnlyForAHookedAntigravityWithQuestions() {
        XCTAssertTrue(Self.agy().holdsPickerQuestion)
        XCTAssertTrue(Self.agy(question: Self.allWays).holdsPickerQuestion)
        var running = Self.agy()
        running.state = .running
        running.attention = false
        XCTAssertTrue(running.holdsPickerQuestion, "in any state, as the daemon's refusal is")

        XCTAssertFalse(Self.agy(kind: "claude").holdsPickerQuestion)
        XCTAssertFalse(Self.agy(source: "osc").holdsPickerQuestion)
        XCTAssertFalse(Self.agy(source: nil).holdsPickerQuestion)
        XCTAssertFalse(Self.agy(questions: []).holdsPickerQuestion)
        XCTAssertFalse(Self.agy(questions: nil).holdsPickerQuestion)
    }

    func testNoChoicesAndNoTypedReplyForIt() {
        let agy = Self.agy(question: Self.allWays)
        XCTAssertEqual(agy.pendingChoices, [], "a choice is typed as its label; nothing may be typed there")
        XCTAssertFalse(agy.acceptsReplies)
        XCTAssertEqual(agy.pendingQuestions.count, 1, "the questions are still there to show")
        // Its headline and notice still read as the question (text only), from `questions`.
        XCTAssertEqual(agy.headline?.contains("Which database should the notes app use?"), true)
        XCTAssertEqual(agy.result?.contains("Which database should the notes app use?"), true)
        XCTAssertTrue(AgentNotice(info: agy, machine: "devbox").body.contains("Which database should the notes app use?"))
        // A hooked Antigravity's wait text is the terminal's (`plain_text`): shown as typed.
        var plain = agy
        plain.plainText = true
        XCTAssertEqual(plain.headline, "Which database should the notes app use?")
        XCTAssertEqual(plain.pendingChoices, [])

        // Claude's fallback to the first question's labels stays.
        let claude = Self.agy(kind: "claude")
        XCTAssertEqual(claude.pendingChoices, Self.labels)
        XCTAssertTrue(claude.acceptsReplies)
        // An Antigravity that doesn't ask is replied to as before.
        XCTAssertTrue(Self.agy(questions: nil).acceptsReplies)
        // An osc-sourced one never was.
        XCTAssertFalse(Self.agy(source: "osc").acceptsReplies)
        XCTAssertEqual(Self.agy(source: "osc").pendingChoices, Self.labels)
    }

    // MARK: The policy

    func testPolicyWithAllThreeWays() throws {
        XCTAssertNil(Self.agy(kind: "claude").answerPolicy(canAnswer: true), "only for a picker question")
        XCTAssertNil(Self.agy(questions: nil).answerPolicy(canAnswer: true))

        let policy = try XCTUnwrap(Self.agy(question: Self.allWays).answerPolicy(canAnswer: true))
        XCTAssertEqual(policy.questionID, "q-1")
        XCTAssertEqual(policy.prompt, "Which database should the notes app use?")
        XCTAssertEqual(policy.questions, [Self.ask()])
        XCTAssertNil(policy.viewOnly)
        XCTAssertTrue(policy.canAnswer)
        XCTAssertNil(policy.viewOnlyText)
        XCTAssertTrue(policy.allowsWriteIn)
        XCTAssertTrue(policy.allowsSkip)
        XCTAssertEqual(policy.unlistedOptions, 0)
        XCTAssertNil(policy.moreOptionsText)
        XCTAssertEqual(policy.writeInPlaceholder, "Write-in…")
        XCTAssertEqual(policy.options.map(\.index), [1, 2, 3])
        XCTAssertEqual(policy.options.map(\.label), Self.labels)
        XCTAssertEqual(policy.options.map(\.canPick), [true, true, true])
        // "(Recommended) " becomes a tag; the words stay.
        XCTAssertEqual(policy.options.map(\.tag), ["Recommended", nil, nil])
        XCTAssertEqual(policy.options.map(\.title), ["SQLite", "PostgreSQL", "Plain JSON files"])
    }

    func testTheRecommendedTagOnlyForThePrefix() throws {
        let labels = ["(Recommended) Use (Recommended) twice", "Not (Recommended) here", "(Recommended)", "(Recommended) ", "(recommended) lower"]
        let agent = Self.agy(questions: [Self.ask(labels)], question: AgentQuestion(id: "q", answer: ["option"], options: 5))
        let options = try XCTUnwrap(agent.answerPolicy(canAnswer: true)).options
        XCTAssertEqual(options.map(\.tag), ["Recommended", nil, nil, nil, nil])
        XCTAssertEqual(options.map(\.title), ["Use (Recommended) twice", "Not (Recommended) here", "(Recommended)", "(Recommended) ", "(recommended) lower"])
        XCTAssertEqual(options.map(\.label), labels)
    }

    func testPolicyOffersOnlyTheWaysListed() throws {
        let optionOnly = try XCTUnwrap(Self.agy(question: AgentQuestion(id: "q", answer: ["option"], options: 3)).answerPolicy(canAnswer: true))
        XCTAssertNil(optionOnly.viewOnly)
        XCTAssertEqual(optionOnly.options.map(\.canPick), [true, true, true])
        XCTAssertFalse(optionOnly.allowsWriteIn)
        XCTAssertFalse(optionOnly.allowsSkip)

        let skipAndText = try XCTUnwrap(Self.agy(question: AgentQuestion(id: "q", answer: ["skip", "text"], options: 3)).answerPolicy(canAnswer: true))
        XCTAssertNil(skipAndText.viewOnly)
        XCTAssertEqual(skipAndText.options.map(\.canPick), [false, false, false])
        XCTAssertTrue(skipAndText.allowsWriteIn)
        XCTAssertTrue(skipAndText.allowsSkip)

        // A way this client doesn't know is ignored; alone it is no way at all.
        let withUnknown = try XCTUnwrap(Self.agy(question: AgentQuestion(id: "q", answer: ["voice", "skip"], options: 3)).answerPolicy(canAnswer: true))
        XCTAssertNil(withUnknown.viewOnly)
        XCTAssertTrue(withUnknown.allowsSkip)
        XCTAssertFalse(withUnknown.allowsWriteIn)
        let onlyUnknown = try XCTUnwrap(Self.agy(question: AgentQuestion(id: "q", answer: ["voice"], options: 3)).answerPolicy(canAnswer: true))
        XCTAssertEqual(onlyUnknown.viewOnly, .notAnswerable)
        XCTAssertEqual(onlyUnknown.options.map(\.canPick), [false, false, false])
    }

    func testPolicyIsViewOnly() throws {
        func nothingToPress(_ policy: AgentAnswerPolicy, _ why: String) {
            XCTAssertFalse(policy.canAnswer, why)
            XCTAssertEqual(policy.options.map(\.canPick), policy.options.map { _ in false }, why)
            XCTAssertFalse(policy.allowsWriteIn, why)
            XCTAssertFalse(policy.allowsSkip, why)
            XCTAssertEqual(policy.options.map(\.label), Self.labels, "the options are still shown: \(why)")
        }

        // No `question`: the picker isn't up yet, or this call can't be offered.
        let notOffered = try XCTUnwrap(Self.agy().answerPolicy(canAnswer: true))
        XCTAssertEqual(notOffered.viewOnly, .notOffered)
        XCTAssertNil(notOffered.questionID)
        XCTAssertEqual(notOffered.unlistedOptions, 0)
        XCTAssertEqual(notOffered.viewOnlyText, "Answer in the terminal")
        nothingToPress(notOffered, "no question")

        let none = AgentQuestion(id: "q", answer: [], options: 3)
        let multi = try XCTUnwrap(Self.agy(questions: [Self.ask(multiSelect: true)], question: none).answerPolicy(canAnswer: true))
        XCTAssertEqual(multi.viewOnly, .multiSelect)
        XCTAssertEqual(multi.questionID, "q")
        XCTAssertEqual(multi.viewOnlyText, "Answer in the terminal")
        nothingToPress(multi, "multi-select")

        let three = [Self.ask(), Self.ask(["Yes", "No"], "Add tags?"), Self.ask(["Light", "Dark"], multiSelect: true, "Which themes?")]
        let several = try XCTUnwrap(Self.agy(questions: three, question: none).answerPolicy(canAnswer: true))
        XCTAssertEqual(several.viewOnly, .severalQuestions)
        XCTAssertEqual(several.questions.count, 3)
        XCTAssertEqual(several.prompt, "Which database should the notes app use?")
        nothingToPress(several, "three questions")

        let other = try XCTUnwrap(Self.agy(question: none).answerPolicy(canAnswer: true))
        XCTAssertEqual(other.viewOnly, .notAnswerable)
        nothingToPress(other, "an empty answer for another reason")

        // Answered from here: nothing to press until Antigravity moves on, with or without `question`.
        for question in [Self.allWays, nil] {
            let answered = try XCTUnwrap(Self.agy(question: question).answerPolicy(canAnswer: true, answered: true))
            XCTAssertEqual(answered.viewOnly, .answered)
            XCTAssertEqual(answered.viewOnlyText, "Answered. Waiting for Antigravity.")
            nothingToPress(answered, "answered")
        }

        // The daemon can't take an answer.
        let tooOld = try XCTUnwrap(Self.agy(question: Self.allWays).answerPolicy(canAnswer: false))
        XCTAssertEqual(tooOld.viewOnly, .daemonTooOld)
        XCTAssertEqual(tooOld.viewOnlyText, "Answer in the terminal")
        nothingToPress(tooOld, "no agent.answer")
    }

    func testPolicyCountsTheOptionsThatAreNotListed() throws {
        let six = ["One", "Two", "Three", "Four", "Five", "Six"]
        let capped = try XCTUnwrap(Self.agy(questions: [Self.ask(six)], question: AgentQuestion(id: "q", answer: ["option", "text", "skip"], options: 8))
            .answerPolicy(canAnswer: true))
        XCTAssertEqual(capped.unlistedOptions, 2)
        XCTAssertEqual(capped.moreOptionsText, "2 more options in the terminal")
        XCTAssertEqual(capped.options.map(\.canPick), [Bool](repeating: true, count: 6))

        let one = try XCTUnwrap(Self.agy(questions: [Self.ask(six)], question: AgentQuestion(id: "q", answer: ["option"], options: 7))
            .answerPolicy(canAnswer: true))
        XCTAssertEqual(one.moreOptionsText, "1 more option in the terminal")

        // A line the picker doesn't have (its count is smaller than the list) is never a button.
        let fewer = try XCTUnwrap(Self.agy(question: AgentQuestion(id: "q", answer: ["option"], options: 2)).answerPolicy(canAnswer: true))
        XCTAssertEqual(fewer.options.map(\.canPick), [true, true, false])
        XCTAssertEqual(fewer.unlistedOptions, 0)

        // Nor one past the ninth: a single digit can't reach it.
        let eleven = (1...11).map { "Option \($0)" }
        let long = try XCTUnwrap(Self.agy(questions: [Self.ask(eleven)], question: AgentQuestion(id: "q", answer: ["option"], options: 11))
            .answerPolicy(canAnswer: true))
        XCTAssertEqual(long.options.map(\.canPick), (1...11).map { $0 <= 9 })
    }

    // MARK: Failures

    func testEveryErrorCodeHasItsFailure() {
        func failure(_ code: String, _ message: String = "the daemon's words") -> AgentAnswerFailure {
            AgentAnswerFailure(BackendError(code: code, message: message))
        }
        XCTAssertEqual(failure("stale"), .changed)
        XCTAssertEqual(failure("not_showing"), .notShowing)
        XCTAssertEqual(failure("unsupported"), .unsupported)
        XCTAssertEqual(failure("busy"), .busy)
        XCTAssertEqual(failure("question_pending"), .questionPending)
        XCTAssertEqual(failure("bad_request"), .other("the daemon's words"))
        XCTAssertEqual(failure("not_found"), .other("the daemon's words"))
        XCTAssertEqual(failure("unknown_method"), .other("the daemon's words"))
        XCTAssertEqual(failure("disconnected", ""), .other(""))
        struct Odd: LocalizedError { var errorDescription: String? { "odd" } }
        XCTAssertEqual(AgentAnswerFailure(Odd()), .other("odd"))

        let all: [AgentAnswerFailure] = [.changed, .notShowing, .unsupported, .busy, .questionPending, .other("the daemon's words"), .other(" ")]
        XCTAssertEqual(all.map(\.offersOpenPane), [true, true, true, false, true, false, false])
        // The same answer may be pressed again unless the daemon would refuse it again; only `stale` ends the question.
        XCTAssertEqual(all.map(\.canRetry), [false, true, false, true, false, true, true])
        XCTAssertEqual(all.map(\.locksQuestion), [true, false, false, false, false, false, false])
        XCTAssertTrue(AgentAnswerFailure.notShowing.message.contains("Try again"))
        for one in all {
            XCTAssertFalse(one.message.trimmingCharacters(in: .whitespaces).isEmpty, "\(one)")
        }
        XCTAssertEqual(AgentAnswerFailure.other("the daemon's words").message, "the daemon's words")
        XCTAssertTrue(AgentAnswerFailure.questionPending.message.contains("asking a question"))

        XCTAssertTrue(BackendError(code: "question_pending", message: "").isQuestionPending)
        XCTAssertFalse(BackendError(code: "stale", message: "").isQuestionPending)
    }

    // MARK: The tracker

    func testTrackerSendsOneAnswerPerQuestion() {
        let asking = Self.agy(question: Self.allWays)
        var tracker = AgentAnswerTracker()
        XCTAssertEqual(tracker.phase, .idle)
        XCTAssertFalse(tracker.isAnswered(asking))

        XCTAssertTrue(tracker.begin(questionID: "q-1", .option(1)))
        XCTAssertTrue(tracker.isSending)
        XCTAssertEqual(tracker.phase, .sending(questionID: "q-1"))
        XCTAssertFalse(tracker.begin(questionID: "q-1", .option(1)), "one at a time")
        XCTAssertFalse(tracker.begin(questionID: "q-2", .option(1)), "whatever the question")

        // A result for another question isn't this one's.
        tracker.finish(questionID: "q-2", error: nil, questions: asking.questions ?? [])
        XCTAssertTrue(tracker.isSending)

        tracker.finish(questionID: "q-1", error: nil, questions: asking.questions ?? [])
        XCTAssertEqual(tracker.phase, .idle)
        XCTAssertNil(tracker.failure)
        XCTAssertTrue(tracker.isAnswered(asking), "before the daemon's event takes `question` away")
        XCTAssertFalse(tracker.begin(questionID: "q-1", .option(1)), "answered: no second answer")

        // The daemon's event: `question` is gone, `questions` stay.
        let answered = Self.agy()
        tracker.sync(with: answered)
        XCTAssertTrue(tracker.isAnswered(answered))
        XCTAssertEqual(answered.answerPolicy(canAnswer: true, answered: tracker.isAnswered(answered))?.viewOnly, .answered)
        XCTAssertFalse(tracker.begin(questionID: "q-1", .option(1)))
    }

    func testTrackerForgetsWhenTheQuestionChanges() {
        let asking = Self.agy(question: Self.allWays)
        func answeredTracker() -> AgentAnswerTracker {
            var tracker = AgentAnswerTracker()
            XCTAssertTrue(tracker.begin(questionID: "q-1", .option(1)))
            tracker.finish(questionID: "q-1", error: nil, questions: asking.questions ?? [])
            return tracker
        }

        // Other questions.
        var tracker = answeredTracker()
        let next = Self.agy(questions: [Self.ask(["Yes", "No"], "Add tags?")], question: AgentQuestion(id: "q-2", answer: ["option"], options: 2))
        XCTAssertFalse(tracker.isAnswered(next), "even before a sync")
        tracker.sync(with: next)
        XCTAssertFalse(tracker.isAnswered(next))
        XCTAssertTrue(tracker.begin(questionID: "q-2", .option(1)))

        // The same words asked again, by a new call.
        tracker = answeredTracker()
        let again = Self.agy(question: AgentQuestion(id: "q-9", answer: ["option", "text", "skip"], options: 3))
        XCTAssertFalse(tracker.isAnswered(again))
        tracker.sync(with: again)
        XCTAssertFalse(tracker.isAnswered(again))
        XCTAssertTrue(tracker.begin(questionID: "q-9", .option(1)))

        // Antigravity moved on: no questions, then the agent gone.
        tracker = answeredTracker()
        tracker.sync(with: Self.agy(questions: nil))
        XCTAssertFalse(tracker.isAnswered(Self.agy()), "the mark went with the questions")
        tracker = answeredTracker()
        tracker.sync(with: nil)
        XCTAssertFalse(tracker.isAnswered(Self.agy()))

        // Unchanged: still answered.
        tracker = answeredTracker()
        tracker.sync(with: asking)
        tracker.sync(with: Self.agy())
        XCTAssertTrue(tracker.isAnswered(Self.agy()))
    }

    func testTrackerAfterARefusal() {
        let asking = Self.agy(question: Self.allWays)
        let questions = asking.questions ?? []
        func refused(_ code: String, _ answer: AgentAnswer = .option(1)) -> AgentAnswerTracker {
            var tracker = AgentAnswerTracker()
            XCTAssertTrue(tracker.begin(questionID: "q-1", answer))
            tracker.finish(questionID: "q-1", error: BackendError(code: code, message: code), questions: questions)
            return tracker
        }
        let everyAnswer: [AgentAnswer] = [.option(1), .option(2), .text("Redis"), .skip]

        // busy, not_showing and anything the client doesn't know (a lost connection too): the daemon
        // marked nothing, so every way still goes when the user presses again. Nothing does it for them.
        let again: [(code: String, failure: AgentAnswerFailure)] = [
            ("busy", .busy), ("not_showing", .notShowing), ("not_found", .other("not_found")), ("disconnected", .other("disconnected")),
        ]
        for (code, failure) in again {
            for answer in everyAnswer {
                var tracker = refused(code, .text("a draft"))
                XCTAssertEqual(tracker.failure, failure, code)
                XCTAssertEqual(tracker.phase, .failed(questionID: "q-1", failure), code)
                XCTAssertFalse(tracker.isSending, "nothing is sent again on its own: \(code)")
                XCTAssertFalse(tracker.isAnswered(asking), "a refusal answers nothing: \(code)")
                XCTAssertEqual(tracker.refusedWays(for: "q-1"), [], code)
                tracker.sync(with: asking)
                XCTAssertEqual(tracker.failure, failure, "kept while the question is the same: \(code)")
                let policy = tracker.policy(for: asking, canAnswer: true)
                XCTAssertEqual(policy?.options.map(\.canPick), [true, true, true], code)
                XCTAssertEqual(policy?.canSendWriteIn, true, code)
                XCTAssertEqual(policy?.canSkip, true, code)
                XCTAssertTrue(tracker.begin(questionID: "q-1", answer), "\(code): \(answer)")
                XCTAssertNil(tracker.failure, code)
                XCTAssertFalse(tracker.begin(questionID: "q-1", answer), "one press, one send: \(code)")
                tracker.finish(questionID: "q-1", error: nil, questions: questions)
                XCTAssertTrue(tracker.isAnswered(asking), code)
            }
        }

        // unsupported from a Write-in (too long for the daemon, or bracketed paste off): only the Write-in
        // is off for that question. The options and Skip still go.
        var writeIn = refused("unsupported", .text("Redis"))
        XCTAssertEqual(writeIn.failure, .unsupported)
        XCTAssertEqual(writeIn.refusedWays(for: "q-1"), [.text])
        XCTAssertEqual(writeIn.refusedWays(for: "q-2"), [])
        XCTAssertEqual(writeIn.refusedWays(for: nil), [])
        writeIn.sync(with: asking)
        XCTAssertEqual(writeIn.refusedWays(for: "q-1"), [.text], "kept while the question is the same")
        var policy = writeIn.policy(for: asking, canAnswer: true)
        XCTAssertEqual(policy?.canAnswer, true)
        XCTAssertEqual(policy?.options.map(\.canPick), [true, true, true])
        XCTAssertEqual(policy?.allowsWriteIn, true, "the field stays in sight")
        XCTAssertEqual(policy?.canSendWriteIn, false)
        XCTAssertEqual(policy?.canSkip, true)
        XCTAssertEqual(policy?.failureText(.unsupported), "The Write-in can't be sent from here. Type it in the terminal.")
        XCTAssertEqual(policy?.failureText(.busy), AgentAnswerFailure.busy.message)
        XCTAssertFalse(writeIn.begin(questionID: "q-1", .text("Redis, again")), "the daemon would refuse it again")
        XCTAssertEqual(writeIn.failure, .unsupported, "a refused begin changes nothing")
        for answer in [AgentAnswer.option(2), .skip] {
            var tracker = writeIn
            XCTAssertTrue(tracker.begin(questionID: "q-1", answer), "\(answer)")
            XCTAssertNil(tracker.failure)
            // The Write-in stays off whatever comes of the other answer.
            tracker.finish(questionID: "q-1", error: BackendError(code: "not_showing", message: ""), questions: questions)
            XCTAssertEqual(tracker.failure, .notShowing)
            XCTAssertEqual(tracker.refusedWays(for: "q-1"), [.text])
            XCTAssertFalse(tracker.begin(questionID: "q-1", .text("Redis")))
            XCTAssertTrue(tracker.begin(questionID: "q-1", answer), "and that one may be pressed again")
            tracker.finish(questionID: "q-1", error: nil, questions: questions)
            XCTAssertTrue(tracker.isAnswered(asking))
        }
        // An option or Skip refused that way is off alone, too.
        var option = refused("unsupported", .option(3))
        XCTAssertEqual(option.refusedWays(for: "q-1"), [.option])
        policy = option.policy(for: asking, canAnswer: true)
        XCTAssertEqual(policy?.options.map(\.canPick), [false, false, false])
        XCTAssertEqual(policy?.canSendWriteIn, true)
        XCTAssertEqual(policy?.failureText(.unsupported), AgentAnswerFailure.unsupported.message)
        XCTAssertFalse(option.begin(questionID: "q-1", .option(1)))
        XCTAssertTrue(option.begin(questionID: "q-1", .skip))
        option.finish(questionID: "q-1", error: BackendError(code: "unsupported", message: ""), questions: questions)
        XCTAssertEqual(option.refusedWays(for: "q-1"), [.option, .skip])
        XCTAssertTrue(option.begin(questionID: "q-1", .text("Redis")))
        // A new call forgets the refused ways.
        let next = Self.agy(question: AgentQuestion(id: "q-2", answer: ["option", "text", "skip"], options: 3))
        writeIn.sync(with: next)
        XCTAssertNil(writeIn.failure)
        XCTAssertEqual(writeIn.refusedWays(for: "q-1"), [])
        XCTAssertEqual(writeIn.policy(for: next, canAnswer: true)?.canSendWriteIn, true)
        XCTAssertTrue(writeIn.begin(questionID: "q-2", .text("Redis")))
        // So do other questions, and none.
        var otherQuestions = refused("unsupported", .text("Redis"))
        otherQuestions.sync(with: Self.agy(questions: [Self.ask(["Yes", "No"], "Add tags?")], question: Self.allWays))
        XCTAssertEqual(otherQuestions.refusedWays(for: "q-1"), [])
        var noQuestions = refused("unsupported", .text("Redis"))
        noQuestions.sync(with: nil)
        XCTAssertEqual(noQuestions.refusedWays(for: "q-1"), [])

        // stale: the question was answered or is gone. Nothing more goes for it, whichever way.
        for answer in everyAnswer {
            var tracker = refused("stale")
            XCTAssertEqual(tracker.failure, .changed)
            XCTAssertFalse(tracker.begin(questionID: "q-1", answer), "\(answer)")
            XCTAssertEqual(tracker.failure, .changed, "a refused begin changes nothing")
            // `question` gone (answered in the terminal), the questions still shown: the failure stays.
            tracker.sync(with: Self.agy())
            XCTAssertEqual(tracker.failure, .changed)
            XCTAssertFalse(tracker.begin(questionID: "q-1", answer))
            // A new call: the failure is forgotten and that one can be answered.
            tracker.sync(with: next)
            XCTAssertNil(tracker.failure)
            XCTAssertEqual(tracker.phase, .idle)
            XCTAssertTrue(tracker.begin(questionID: "q-2", answer))
        }

        // Other questions, or none, clear a failure too.
        var changed = refused("stale")
        changed.sync(with: Self.agy(questions: [Self.ask(["Yes", "No"], "Add tags?")]))
        XCTAssertNil(changed.failure)
        var cleared = refused("not_showing")
        cleared.sync(with: Self.agy(questions: nil))
        XCTAssertNil(cleared.failure)
        var gone = refused("unsupported")
        gone.sync(with: nil)
        XCTAssertNil(gone.failure)

        var reset = refused("stale")
        reset.reset()
        XCTAssertEqual(reset, AgentAnswerTracker())
    }

    /// The daemon's `agent` event (the `question` taken back) can come before its reply to
    /// `agent.answer`: the question reads as on its way, never as "Answer in the terminal".
    func testAnAnswerOnItsWayIsShownWhenTheQuestionLeavesBeforeTheReply() throws {
        let asking = Self.agy(question: Self.allWays)
        let questions = asking.questions ?? []
        var tracker = AgentAnswerTracker()
        XCTAssertFalse(tracker.isSending(to: asking))
        XCTAssertTrue(tracker.begin(questionID: "q-1", .option(2)))
        XCTAssertTrue(tracker.isSending(to: asking))
        // Still offered: the controls stay (a surface turns them off while `isSending`).
        XCTAssertNil(tracker.policy(for: asking, canAnswer: true)?.viewOnly)

        // The event first: `question` is gone, `questions` stay.
        let taken = Self.agy()
        tracker.sync(with: taken)
        XCTAssertTrue(tracker.isSending(to: taken))
        let sending = try XCTUnwrap(tracker.policy(for: taken, canAnswer: true))
        XCTAssertEqual(sending.viewOnly, .sending)
        XCTAssertEqual(sending.viewOnlyText, "Sending your answer…")
        XCTAssertFalse(sending.canAnswer)
        XCTAssertEqual(sending.options.map(\.canPick), [false, false, false])
        XCTAssertFalse(sending.allowsWriteIn)
        XCTAssertFalse(sending.allowsSkip)

        // Then the reply.
        tracker.finish(questionID: "q-1", error: nil, questions: questions)
        XCTAssertFalse(tracker.isSending(to: taken))
        XCTAssertEqual(tracker.policy(for: taken, canAnswer: true)?.viewOnly, .answered)

        // A refusal instead (answered in the terminal in the same instant): its words, on a read-only question.
        var refused = AgentAnswerTracker()
        XCTAssertTrue(refused.begin(questionID: "q-1", .skip))
        refused.sync(with: taken)
        XCTAssertEqual(refused.policy(for: taken, canAnswer: true)?.viewOnly, .sending)
        refused.finish(questionID: "q-1", error: BackendError(code: "stale", message: ""), questions: questions)
        XCTAssertEqual(refused.policy(for: taken, canAnswer: true)?.viewOnly, .notOffered)
        XCTAssertEqual(refused.failure, .changed)

        // Not for another question, another agent, or without a send.
        var other = AgentAnswerTracker()
        XCTAssertTrue(other.begin(questionID: "q-1", .skip))
        let next = Self.agy(question: AgentQuestion(id: "q-2", answer: ["option"], options: 3))
        XCTAssertFalse(other.isSending(to: next))
        XCTAssertNil(other.policy(for: next, canAnswer: true)?.viewOnly)
        XCTAssertFalse(other.isSending(to: Self.agy(kind: "claude")))
        XCTAssertEqual(AgentAnswerTracker().policy(for: taken, canAnswer: true)?.viewOnly, .notOffered)
        XCTAssertEqual(taken.answerPolicy(canAnswer: false, sending: true)?.viewOnly, .daemonTooOld)
    }

    // MARK: The Write-in's length

    func testAWriteInStopsAtTheDaemonsLimit() {
        XCTAssertEqual(AgentAnswer.writeInLimit, 512, "clothod's TEXT_MAX")
        XCTAssertEqual(AgentAnswer.option(2).way, .option)
        XCTAssertEqual(AgentAnswer.text("x").way, .text)
        XCTAssertEqual(AgentAnswer.skip.way, .skip)

        // What fits is kept as it is, with its caret.
        let fits = String(repeating: "a", count: 512)
        XCTAssertEqual(AgentAnswer.clampedWriteIn(fits).text, fits)
        XCTAssertEqual(AgentAnswer.clampedWriteIn(fits).caret, 512)
        XCTAssertEqual(AgentAnswer.clampedWriteIn("hello", caret: 2).caret, 2)
        XCTAssertEqual(AgentAnswer.clampedWriteIn("").text, "")

        // Typed at the end: the last character doesn't go in.
        let typed = AgentAnswer.clampedWriteIn(fits + "b")
        XCTAssertEqual(typed.text, fits)
        XCTAssertEqual(typed.caret, 512)

        // Pasted in the middle: the paste's end is cut, what stood after the caret stays.
        let head = String(repeating: "a", count: 300), tail = String(repeating: "z", count: 200)
        let pasted = AgentAnswer.clampedWriteIn(head + String(repeating: "P", count: 40) + tail, caret: 340)
        XCTAssertEqual(pasted.text, head + String(repeating: "P", count: 12) + tail)
        XCTAssertEqual(pasted.caret, 312)
        XCTAssertEqual(AgentAnswer.writeInLength(pasted.text), 512)

        // The daemon counts Unicode scalars: a character of several is kept whole or not at all.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        XCTAssertEqual(family.count, 1)
        XCTAssertEqual(AgentAnswer.writeInLength(family), 5)
        let emoji = AgentAnswer.clampedWriteIn(String(repeating: "a", count: 509) + family)
        XCTAssertEqual(emoji.text, String(repeating: "a", count: 509))
        XCTAssertEqual(emoji.caret, 509)
        let accents = AgentAnswer.clampedWriteIn(String(repeating: "e\u{301}", count: 300))
        XCTAssertEqual(accents.text, String(repeating: "e\u{301}", count: 256))
        XCTAssertLessThanOrEqual(AgentAnswer.writeInLength(accents.text), 512)

        // A caret too near the start to give up enough: the rest comes off the end.
        let early = AgentAnswer.clampedWriteIn("ab" + String(repeating: "c", count: 600), caret: 2)
        XCTAssertEqual(AgentAnswer.writeInLength(early.text), 512)
        XCTAssertEqual(early.caret, 0)
        // A caret past the end is the end.
        XCTAssertEqual(AgentAnswer.clampedWriteIn(fits + "bcd", caret: 9999).text, fits)
    }

    // MARK: Notifications

    func testNoReplyActionOnItsNotification() {
        let agy = Self.agy(question: Self.allWays)
        XCTAssertNil(AlertCoordinator.notificationCategory(for: agy, canReply: true, hasRequest: false))
        XCTAssertNil(AlertCoordinator.notificationCategory(for: Self.agy(), canReply: true, hasRequest: false), "with or without `question`")
        // Unchanged for the others.
        XCTAssertEqual(AlertCoordinator.notificationCategory(for: Self.agy(kind: "claude"), canReply: true, hasRequest: false), .question)
        XCTAssertEqual(AlertCoordinator.notificationCategory(for: Self.agy(questions: nil), canReply: true, hasRequest: false), .question)
    }

    func testAPushForItCannotBeRepliedTo() {
        func push(kind: String = "antigravity", source: String? = "hook", replyable: Bool? = nil, questions: [AskQuestion]? = [AgentAnswerTests.ask()]) -> PushAlertPayload {
            PushAlertPayload(machine: "devbox", pane: 7, kind: kind, state: "waiting", timestamp: 1, needsUser: true, source: source,
                        replyable: replyable, questions: questions)
        }
        XCTAssertFalse(push().canReply)
        XCTAssertFalse(push(replyable: true).canReply, "whatever the daemon's flag says")
        XCTAssertFalse(push(source: nil).canReply, "a push without `src` is not osc-sourced")
        XCTAssertNil(push(replyable: true).category)
        // Unchanged for the others.
        XCTAssertTrue(push(questions: nil).canReply)
        XCTAssertTrue(push(questions: []).canReply)
        XCTAssertTrue(push(kind: "claude").canReply)
        XCTAssertFalse(push(kind: "claude", replyable: false).canReply)
        XCTAssertFalse(push(source: "osc").canReply)
    }

    // MARK: ClothodBackend's request

    func testClothodBackendSendsExactlyOneAnswerField() async throws {
        let daemon = AnswerScriptedDaemon()
        let backend = ClothodBackend(configuration: .init(transport: daemon, clientName: "answer-test"))
        let reader = Task { for await _ in backend.events {} }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        try await daemon.waitFor { $0.contains { $0.method == "events.subscribe" } }
        XCTAssertEqual(backend.locked({ backend.lastHello })?.features.contains(.agentAnswer), true)

        try await backend.answer(pane: 7, question: "q-1", .option(2))
        try await backend.answer(pane: 7, question: "q-2", .text("a flat file"))
        try await backend.answer(pane: 8, question: "q-3", .skip)
        let sent = daemon.calls.filter { $0.method == "agent.answer" }
        XCTAssertEqual(sent.count, 3)
        guard sent.count == 3 else { return }

        XCTAssertEqual(Set((sent[0].params ?? [:]).keys), ["pane", "question", "option"])
        XCTAssertEqual((sent[0].params?["pane"] as? NSNumber)?.uint64Value, 7)
        XCTAssertEqual(sent[0].params?["question"] as? String, "q-1")
        XCTAssertEqual(sent[0].params?["option"] as? Int, 2)

        XCTAssertEqual(Set((sent[1].params ?? [:]).keys), ["pane", "question", "text"])
        XCTAssertEqual(sent[1].params?["question"] as? String, "q-2")
        XCTAssertEqual(sent[1].params?["text"] as? String, "a flat file")

        XCTAssertEqual(Set((sent[2].params ?? [:]).keys), ["pane", "question", "skip"])
        XCTAssertEqual((sent[2].params?["pane"] as? NSNumber)?.uint64Value, 8)
        XCTAssertEqual(sent[2].params?["question"] as? String, "q-3")
        XCTAssertEqual(sent[2].params?["skip"] as? Bool, true)

        // The daemon's refusal comes back as its code.
        do {
            try await backend.answer(pane: 7, question: "refuse-not_showing", .option(1))
            XCTFail("a refusal")
        } catch {
            XCTAssertEqual((error as? BackendError)?.code, "not_showing")
            XCTAssertEqual(AgentAnswerFailure(error), .notShowing)
        }
    }

    /// A backend that doesn't implement it says so, like `decide`.
    func testABackendWithoutItThrowsUnknownMethod() async {
        do {
            try await BareAnswerBackend().answer(pane: 1, question: "q-1", .skip)
            XCTFail("a backend with no agent.answer")
        } catch {
            XCTAssertEqual((error as? BackendError)?.code, "unknown_method")
            XCTAssertEqual(AgentAnswerFailure(error), .other("this backend can't answer an agent's question"))
        }
    }

    // MARK: The fake

    func testFakeBackendRecordsAnswersAndRefusesText() async throws {
        let fake = FakeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in fake.events { collector.add(event) } }
        defer { fake.stop(); reader.cancel() }
        try await fake.start()
        let created = try await fake.createWorkspace(name: "w", spawn: SpawnOptions(command: ["/bin/sh"]))
        let pane = created.pane
        fake.setAgent(pane, Self.agy(question: Self.allWays))
        func agent() async throws -> AgentInfo? { try await fake.getState().pane(pane)?.agent }

        // Typed text is refused, as the daemon refuses it; keys alone are not text.
        do {
            try await fake.sendKeys(pane, text: "PostgreSQL", keys: ["enter"])
            XCTFail("text for a picker question")
        } catch {
            XCTAssertEqual((error as? BackendError)?.code, "question_pending")
            XCTAssertEqual((error as? BackendError)?.isQuestionPending, true)
            XCTAssertEqual(AgentAnswerFailure(error), .questionPending)
        }
        try await fake.sendKeys(pane, text: nil, keys: [])
        try await fake.sendKeys(pane, text: "", keys: [])

        // A wrong id is stale and changes nothing.
        do {
            try await fake.answer(pane: pane, question: "other", .option(1))
            XCTFail("a wrong id")
        } catch { XCTAssertEqual((error as? BackendError)?.isStale, true) }
        let untouched = try await agent()
        XCTAssertEqual(untouched?.question, Self.allWays)

        // An injected refusal is thrown as is, and changes nothing either.
        fake.answerError = BackendError(code: "busy", message: "an answer was just sent to this pane")
        do {
            try await fake.answer(pane: pane, question: "q-1", .skip)
            XCTFail("the injected refusal")
        } catch { XCTAssertEqual(AgentAnswerFailure(error), .busy) }
        let stillAsked = try await agent()
        XCTAssertEqual(stillAsked?.question, Self.allWays)
        fake.answerError = nil

        // The answer: `question` leaves the agent, `questions` stay, and an agent event says so.
        try await fake.answer(pane: pane, question: "q-1", .option(2))
        let answered = try await agent()
        XCTAssertNil(answered?.question)
        XCTAssertEqual(answered?.questions, [Self.ask()])
        XCTAssertEqual(answered?.holdsPickerQuestion, true)
        // (The events arrive on the reader's task: wait for the one after the answer.)
        func latestAgentEvent() -> AgentInfo? {
            var latest: AgentInfo?
            for event in collector.all {
                if case let .agent(id, info) = event, id == pane { latest = info }
            }
            return latest
        }
        let deadline = Date().addingTimeInterval(5)
        while latestAgentEvent()?.question != nil || latestAgentEvent() == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let lastEvent = latestAgentEvent()
        XCTAssertEqual(lastEvent?.questions, [Self.ask()], "the agent event after the answer")
        XCTAssertNil(lastEvent?.question)
        XCTAssertEqual(lastEvent, answered)

        // One answer per question.
        do {
            try await fake.answer(pane: pane, question: "q-1", .text("again"))
            XCTFail("a second answer")
        } catch { XCTAssertEqual(AgentAnswerFailure(error), .changed) }

        // Every call was recorded, refused or not.
        let answers = fake.answers
        XCTAssertEqual(answers.map(\.pane), [pane, pane, pane, pane])
        XCTAssertEqual(answers.map(\.question), ["other", "q-1", "q-1", "q-1"])
        XCTAssertEqual(answers.map(\.answer), [.option(1), .skip, .option(2), .text("again")])

        // Text is refused for as long as it has `questions`, and goes again once they are gone.
        do {
            try await fake.sendKeys(pane, text: "hello", keys: [])
            XCTFail("text while the questions are still there")
        } catch { XCTAssertEqual((error as? BackendError)?.isQuestionPending, true) }
        fake.setAgent(pane, Self.agy(questions: nil))
        try await fake.sendKeys(pane, text: "echo ok", keys: ["enter"])
    }
}

/// The least a SessionBackend can be (as ReplyOrderTests has): `answer` comes from the protocol's default.
private final class BareAnswerBackend: SessionBackend, @unchecked Sendable {
    let events = AsyncStream<SessionEvent> { $0.finish() }
    private var unsupported: BackendError { BackendError(code: "unsupported", message: "bare") }
    func start() async throws {}
    func stop() {}
    func getState() async throws -> ModelState { ModelState() }
    func createWorkspace(name: String?, spawn: SpawnOptions) async throws -> CreatedWorkspace { throw unsupported }
    func renameWorkspace(_ workspace: WorkspaceID, name: String) async throws {}
    func closeWorkspace(_ workspace: WorkspaceID) async throws {}
    func createTab(in workspace: WorkspaceID, spawn: SpawnOptions) async throws -> CreatedTab { throw unsupported }
    func renameTab(_ tab: TabID, title: String?) async throws {}
    func closeTab(_ tab: TabID) async throws {}
    func split(_ pane: PaneID, direction: Direction, ratio: Double?, spawn: SpawnOptions) async throws -> CreatedSplit { throw unsupported }
    func closePane(_ pane: PaneID) async throws {}
    func setRatio(_ split: SplitID, ratio: Double) async throws {}
    func focus(_ target: FocusTarget) async throws {}
    func subscribe(_ pane: PaneID, haveSeq: UInt64?, scrollback: Int?, viewport: Size?) async throws -> Subscription { throw unsupported }
    func unsubscribe(_ pane: PaneID) async throws {}
    func setViewport(_ pane: PaneID, _ size: Size) async throws {}
    func resize(_ pane: PaneID, _ size: Size) async throws {}
    func sendInput(_ pane: PaneID, _ bytes: Data) {}
}

/// A scripted daemon over a socket pair, as Phase4ClothoKitTests has: it records each request and
/// answers `{}`, except an `agent.answer` whose `question` is `refuse-<code>`, which gets that error.
private final class AnswerScriptedDaemon: ClothodTransport, @unchecked Sendable {
    struct Call {
        var method: String
        var params: [String: Any]?
    }

    let name = "answer-scripted"
    let maxReconnectDelay: TimeInterval = 0.2
    let heartbeatInterval: TimeInterval? = nil

    private let lock = NSLock()
    private var recorded: [Call] = []

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return recorded }

    func waitFor(timeout: TimeInterval = 5, _ condition: ([Call]) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(calls) {
            if Date() > deadline { throw BackendError(code: "timeout", message: "timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func open(progress: @escaping @Sendable (String) -> Void) throws -> ByteStream {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw BackendError(code: "io", message: "socketpair failed")
        }
        let (client, server) = (fds[0], fds[1])
        Thread { [self] in serve(server) }.start()
        return ByteStream(readFD: client, writeFD: client, onShutdown: { shutdown(client, SHUT_RDWR) })
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        func readExactly(_ count: Int) -> [UInt8]? {
            var buffer = [UInt8](repeating: 0, count: count)
            var got = 0
            while got < count {
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
                if n <= 0 { return nil }
                got += n
            }
            return buffer
        }
        func writeFrame(type: UInt8, body: Data) {
            var frame = Data(capacity: 5 + body.count)
            var size = UInt32(body.count + 1).bigEndian
            withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
            frame.append(type)
            frame.append(body)
            _ = frame.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }

        while let header = readExactly(5) {
            let length = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            guard let body = readExactly(length - 1) else { return }
            guard header[4] == 1,
                  let message = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
                  let id = message["id"],
                  let method = message["method"] as? String else { continue }
            let params = message["params"] as? [String: Any]
            lock.lock()
            recorded.append(Call(method: method, params: params))
            lock.unlock()

            var reply: [String: Any] = ["id": id, "result": [String: Any]()]
            if method == "hello" {
                reply["result"] = [
                    "protocol": 1, "daemon": "clothod", "version": "0.1.39", "instance": "answer-inst",
                    "features": ["agents", "pane.keys", "agent.answer"],
                ] as [String: Any]
            } else if method == "agent.answer", let question = params?["question"] as? String, question.hasPrefix("refuse-") {
                reply = ["id": id, "error": ["code": String(question.dropFirst("refuse-".count)), "message": "refused"]]
            }
            writeFrame(type: 1, body: try! JSONSerialization.data(withJSONObject: reply))
        }
    }
}
