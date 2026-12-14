import ClothoKit
import XCTest
@testable import Clotho

/// The surfaces that type into a Pane never offer a key or a choice to an agent that asks with its own picker
/// (`AgentInfo.holdsPickerQuestion`, clothod 0.1.40): a `1` or an Enter would pick whichever line the picker
/// highlights. Every other agent keeps the chips it had.
final class AnswerSurfaceTests: XCTestCase {
    private let numbered = "How should I update the branch?\n1. Rebase onto main\n2. Merge main\n3. Leave it"

    private var questions: [AskQuestion] {
        [AskQuestion(question: "How should I update the branch?",
                     options: [AskQuestionOption(label: "Rebase onto main"), AskQuestionOption(label: "Merge main"),
                               AskQuestionOption(label: "Leave it")])]
    }

    func testNoChipsForAPickerAgentWithNumberedOptions() {
        let picker = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: numbered,
                               needsUser: true, questions: questions)
        XCTAssertTrue(picker.holdsPickerQuestion)
        XCTAssertTrue(QuickReplyChoices.hasNumberedOptions(in: numbered), "the text alone would have made 1/2/3 chips")
        XCTAssertEqual(QuickReplyChoices.extract(from: picker), [])
    }

    func testNoChipsForAPickerAgentInAnyState() {
        // Its own choices, and a summary with a numbered list, make no chips either; nor does a running one.
        for state in [AgentInfo.State.waiting, .running, .done] {
            let picker = AgentInfo(kind: "antigravity", state: state, source: "hook", summary: numbered,
                                   choices: ["Rebase onto main", "Merge main"], questions: questions)
            XCTAssertEqual(QuickReplyChoices.extract(from: picker), [], "\(state)")
        }
    }

    func testAWaitingClaudeKeepsItsNumberedChips() {
        let claude = AgentInfo(kind: "claude", state: .waiting, source: "hook", message: numbered, needsUser: true)
        XCTAssertFalse(claude.holdsPickerQuestion)
        XCTAssertEqual(QuickReplyChoices.extract(from: claude).map(\.id), ["num-1", "num-2", "num-3", "key-enter", "key-esc"])
        XCTAssertEqual(QuickReplyChoices.extract(from: claude).map(\.keys), [["1"], ["2"], ["3"], ["enter"], ["escape"]])
    }

    func testStructuredChoicesAreUnchangedForOtherAgents() {
        // Claude's AskUserQuestion carries `questions` too: only the Antigravity picker turns the chips off.
        let claude = AgentInfo(kind: "claude", state: .waiting, source: "hook", choices: ["Rebase", " Merge "],
                               questions: questions)
        let chips = QuickReplyChoices.extract(from: claude)
        XCTAssertEqual(chips.map(\.label), ["Rebase", "Merge"])
        XCTAssertEqual(chips.map(\.text), ["Rebase", "Merge"])
        XCTAssertEqual(chips.map(\.keys), [["enter"], ["enter"]])
        // An Antigravity known only from its own terminal reports (not its hooks) never carries `questions`, so
        // it holds no picker question and keeps the numbered chips.
        let detected = AgentInfo(kind: "antigravity", state: .waiting, source: "osc", message: numbered)
        XCTAssertFalse(detected.holdsPickerQuestion)
        XCTAssertEqual(QuickReplyChoices.extract(from: detected).count, 5)
    }
}
