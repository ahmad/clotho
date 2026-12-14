import ClothoFake
import Darwin
import Foundation
import XCTest
@testable import ClothoKit

/// Antigravity's picker answered one question at a time (feature `agent.answer.steps`, clothod 0.1.41),
/// without a daemon: `question.count` and `question.step` on the wire, the request `ClothodBackend`
/// sends, the policy for each step, the tracker keyed by question and index, the one retry after
/// `busy`, the Write-in as the daemon cleans it, and the fake's step rules. 0.1.40's path is
/// AgentAnswerTests', which must pass unchanged.
final class AgentAnswerStepsTests: XCTestCase {
    typealias Step = AgentQuestion.Step

    // MARK: Helpers

    static func ask(_ text: String, _ labels: [String] = ["Alpha", "Beta", "Gamma"], multi: Bool = false) -> AskQuestion {
        AskQuestion(question: text, multiSelect: multi, options: labels.map { AskQuestionOption(label: $0) })
    }

    /// A call of two questions: a single-select one, then a multi-select one.
    static let two = [ask("Which database?", ["(Recommended) SQLite", "PostgreSQL", "Plain JSON files"]),
                      ask("Which languages?", ["Swift", "Rust", "Go"], multi: true)]

    static func single(_ index: Int = 1, options: Int = 3, _ answer: [String] = ["option", "text", "skip"]) -> Step {
        Step(index: index, multi: false, options: options, answer: answer)
    }

    static func multi(_ index: Int = 2, options: Int = 3, _ answer: [String] = ["options", "skip"]) -> Step {
        Step(index: index, multi: true, options: options, answer: answer)
    }

    /// A hook-reported Antigravity that waits on a call of `questions`, with its `question` when `offered`.
    /// The question's 0.1.40 `answer` is always empty, as clothod sends it for several questions and
    /// multi-select: with steps it must be ignored.
    static func agy(_ questions: [AskQuestion] = AgentAnswerStepsTests.two, count: Int? = nil, step: Step?, offered: Bool = true,
                    id: String = "q-1", legacyAnswer: [String] = []) -> AgentInfo {
        let question = offered ? AgentQuestion(id: id, answer: legacyAnswer, options: questions.first?.options.count ?? 0,
                                               count: count ?? questions.count, step: step) : nil
        return AgentAnswerTests.agy(questions: questions, question: question)
    }

    func policy(_ info: AgentInfo, _ known: AgentAnswerPolicy.Known = .init(), canAnswer: Bool = true,
                file: StaticString = #filePath, line: UInt = #line) throws -> AgentAnswerPolicy {
        try XCTUnwrap(info.answerPolicy(canAnswer: canAnswer, steps: true, known: known), file: file, line: line)
    }

    func decodeQuestion(_ json: String) throws -> AgentQuestion? {
        let agent = #"{"kind":"antigravity","state":"waiting","source":"hook","questions":[{"question":"Which?","multi_select":false,"options":[{"label":"A"}]}],"question":"# + json + "}"
        return try JSONDecoder().decode(AgentInfo.self, from: Data(agent.utf8)).question
    }

    // MARK: The wire

    func testTheProtocolsExampleDecodes() throws {
        let example = #"{"id": "cd497527-e640-477f-904b-3d0e9842ba33", "answer": [], "options": 3, "count": 2, "step": {"index": 1, "multi": false, "options": 3, "answer": ["option", "text", "skip"]}}"#
        let question = try XCTUnwrap(try decodeQuestion(example))
        XCTAssertEqual(question, AgentQuestion(id: "cd497527-e640-477f-904b-3d0e9842ba33", answer: [], options: 3, count: 2,
                                               step: Step(index: 1, multi: false, options: 3, answer: ["option", "text", "skip"])))
        // It round-trips.
        let again = try JSONDecoder().decode(AgentQuestion.self, from: JSONEncoder().encode(question))
        XCTAssertEqual(again, question)
        XCTAssertEqual(Hello.Feature(rawValue: "agent.answer.steps"), .agentAnswerSteps)
        XCTAssertEqual(Hello.Feature.agentAnswerSteps.rawValue, "agent.answer.steps")
    }

    func testAMissingOrMalformedStepOrCountIsNil() throws {
        // 0.1.40's question: neither.
        let old = try XCTUnwrap(try decodeQuestion(#"{"id":"q","answer":["option"],"options":2}"#))
        XCTAssertEqual(old, AgentQuestion(id: "q", answer: ["option"], options: 2))
        XCTAssertNil(old.count)
        XCTAssertNil(old.step)

        // A step with its index alone: the rest has defaults.
        let bare = try XCTUnwrap(try decodeQuestion(#"{"id":"q","count":3,"step":{"index":2}}"#))
        XCTAssertEqual(bare.count, 3)
        XCTAssertEqual(bare.step, Step(index: 2, multi: false, options: 0, answer: []))

        // A malformed step or count is nil; the question itself is kept, with everything else.
        for (json, why) in [
            (#"{"id":"q","answer":["option"],"options":2,"count":2,"step":{"multi":true}}"#, "no index"),
            (#"{"id":"q","answer":["option"],"options":2,"count":2,"step":{"index":"1"}}"#, "a string index"),
            (#"{"id":"q","answer":["option"],"options":2,"count":2,"step":{"index":1,"answer":"option"}}"#, "a string answer"),
            (#"{"id":"q","answer":["option"],"options":2,"count":2,"step":"page 1"}"#, "not an object"),
            (#"{"id":"q","answer":["option"],"options":2,"count":2,"step":[1]}"#, "a list"),
        ] {
            let question = try XCTUnwrap(try decodeQuestion(json), why)
            XCTAssertNil(question.step, why)
            XCTAssertEqual(question.count, 2, why)
            XCTAssertEqual(question.answer, ["option"], why)
            XCTAssertEqual(question.options, 2, why)
        }
        let badCount = try XCTUnwrap(try decodeQuestion(#"{"id":"q","count":"two","step":{"index":1}}"#))
        XCTAssertNil(badCount.count)
        XCTAssertEqual(badCount.step?.index, 1)
        // A missing count reads as nil (the policy counts the questions listed).
        let noCount = try XCTUnwrap(try decodeQuestion(#"{"id":"q","step":{"index":1,"options":1,"answer":["skip"]}}"#))
        XCTAssertNil(noCount.count)
        XCTAssertEqual(noCount.step?.answer, ["skip"])
    }

    // MARK: ClothodBackend's request

    func testClothodBackendSendsTheIndexAndSortedOptions() async throws {
        let daemon = StepsScriptedDaemon()
        let backend = ClothodBackend(configuration: .init(transport: daemon, clientName: "answer-steps-test"))
        let reader = Task { for await _ in backend.events {} }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        try await daemon.waitFor { $0.contains { $0.method == "events.subscribe" } }
        XCTAssertEqual(backend.locked({ backend.lastHello })?.features.contains(.agentAnswerSteps), true)

        let answers: [AgentAnswer] = [.option(2), .options([3, 1]), .text("a flat file"), .skip]
        for answer in answers {
            try await backend.answer(pane: 7, question: "q-1", index: 2, answer)
            try await backend.answer(pane: 7, question: "q-1", index: nil, answer)
        }
        try await backend.answer(pane: 7, target: AgentAnswerTarget(questionID: "q-2", index: 3), .skip)
        try await backend.answer(pane: 7, question: "q-3", .option(1))

        let sent = daemon.calls.filter { $0.method == "agent.answer" }
        XCTAssertEqual(sent.count, 10)
        guard sent.count == 10 else { return }
        let fields = ["option", "options", "text", "skip"]
        for (offset, field) in fields.enumerated() {
            let withIndex = sent[offset * 2].params ?? [:], without = sent[offset * 2 + 1].params ?? [:]
            XCTAssertEqual(Set(withIndex.keys), ["pane", "question", "index", field], field)
            XCTAssertEqual(withIndex["index"] as? Int, 2, field)
            XCTAssertEqual(withIndex["question"] as? String, "q-1", field)
            XCTAssertEqual((withIndex["pane"] as? NSNumber)?.uint64Value, 7, field)
            XCTAssertEqual(Set(without.keys), ["pane", "question", field], "no index unless given: \(field)")
        }
        XCTAssertEqual(sent[0].params?["option"] as? Int, 2)
        XCTAssertEqual(sent[2].params?["options"] as? [Int], [1, 3], "sorted, as the picker numbers them")
        XCTAssertEqual(sent[3].params?["options"] as? [Int], [1, 3])
        XCTAssertEqual(sent[4].params?["text"] as? String, "a flat file")
        XCTAssertEqual(sent[6].params?["skip"] as? Bool, true)
        XCTAssertEqual(Set((sent[8].params ?? [:]).keys), ["pane", "question", "index", "skip"])
        XCTAssertEqual(sent[8].params?["question"] as? String, "q-2")
        XCTAssertEqual(sent[8].params?["index"] as? Int, 3)
        XCTAssertEqual(Set((sent[9].params ?? [:]).keys), ["pane", "question", "option"], "0.1.40's request as it was")
    }

    func testTheTargetsSettleID() {
        XCTAssertEqual(AgentAnswerTarget(questionID: "q-1").settleID, "answer:q-1", "0.1.40's key")
        XCTAssertEqual(AgentAnswerTarget(questionID: "q-1", index: 2).settleID, "answer:q-1#2")
        XCTAssertNotEqual(AgentAnswerTarget(questionID: "q-1", index: 1), AgentAnswerTarget(questionID: "q-1", index: 2))
        XCTAssertEqual(AgentAnswer.options([1, 2]).way, .options)
        XCTAssertEqual(AgentAnswer.Way(rawValue: "options"), .options)
    }

    // MARK: The policy, by `step.answer`

    func testASingleSelectStep() throws {
        // `question.answer` is [] (0.1.40's word for several questions): ignored.
        let info = Self.agy(step: Self.single(1))
        let p = try policy(info)
        XCTAssertNil(p.viewOnly)
        XCTAssertTrue(p.canAnswer)
        XCTAssertEqual(p.questionID, "q-1")
        XCTAssertEqual(p.target, AgentAnswerTarget(questionID: "q-1", index: 1))
        XCTAssertEqual(p.stepIndex, 1)
        XCTAssertEqual(p.questionCount, 2)
        XCTAssertEqual(p.positionText, "Question 1 of 2")
        XCTAssertFalse(p.isMultiSelect)
        XCTAssertEqual(p.prompt, "Which database?")
        XCTAssertEqual(p.questions, Self.two)
        XCTAssertEqual(p.options.map(\.title), ["SQLite", "PostgreSQL", "Plain JSON files"])
        XCTAssertEqual(p.options.map(\.tag), ["Recommended", nil, nil])
        XCTAssertEqual(p.options.map(\.canPick), [true, true, true])
        XCTAssertTrue(p.allowsWriteIn)
        XCTAssertTrue(p.canSendWriteIn)
        XCTAssertTrue(p.allowsSkip)
        XCTAssertFalse(p.allowsSubmit)
        XCTAssertFalse(p.canSubmit)
        XCTAssertFalse(p.submitsAll)
        XCTAssertNil(p.submitsAllText)
        XCTAssertEqual(p.submitTitle, "Submit")
        XCTAssertFalse(p.optionsReadOnly)
        XCTAssertNil(p.skipOnlyText)
        XCTAssertNil(p.writeInTerminalText)
        XCTAssertFalse(p.answersInTerminal)
        XCTAssertEqual(p.unlistedOptions, 0)
        XCTAssertNil(p.viewOnlyText)
    }

    func testAMultiSelectStepOnTheLastQuestion() throws {
        let p = try policy(Self.agy(step: Self.multi(2)))
        XCTAssertNil(p.viewOnly)
        XCTAssertEqual(p.target, AgentAnswerTarget(questionID: "q-1", index: 2))
        XCTAssertEqual(p.positionText, "Question 2 of 2")
        XCTAssertTrue(p.isMultiSelect)
        XCTAssertEqual(p.prompt, "Which languages?")
        XCTAssertEqual(p.options.map(\.label), ["Swift", "Rust", "Go"])
        XCTAssertEqual(p.options.map(\.canPick), [true, true, true], "each may be checked")
        XCTAssertTrue(p.allowsSubmit)
        XCTAssertTrue(p.canSubmit)
        XCTAssertTrue(p.submitsAll)
        XCTAssertEqual(p.submitTitle, "Submit All Answers")
        XCTAssertEqual(p.submitsAllText, "Last question: your answer submits all answers.")
        XCTAssertTrue(p.allowsSkip)
        XCTAssertFalse(p.allowsWriteIn, "Write-in on a multi-select page stays in the terminal")
        XCTAssertEqual(p.writeInTerminalText, "To write your own answer, type it in the terminal.")
        XCTAssertFalse(p.optionsReadOnly)
        XCTAssertNil(p.skipOnlyText)

        // `options` refused for it: the boxes and Submit stay in sight and take no press.
        let refused = try policy(Self.agy(step: Self.multi(2)), .init(refused: [.options]))
        XCTAssertEqual(refused.options.map(\.canPick), [false, false, false])
        XCTAssertTrue(refused.allowsSubmit)
        XCTAssertFalse(refused.canSubmit)
        XCTAssertTrue(refused.canSkip)
    }

    func testAMultiSelectStepThatTakesOnlySkip() throws {
        // A box already checked in the terminal, or an option line off the screen.
        let p = try policy(Self.agy(step: Self.multi(2, ["skip"])))
        XCTAssertNil(p.viewOnly, "Skip still goes")
        XCTAssertTrue(p.canAnswer)
        XCTAssertTrue(p.optionsReadOnly)
        XCTAssertEqual(p.options.map(\.canPick), [false, false, false])
        XCTAssertEqual(p.options.map(\.label), ["Swift", "Rust", "Go"], "still shown")
        XCTAssertFalse(p.allowsSubmit)
        XCTAssertTrue(p.allowsSkip)
        XCTAssertTrue(p.canSkip)
        XCTAssertEqual(p.skipOnlyText, "Finish this one in the terminal: an option is already ticked there, or the Pane is too short to show them all. Untick it there to answer here, or skip.")
        XCTAssertTrue(p.submitsAll, "skipping the last question submits the call too")
    }

    func testASingleSelectStepWithoutAWriteIn() throws {
        let nine = (1...9).map { "Option \($0)" }
        let questions = [Self.ask("Pick one", nine), Self.two[1]]
        let p = try policy(Self.agy(questions, step: Self.single(1, options: 9, ["option", "skip"])))
        XCTAssertNil(p.viewOnly)
        XCTAssertFalse(p.allowsWriteIn)
        XCTAssertEqual(p.writeInTerminalText, "To write your own answer, type it in the terminal.")
        XCTAssertEqual(p.options.map(\.canPick), [Bool](repeating: true, count: 9))
        XCTAssertFalse(p.optionsReadOnly)
    }

    func testAStepWithMoreOptionsThanListed() throws {
        let six = ["One", "Two", "Three", "Four", "Five", "Six"]
        let questions = [Self.ask("Pick one", six), Self.two[1]]
        let capped = try policy(Self.agy(questions, step: Self.single(1, options: 8, ["option", "text", "skip"])))
        XCTAssertEqual(capped.unlistedOptions, 2)
        XCTAssertEqual(capped.moreOptionsText, "2 more options in the terminal")
        XCTAssertEqual(capped.options.map(\.canPick), [Bool](repeating: true, count: 6))

        // A listed line the picker doesn't have is never a button.
        let fewer = try policy(Self.agy(step: Self.single(1, options: 2)))
        XCTAssertEqual(fewer.options.map(\.canPick), [true, true, false])
        XCTAssertEqual(fewer.unlistedOptions, 0)
    }

    func testQuestionFiveOfSixIsNotListed() throws {
        let four = (1...4).map { Self.ask("Question \($0)?") }
        let p = try policy(Self.agy(four, count: 6, step: Self.single(5)))
        XCTAssertEqual(p.viewOnly, .notListed)
        XCTAssertEqual(p.viewOnlyText, "Question 5 of 6 is in the terminal. Only the first 4 questions can be answered from here.")
        XCTAssertEqual(p.positionText, "Question 5 of 6")
        XCTAssertEqual(p.prompt, "", "no question listed to draw")
        XCTAssertEqual(p.options, [])
        XCTAssertEqual(p.unlistedOptions, 0, "no option is drawn, so none is 'more'")
        XCTAssertNil(p.moreOptionsText)
        XCTAssertTrue(p.answersInTerminal)
        XCTAssertFalse(p.allowsSkip, "even though the step lists skip")
        XCTAssertEqual(p.questions.count, 4)
        // Question 4 of 6 is still answered from here.
        XCTAssertNil(try policy(Self.agy(four, count: 6, step: Self.single(4))).viewOnly)
    }

    func testNoStepWithAndWithoutAKnownIndex() throws {
        let three = Self.two + [Self.ask("Add tags?", ["Yes", "No"])]
        let unknown = try policy(Self.agy(three, step: nil))
        XCTAssertEqual(unknown.viewOnly, .pageNotShowing)
        XCTAssertEqual(unknown.viewOnlyText, "This question is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller.")
        XCTAssertNil(unknown.target, "nothing to answer without a step")
        XCTAssertNil(unknown.stepIndex)
        XCTAssertNil(unknown.positionText)
        XCTAssertEqual(unknown.prompt, "Which database?", "question 1 when unknown")
        XCTAssertTrue(unknown.answersInTerminal)
        XCTAssertEqual(unknown.options.map(\.canPick), [false, false, false])

        let known = try policy(Self.agy(three, step: nil), .init(lastShownIndex: 2))
        XCTAssertEqual(known.viewOnly, .pageNotShowing)
        XCTAssertEqual(known.viewOnlyText, "Question 2 of 3 is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller.")
        XCTAssertEqual(known.stepIndex, 2)
        XCTAssertEqual(known.positionText, "Question 2 of 3")
        XCTAssertEqual(known.prompt, "Which languages?")
        XCTAssertTrue(known.isMultiSelect)
        XCTAssertNil(known.target)
        XCTAssertEqual(known.failureText(.busy), "The terminal was still catching up. Try again.")
        XCTAssertEqual(unknown.failureText(.busy), AgentAnswerFailure.busy.message, "no question known: the usual words")

        // A call of one question has a step always; without one it isn't offered.
        let one = try policy(Self.agy([Self.two[0]], step: nil))
        XCTAssertEqual(one.viewOnly, .notOffered)
        XCTAssertEqual(one.viewOnlyText, "Answer in the terminal")
    }

    func testAOneQuestionMultiSelectNotYetRead() throws {
        let p = try policy(Self.agy([Self.two[1]], step: Step(index: 1, multi: true, options: 3, answer: [])))
        XCTAssertEqual(p.viewOnly, .pageNotShowing)
        XCTAssertEqual(p.viewOnlyText, "This question is in the terminal. Its list isn't on the Pane's screen: finish the Write-in there or press Esc, or make the Pane taller.")
        XCTAssertNil(p.positionText)
        XCTAssertEqual(p.target, AgentAnswerTarget(questionID: "q-1", index: 1))
        XCTAssertFalse(p.submitsAll, "one question: nothing more to submit")
        // Once read: answerable.
        let read = try policy(Self.agy([Self.two[1]], step: Step(index: 1, multi: true, options: 3, answer: ["options", "skip"])))
        XCTAssertNil(read.viewOnly)
        XCTAssertEqual(read.submitTitle, "Submit")
        XCTAssertNil(read.submitsAllText)

        // A single-select step with no way is plainly not answerable from here.
        let none = try policy(Self.agy(step: Self.single(1, [])))
        XCTAssertEqual(none.viewOnly, .notAnswerable)
        XCTAssertEqual(none.viewOnlyText, "This question can't be answered from here. Answer it in the terminal.")
        XCTAssertTrue(none.answersInTerminal)
    }

    func testSubmitsAllOnlyOnTheLastStepOfSeveral() throws {
        let three = Self.two + [Self.ask("Add tags?", ["Yes", "No"])]
        let steps = [Self.single(1), Self.multi(2), Self.single(3, options: 2)]
        XCTAssertEqual(try steps.map { try policy(Self.agy(three, step: $0)).submitsAll }, [false, false, true])
        XCTAssertEqual(try steps.map { try policy(Self.agy(three, step: $0)).submitTitle }, ["Submit", "Submit", "Submit All Answers"])
        XCTAssertEqual(try steps.map { try policy(Self.agy(three, step: $0)).positionText }, ["Question 1 of 3", "Question 2 of 3", "Question 3 of 3"])
        XCTAssertEqual(try policy(Self.agy(three, step: Self.single(3, options: 2))).prompt, "Add tags?")
        XCTAssertFalse(try policy(Self.agy([Self.two[0]], step: Self.single(1))).submitsAll, "one question")
    }

    func testCanPickLimits() throws {
        let eleven = (1...11).map { "Option \($0)" }
        let single = try policy(Self.agy([Self.ask("Pick", eleven), Self.two[1]], step: Self.single(1, options: 11, ["option", "skip"])))
        XCTAssertEqual(single.options.map(\.canPick), (1...11).map { $0 <= 9 }, "a single digit reaches 9 lines")
        let multi = try policy(Self.agy([Self.two[0], Self.ask("Pick", eleven, multi: true)], step: Self.multi(2, options: 11)))
        XCTAssertEqual(multi.options.map(\.canPick), (1...11).map { $0 <= 9 })
        let short = try policy(Self.agy(step: Self.multi(2, options: 2)))
        XCTAssertEqual(short.options.map(\.canPick), [true, true, false], "within the step's own count")
        // An option refused for this question takes no press.
        let refused = try policy(Self.agy(step: Self.single(1)), .init(refused: [.option]))
        XCTAssertEqual(refused.options.map(\.canPick), [false, false, false])
        XCTAssertTrue(refused.canSendWriteIn)
        XCTAssertNil(refused.viewOnly)
    }

    func testUnknownOrMisfitWayNamesAreIgnored() throws {
        let onlyUnknown = try policy(Self.agy(step: Self.single(1, ["voice"])))
        XCTAssertEqual(onlyUnknown.viewOnly, .notAnswerable)
        let withSkip = try policy(Self.agy(step: Self.single(1, ["voice", "skip"])))
        XCTAssertNil(withSkip.viewOnly)
        XCTAssertTrue(withSkip.allowsSkip)
        XCTAssertEqual(withSkip.options.map(\.canPick), [false, false, false])
        XCTAssertTrue(withSkip.optionsReadOnly)
        XCTAssertNil(withSkip.skipOnlyText, "that's for a multi-select step")

        // `option` and `text` don't fit a multi-select step, nor `options` a single-select one.
        let misfitMulti = try policy(Self.agy(step: Self.multi(2, ["option", "text"])))
        XCTAssertEqual(misfitMulti.viewOnly, .notAnswerable)
        XCTAssertFalse(misfitMulti.allowsWriteIn)
        let misfitSingle = try policy(Self.agy(step: Self.single(1, ["options"])))
        XCTAssertEqual(misfitSingle.viewOnly, .notAnswerable)
        XCTAssertFalse(misfitSingle.allowsSubmit)

        // 0.1.40's `answer` on the question says nothing with steps.
        let legacyOnly = try policy(Self.agy(step: Self.single(1, []), legacyAnswer: ["option", "text", "skip"]))
        XCTAssertEqual(legacyOnly.viewOnly, .notAnswerable)
    }

    // MARK: The policy, by reason

    func testEveryViewOnlyReason() throws {
        let asking = Self.agy(step: Self.single(1))
        let between = Self.agy(step: nil)
        let gone = Self.agy(step: nil, offered: false)

        XCTAssertEqual(try policy(asking, canAnswer: false).viewOnly, .daemonTooOld)
        XCTAssertEqual(try policy(asking, canAnswer: false).viewOnlyText, "Answer in the terminal")

        // No `question`.
        XCTAssertEqual(try policy(gone).viewOnly, .notOffered)
        XCTAssertEqual(try policy(gone, .init(sending: true)).viewOnly, .sending)
        XCTAssertEqual(try policy(gone, .init(sending: true)).viewOnlyText, "Sending your answer…")
        XCTAssertEqual(try policy(gone, .init(answered: [1, 2], lastAnswered: 2)).viewOnly, .answered)
        XCTAssertEqual(try policy(gone, .init(answered: [1, 2], lastAnswered: 2)).viewOnlyText, "All answers sent. Waiting for Antigravity.")
        let oneGone = Self.agy([Self.two[0]], step: nil, offered: false)
        XCTAssertEqual(try policy(oneGone, .init(answered: [1], lastAnswered: 1)).viewOnlyText, "Answered. Waiting for Antigravity.")

        // No `step`.
        XCTAssertEqual(try policy(between, .init(sending: true, movedOn: true)).viewOnly, .sending)
        XCTAssertEqual(try policy(between, .init(answered: [1], lastAnswered: 1, movedOn: true)).viewOnly, .movedOn)
        XCTAssertEqual(try policy(between, .init(movedOn: true)).viewOnlyText, "The question changed in the terminal. Waiting for what it shows now…")
        let awaiting = try policy(between, .init(answered: [1], lastAnswered: 1, lastShownIndex: 1))
        XCTAssertEqual(awaiting.viewOnly, .awaitingNextStep)
        XCTAssertEqual(awaiting.viewOnlyText, "Answer sent. The next question shows here once it's up in the terminal.")
        XCTAssertFalse(awaiting.answersInTerminal)
        let allSent = try policy(between, .init(answered: [1, 2], lastAnswered: 2, lastShownIndex: 2))
        XCTAssertEqual(allSent.viewOnly, .answered)
        XCTAssertEqual(allSent.viewOnlyText, "All answers sent. Waiting for Antigravity.")
        XCTAssertEqual(try policy(between).viewOnly, .pageNotShowing)

        // With a `step`.
        XCTAssertEqual(try policy(asking, .init(movedOn: true)).viewOnly, .movedOn)
        XCTAssertFalse(try policy(asking, .init(movedOn: true)).answersInTerminal)
        let back = try policy(asking, .init(answered: [1], lastShownIndex: 1))
        XCTAssertEqual(back.viewOnly, .answeredFromHere)
        XCTAssertEqual(back.viewOnlyText, "You already answered question 1 from here. To change it, use the terminal.")
        XCTAssertTrue(back.answersInTerminal)
        XCTAssertEqual(back.options.map(\.canPick), [false, false, false])
        // Just answered and still showing (our reply came before the daemon's event).
        XCTAssertEqual(try policy(asking, .init(answered: [1], lastAnswered: 1, lastShownIndex: 1)).viewOnly, .awaitingNextStep)
        XCTAssertEqual(try policy(Self.agy(step: Self.multi(2)), .init(answered: [1, 2], lastAnswered: 2, lastShownIndex: 2)).viewOnly, .answered)
        // Sending with the step still showing: the controls stay (a surface turns them off while sending).
        XCTAssertNil(try policy(asking, .init(sending: true)).viewOnly)
    }

    /// 0.1.40's policy is what a daemon without `agent.answer.steps` gets, whatever the inputs.
    func testWithoutStepsThePolicyIsTodays() {
        let agents: [AgentInfo] = [
            AgentAnswerTests.agy(question: AgentAnswerTests.allWays),
            AgentAnswerTests.agy(),
            AgentAnswerTests.agy(question: AgentQuestion(id: "q", answer: ["option"], options: 8)),
            AgentAnswerTests.agy(questions: [AgentAnswerTests.ask(multiSelect: true)], question: AgentQuestion(id: "q")),
            AgentAnswerTests.agy(questions: Self.two, question: AgentQuestion(id: "q")),
            Self.agy(step: Self.single(1)),
            Self.agy(step: Self.multi(2)),
            Self.agy(step: nil),
            AgentAnswerTests.agy(kind: "claude"),
        ]
        let knowns: [AgentAnswerPolicy.Known] = [
            .init(), .init(answered: [1]), .init(sending: true), .init(refused: [.text]),
            .init(answered: [1], sending: true, refused: [.option, .skip]),
        ]
        for agent in agents {
            for canAnswer in [true, false] {
                for known in knowns {
                    XCTAssertEqual(agent.answerPolicy(canAnswer: canAnswer, steps: false, known: known),
                                   agent.answerPolicy(canAnswer: canAnswer, answered: !known.answered.isEmpty, sending: known.sending,
                                                      refused: known.refused),
                                   "\(agent.question.debugDescription) \(known)")
                }
            }
        }
        // A tracker without steps is its old self too.
        var tracker = AgentAnswerTracker()
        let asking = Self.agy(step: Self.single(1))
        tracker.sync(with: asking)
        XCTAssertEqual(tracker.policy(for: asking, canAnswer: true, steps: false), tracker.policy(for: asking, canAnswer: true))
        XCTAssertEqual(tracker.policy(for: asking, canAnswer: true, steps: false)?.viewOnly, .severalQuestions)
        // Its words are 0.1.40's.
        let legacy = AgentAnswerTests.agy(questions: Self.two, question: AgentQuestion(id: "q")).answerPolicy(canAnswer: true)
        XCTAssertEqual(legacy?.viewOnlyText, "Answer in the terminal")
        XCTAssertEqual(legacy?.failureText(.busy), AgentAnswerFailure.busy.message)
        XCTAssertNil(legacy?.positionText)
        XCTAssertNil(legacy?.target)
        XCTAssertNil(legacy?.writeInTerminalText)
    }

    // MARK: The tracker

    func testTheNextStepCanBeginAfterOneWasAnswered() throws {
        let s1 = Self.agy(step: Self.single(1)), between = Self.agy(step: nil), s2 = Self.agy(step: Self.multi(2))
        let questions = Self.two
        let first = AgentAnswerTarget(questionID: "q-1", index: 1), second = AgentAnswerTarget(questionID: "q-1", index: 2)
        var tracker = AgentAnswerTracker()
        tracker.sync(with: s1)
        XCTAssertEqual(tracker.policy(for: s1, canAnswer: true, steps: true)?.target, first)
        XCTAssertTrue(tracker.begin(first, .option(2)))
        XCTAssertFalse(tracker.begin(first, .option(2)), "one at a time")
        XCTAssertFalse(tracker.begin(second, .skip), "whatever the question")
        tracker.finish(second, error: nil, questions: questions)
        XCTAssertTrue(tracker.isSending, "a result for another question isn't this one's")
        tracker.finish(first, error: nil, questions: questions)
        XCTAssertFalse(tracker.isSending)
        XCTAssertFalse(tracker.begin(first, .option(1)), "answered: no second answer")
        XCTAssertEqual(tracker.known(for: s1).answered, [1])
        XCTAssertEqual(tracker.policy(for: s1, canAnswer: true, steps: true)?.viewOnly, .awaitingNextStep)

        // The picker moves: no page for a moment, then question 2.
        tracker.sync(with: between)
        XCTAssertEqual(tracker.policy(for: between, canAnswer: true, steps: true)?.viewOnly, .awaitingNextStep)
        tracker.sync(with: s2)
        let p2 = try XCTUnwrap(tracker.policy(for: s2, canAnswer: true, steps: true))
        XCTAssertNil(p2.viewOnly)
        XCTAssertEqual(p2.target, second)
        XCTAssertTrue(tracker.begin(second, .options([3, 1])))
        tracker.finish(second, error: nil, questions: questions)
        XCTAssertEqual(tracker.policy(for: s2, canAnswer: true, steps: true)?.viewOnly, .answered)
        XCTAssertEqual(tracker.policy(for: s2, canAnswer: true, steps: true)?.viewOnlyText, "All answers sent. Waiting for Antigravity.")
        XCTAssertEqual(tracker.known(for: s2).answered, [1, 2])

        // A new call starts over.
        let next = Self.agy(step: Self.single(1), id: "q-2")
        tracker.sync(with: next)
        XCTAssertEqual(tracker.known(for: next), AgentAnswerPolicy.Known(lastShownIndex: 1))
        XCTAssertTrue(tracker.begin(AgentAnswerTarget(questionID: "q-2", index: 1), .skip))
    }

    func testAnAnsweredQuestionShownAgainReadsAsAnsweredFromHere() throws {
        let s1 = Self.agy(step: Self.single(1)), between = Self.agy(step: nil), s2 = Self.agy(step: Self.multi(2))
        let first = AgentAnswerTarget(questionID: "q-1", index: 1)
        var tracker = AgentAnswerTracker()
        tracker.sync(with: s1)
        XCTAssertTrue(tracker.begin(first, .option(1)))
        tracker.finish(first, error: nil, questions: Self.two)
        tracker.sync(with: s2)
        XCTAssertNil(tracker.policy(for: s2, canAnswer: true, steps: true)?.viewOnly)
        // `←` in the terminal.
        tracker.sync(with: s1)
        let back = try XCTUnwrap(tracker.policy(for: s1, canAnswer: true, steps: true))
        XCTAssertEqual(back.viewOnly, .answeredFromHere)
        XCTAssertEqual(back.viewOnlyText, "You already answered question 1 from here. To change it, use the terminal.")
        XCTAssertFalse(tracker.begin(first, .option(2)))
        // Question 2's list leaves the screen (the Write-in field opened there): its page isn't showing.
        tracker.sync(with: s2)
        tracker.sync(with: between)
        let away = try XCTUnwrap(tracker.policy(for: between, canAnswer: true, steps: true))
        XCTAssertEqual(away.viewOnly, .pageNotShowing)
        XCTAssertEqual(away.positionText, "Question 2 of 2")
        XCTAssertEqual(away.prompt, "Which languages?")
    }

    func testAFailureAndARefusalClearOnANewStepIndex() throws {
        let s1 = Self.agy(step: Self.single(1)), between = Self.agy(step: nil), s2 = Self.agy(step: Self.multi(2))
        let first = AgentAnswerTarget(questionID: "q-1", index: 1)
        var tracker = AgentAnswerTracker()
        tracker.sync(with: s1)
        XCTAssertTrue(tracker.begin(first, .text("Redis")))
        tracker.finish(first, error: BackendError(code: "unsupported", message: ""), questions: Self.two)
        XCTAssertEqual(tracker.failure, .unsupported)
        XCTAssertEqual(tracker.refusedWays(for: first), [.text])
        XCTAssertEqual(tracker.refusedWays(for: AgentAnswerTarget(questionID: "q-1", index: 2)), [])
        let refused = try XCTUnwrap(tracker.policy(for: s1, canAnswer: true, steps: true))
        XCTAssertFalse(refused.canSendWriteIn)
        XCTAssertEqual(refused.options.map(\.canPick), [true, true, true])
        XCTAssertFalse(tracker.begin(first, .text("Redis, again")))
        XCTAssertTrue(tracker.begin(first, .option(1)))
        tracker.finish(first, error: BackendError(code: "busy", message: ""), questions: Self.two)
        XCTAssertEqual(tracker.failure, .busy)
        XCTAssertEqual(tracker.policy(for: s1, canAnswer: true, steps: true)?.failureText(.busy), "The terminal was still catching up. Try again.")

        // The same step, or none: both stay.
        tracker.sync(with: s1)
        tracker.sync(with: between)
        XCTAssertEqual(tracker.failure, .busy)
        XCTAssertEqual(tracker.refusedWays(for: first), [.text])
        // Another question shows: both go.
        tracker.sync(with: s2)
        XCTAssertNil(tracker.failure)
        XCTAssertEqual(tracker.phase, .idle)
        XCTAssertEqual(tracker.refusedWays(for: first), [])
        XCTAssertEqual(tracker.refusedWays(for: "q-1"), [])
        XCTAssertTrue(tracker.begin(AgentAnswerTarget(questionID: "q-1", index: 2), .options([1])))
    }

    func testStaleWithAnIndexIsMovedOnUntilTheQuestionChanges() throws {
        let s1 = Self.agy(step: Self.single(1)), s2 = Self.agy(step: Self.multi(2))
        let first = AgentAnswerTarget(questionID: "q-1", index: 1)
        var tracker = AgentAnswerTracker()
        tracker.sync(with: s1)
        XCTAssertTrue(tracker.begin(first, .option(1)))
        tracker.finish(first, error: BackendError(code: "stale", message: ""), questions: Self.two)
        XCTAssertNil(tracker.failure, "no failure: the page moved on")
        XCTAssertEqual(tracker.phase, .idle)
        let moved = try XCTUnwrap(tracker.policy(for: s1, canAnswer: true, steps: true))
        XCTAssertEqual(moved.viewOnly, .movedOn)
        XCTAssertEqual(moved.viewOnlyText, "The question changed in the terminal. Waiting for what it shows now…")
        XCTAssertFalse(tracker.begin(first, .option(1)))
        XCTAssertFalse(tracker.begin(AgentAnswerTarget(questionID: "q-1", index: 2), .skip), "nothing goes meanwhile")
        tracker.sync(with: s1)
        XCTAssertEqual(tracker.policy(for: s1, canAnswer: true, steps: true)?.viewOnly, .movedOn, "the same question")
        XCTAssertFalse(tracker.known(for: s1).answered.contains(1), "nothing was answered")
        // The event with the page that shows now.
        tracker.sync(with: s2)
        XCTAssertNil(tracker.policy(for: s2, canAnswer: true, steps: true)?.viewOnly)
        XCTAssertTrue(tracker.begin(AgentAnswerTarget(questionID: "q-1", index: 2), .skip))

        // The event before the reply: the new page is already there, so nothing waits.
        var early = AgentAnswerTracker()
        early.sync(with: s1)
        XCTAssertTrue(early.begin(first, .option(1)))
        early.sync(with: s2)
        early.finish(first, error: BackendError(code: "stale", message: ""), questions: Self.two)
        XCTAssertNil(early.policy(for: s2, canAnswer: true, steps: true)?.viewOnly)
        XCTAssertNil(early.failure)
    }

    func testStaleWithoutAnIndexStillLocks() {
        let one = Self.agy([Self.two[0]], step: Self.single(1))
        var tracker = AgentAnswerTracker()
        tracker.sync(with: one)
        XCTAssertTrue(tracker.begin(AgentAnswerTarget(questionID: "q-1"), .option(1)))
        tracker.finish(AgentAnswerTarget(questionID: "q-1"), error: BackendError(code: "stale", message: ""), questions: [Self.two[0]])
        XCTAssertEqual(tracker.failure, .changed)
        XCTAssertFalse(tracker.begin(AgentAnswerTarget(questionID: "q-1"), .skip))
        XCTAssertFalse(tracker.begin(AgentAnswerTarget(questionID: "q-1", index: 1), .skip), "the question is over")
        XCTAssertFalse(tracker.known(for: one).movedOn)
    }

    func testSendingSurvivesTheStepLeavingBeforeTheReply() throws {
        let s1 = Self.agy(step: Self.single(1)), between = Self.agy(step: nil)
        let first = AgentAnswerTarget(questionID: "q-1", index: 1)
        var tracker = AgentAnswerTracker()
        tracker.sync(with: s1)
        XCTAssertTrue(tracker.begin(first, .option(2)))
        tracker.sync(with: between)
        XCTAssertTrue(tracker.isSending(to: between))
        let sending = try XCTUnwrap(tracker.policy(for: between, canAnswer: true, steps: true))
        XCTAssertEqual(sending.viewOnly, .sending)
        XCTAssertEqual(sending.viewOnlyText, "Sending your answer…")
        tracker.finish(first, error: nil, questions: Self.two)
        XCTAssertEqual(tracker.policy(for: between, canAnswer: true, steps: true)?.viewOnly, .awaitingNextStep)

        // A call of one question: the daemon takes `question` back, then the reply.
        let one = Self.agy([Self.two[0]], step: Self.single(1)), taken = Self.agy([Self.two[0]], step: nil, offered: false)
        var single = AgentAnswerTracker()
        single.sync(with: one)
        XCTAssertTrue(single.begin(first, .skip))
        single.sync(with: taken)
        XCTAssertEqual(single.policy(for: taken, canAnswer: true, steps: true)?.viewOnly, .sending)
        single.finish(first, error: nil, questions: [Self.two[0]])
        XCTAssertEqual(single.policy(for: taken, canAnswer: true, steps: true)?.viewOnly, .answered)
        XCTAssertEqual(single.policy(for: taken, canAnswer: true, steps: true)?.viewOnlyText, "Answered. Waiting for Antigravity.")
        XCTAssertTrue(single.isAnswered(taken), "0.1.40's meaning: its question 1 was answered")
    }

    // MARK: The one retry after `busy`

    func testBusyIsRetriedOnceOnlyWhenAsked() async throws {
        let fake = FakeBackend()
        let reader = Task { for await _ in fake.events {} }
        defer { fake.stop(); reader.cancel() }
        try await fake.start()
        let pane = try await fake.createWorkspace(name: "w", spawn: SpawnOptions(command: ["/bin/sh"])).pane
        let target = AgentAnswerTarget(questionID: "q-1", index: 1)
        let busy = BackendError(code: "busy", message: "the terminal hasn't caught up")
        let stale = BackendError(code: "stale", message: "not the question showing")
        let notShowing = BackendError(code: "not_showing", message: "no list")

        /// Sends with `errors` queued; returns how many calls the fake saw and what was thrown.
        func send(_ errors: [BackendError], retrying: Bool = true, shouldRetry: @escaping @Sendable () async -> Bool = { true })
            async -> (calls: Int, error: String?) {
            fake.setAgent(pane, Self.agy([Self.two[0]], step: Self.single(1)))
            fake.answerErrors = errors
            let before = fake.answers.count
            var code: String?
            do {
                try await fake.answer(pane: pane, target: target, .option(1), retryingBusy: retrying, retryDelay: 0.01,
                                      shouldRetry: shouldRetry)
            } catch {
                code = (error as? BackendError)?.code ?? "\(error)"
            }
            return (fake.answers.count - before, code)
        }

        var outcome = await send([busy])
        XCTAssertEqual(outcome.calls, 2, "busy, then the same answer once more")
        XCTAssertNil(outcome.error)
        XCTAssertEqual(fake.answers.suffix(2).map(\.index), [1, 1])
        XCTAssertEqual(fake.answers.suffix(2).map(\.answer), [.option(1), .option(1)])

        outcome = await send([busy, busy])
        XCTAssertEqual(outcome.calls, 2, "once only")
        XCTAssertEqual(outcome.error, "busy")

        outcome = await send([busy, stale])
        XCTAssertEqual(outcome.calls, 2)
        XCTAssertEqual(outcome.error, "stale", "the last try's error")

        outcome = await send([notShowing])
        XCTAssertEqual(outcome.calls, 1, "nothing but busy is retried")
        XCTAssertEqual(outcome.error, "not_showing")
        outcome = await send([stale])
        XCTAssertEqual(outcome.calls, 1)
        XCTAssertEqual(outcome.error, "stale")

        outcome = await send([busy], retrying: false)
        XCTAssertEqual(outcome.calls, 1, "without retryingBusy, one send")
        XCTAssertEqual(outcome.error, "busy")

        outcome = await send([busy], shouldRetry: { false })
        XCTAssertEqual(outcome.calls, 1, "the surface said no")
        XCTAssertEqual(outcome.error, "busy")

        // The queue goes before the persistent refusal, one per call.
        fake.setAgent(pane, Self.agy([Self.two[0]], step: Self.single(1)))
        fake.answerErrors = [busy]
        fake.answerError = notShowing
        do {
            try await fake.answer(pane: pane, target: target, .option(1), retryingBusy: true, retryDelay: 0.01)
            XCTFail("the persistent refusal")
        } catch { XCTAssertEqual((error as? BackendError)?.code, "not_showing") }
        XCTAssertEqual(fake.answerErrors, [])
        fake.answerError = nil
        XCTAssertEqual(AgentAnswer.busyRetryDelay, 0.5)
    }

    // MARK: The Write-in as the daemon cleans it

    func testTheWriteInIsCleanedAsTheDaemonCleansIt() {
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("DuckDB"), "DuckDB")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("café ☕️ 😀"), "café ☕️ 😀")
        // Control characters become spaces; inner ones stay as spaces.
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("a\u{7}b\tc\r\nd"), "a b c  d")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("a\u{1B}b\u{7F}c\u{9B}d"), "a b c d")
        // Paste markers go, to a fixed point, in both forms.
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{1B}[200~hello\u{1B}[201~"), "hello")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{9B}200~hi\u{9B}201~"), "hi")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{1B}[20\u{1B}[201~1~x"), "x", "a marker inside a marker")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn(String(repeating: "\u{1B}[20", count: 50) + String(repeating: "1~", count: 50) + "y"), "y")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{1B}[202~z"), "[202~z", "not a marker: ESC alone is a control")
        // Trimmed by Unicode's White_Space, at both ends only.
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{85}word\u{A0}"), "word")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{2028} word \u{2028}"), "word")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{3000}a\u{A0}b\u{2028}c\u{3000}"), "a\u{A0}b\u{2028}c")
        XCTAssertEqual(AgentAnswer.cleanedWriteIn("\u{200B}a"), "\u{200B}a", "a zero-width space isn't White_Space")
        // Nothing left: nil.
        for empty in ["", "   ", "\n\t\r", "\u{1B}[200~\u{1B}[201~", "\u{A0}\u{2028}\u{85}", "\u{1B}[200~ \u{1B}[201~"] {
            XCTAssertNil(AgentAnswer.cleanedWriteIn(empty), empty.debugDescription)
        }
        // Its length is counted apart.
        XCTAssertEqual(AgentAnswer.writeInLength(AgentAnswer.cleanedWriteIn("  " + String(repeating: "a", count: 512) + "  ") ?? ""), 512)
    }

    // MARK: The fake

    func testTheFakesStepRules() async throws {
        let fake = FakeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in fake.events { collector.add(event) } }
        defer { fake.stop(); reader.cancel() }
        try await fake.start()
        let pane = try await fake.createWorkspace(name: "w", spawn: SpawnOptions(command: ["/bin/sh"])).pane
        func code(_ index: Int?, _ answer: AgentAnswer, question: String = "q-1") async -> String? {
            do {
                try await fake.answer(pane: pane, question: question, index: index, answer)
                return nil
            } catch {
                return (error as? BackendError)?.code ?? "\(error)"
            }
        }
        func held() async throws -> AgentQuestion? { try await fake.getState().pane(pane)?.agent?.question }

        // A call of two, no page provable yet.
        fake.setAgent(pane, Self.agy(step: nil))
        let noPage1 = await code(1, .option(1))
        let noPageNil = await code(nil, .option(1))
        XCTAssertEqual(noPage1, "not_showing")
        XCTAssertEqual(noPageNil, "not_showing")

        // Question 1 shows: an agent event with it.
        fake.showStep(pane, Self.single(1))
        let shown = try await held()
        XCTAssertEqual(shown?.step, Self.single(1))
        let deadline = Date().addingTimeInterval(5)
        func lastAgent() -> AgentInfo? {
            for event in collector.all.reversed() { if case let .agent(id, info) = event, id == pane { return info } }
            return nil
        }
        while lastAgent()?.question?.step == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(lastAgent()?.question?.step, Self.single(1))

        let withoutIndex = await code(nil, .option(1))
        XCTAssertEqual(withoutIndex, "not_showing", "several questions need an index")
        let otherPage = await code(2, .options([1]))
        XCTAssertEqual(otherPage, "stale", "not the question showing")
        let zero = await code(0, .option(1))
        let past = await code(3, .option(1))
        XCTAssertEqual(zero, "bad_request")
        XCTAssertEqual(past, "bad_request")
        let wrongWay = await code(1, .options([1]))
        XCTAssertEqual(wrongWay, "unsupported")
        let wrongID = await code(1, .option(1), question: "other")
        XCTAssertEqual(wrongID, "stale")
        let taken = await code(1, .option(2))
        XCTAssertNil(taken)
        let after = try await held()
        XCTAssertEqual(after?.id, "q-1", "a call of several keeps its question")
        XCTAssertNil(after?.step, "the picker moves on")
        let again = await code(1, .option(2))
        XCTAssertEqual(again, "stale", "answered already")

        // Question 2, multi-select.
        fake.showStep(pane, Self.multi(2))
        let nilMulti = await code(nil, .options([1]))
        XCTAssertEqual(nilMulti, "stale", "without an index it is question 1, answered already (clothod's order)")
        let option = await code(2, .option(1))
        let text = await code(2, .text("Zig"))
        let empty = await code(2, .options([]))
        XCTAssertEqual(option, "unsupported")
        XCTAssertEqual(text, "unsupported")
        XCTAssertEqual(empty, "unsupported", "an empty list is a skip")
        let checked = await code(2, .options([3, 1]))
        XCTAssertNil(checked)

        // A call of one multi-select question: no index is unsupported; with it, the question goes.
        fake.setAgent(pane, Self.agy([Self.two[1]], step: Step(index: 1, multi: true, options: 3, answer: ["options", "skip"]), id: "q-2"))
        let oneNil = await code(nil, .options([1]), question: "q-2")
        XCTAssertEqual(oneNil, "unsupported")
        let oneTaken = await code(1, .options([2]), question: "q-2")
        XCTAssertNil(oneTaken)
        let gone = try await held()
        XCTAssertNil(gone)

        // A call of one single-select question still takes 0.1.40's request.
        fake.setAgent(pane, Self.agy([Self.two[0]], step: Self.single(1), id: "q-3"))
        let legacy = await code(nil, .option(1), question: "q-3")
        XCTAssertNil(legacy)
        let legacyGone = try await held()
        XCTAssertNil(legacyGone)

        // Every call is recorded, with its index.
        let recorded = fake.answers
        XCTAssertEqual(recorded.count, 18)
        XCTAssertEqual(recorded.map(\.index), [1, nil, nil, 2, 0, 3, 1, 1, 1, 1, nil, 2, 2, 2, 2, nil, 1, nil])
        XCTAssertEqual(recorded[13].answer, .options([]))
        XCTAssertEqual(recorded.last?.question, "q-3")

        // showStep does nothing without a question.
        fake.showStep(pane, Self.single(1))
        let still = try await held()
        XCTAssertNil(still)
    }
}

/// A scripted daemon over a socket pair, as AgentAnswerTests has, whose hello has `agent.answer.steps`:
/// it records each request and answers `{}`.
private final class StepsScriptedDaemon: ClothodTransport, @unchecked Sendable {
    struct Call {
        var method: String
        var params: [String: Any]?
    }

    let name = "answer-steps-scripted"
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
                    "protocol": 1, "daemon": "clothod", "version": "0.1.41", "instance": "answer-steps-inst",
                    "features": ["agents", "pane.keys", "agent.answer", "agent.answer.steps"],
                ] as [String: Any]
            }
            writeFrame(type: 1, body: try! JSONSerialization.data(withJSONObject: reply))
        }
    }
}
