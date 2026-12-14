import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// Every way the app types a reply for an agent goes through `AppDelegate.reply`. For an Antigravity that
/// asks with its picker none of them reaches the daemon: no `pane.keys` is sent, and the user is told
/// "… is asking a question" where they acted. The agent's menu and its notification offer no reply, and
/// the Overview's Quick Look shows the question's own controls. A Claude agent's replies are unchanged.
@MainActor
final class AgentAnswerReplyPathTests: XCTestCase {
    private static let features = "pane.keys,agent.decide,agent.answer"
    private static let words = "Antigravity is asking a question. Answer it in the Pane."

    private static func asking(question: AgentQuestion? = AgentQuestion(id: "q1", answer: ["option", "text", "skip"], options: 3)) -> AgentInfo {
        AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: "How should I update the branch?",
                  attention: true, needsUser: true,
                  questions: [AskQuestion(question: "How should I update the branch?",
                                          options: ["(Recommended) Rebase onto main", "Merge main in", "Leave it"].map { AskQuestionOption(label: $0) })],
                  question: question)
    }

    private static let claude = AgentInfo(kind: "claude", state: .waiting, source: "hook", message: "Which one?",
                                          attention: true, needsUser: true)

    @MainActor
    private struct Scene {
        let app: AppDelegate
        let fake: FakeBackend
        let pane: PaneID
        let saved: [String: Any]
        let bringsForward: Bool

        var key: PaneKey { PaneKey(machine: AppDelegate.localKey, pane: pane) }
        var host: PaneHostView? { app.paneHosts[key] }
        var entry: AgentEntry? { app.agentEntries(monitoredOnly: false).first { $0.pane == pane } }

        func close() {
            ChangesFixture.quit(app)
            ChangesFixture.restore(saved)
            AppDelegate.openingAgentBringsAppForward = bringsForward
        }
    }

    private func scene(_ info: AgentInfo?) async throws -> Scene {
        let saved = ChangesFixture.prepare(features: Self.features)
        let bringsForward = AppDelegate.openingAgentBringsAppForward
        AppDelegate.openingAgentBringsAppForward = false
        let app = ChangesFixture.launch()
        try await ChangesFixture.wait("a pane") { app.store.focusedPane != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let pane = try XCTUnwrap(app.store.focusedPane?.id)
        let scene = Scene(app: app, fake: fake, pane: pane, saved: saved, bringsForward: bringsForward)
        if let info {
            fake.setAgent(pane, info)
            try await ChangesFixture.wait("agent synced") {
                let agent = app.store.state.pane(pane)?.agent
                return agent?.kind == info.kind && agent?.state == info.state && agent?.questions == info.questions
            }
        }
        try await ChangesFixture.wait("the pane's host") { scene.host != nil }
        return scene
    }

    /// Lets anything a refused reply might have started run, then says what reached the daemon.
    private func settledKeys(_ s: Scene) async throws -> [(pane: PaneID, text: String?, keys: [String])] {
        try await Task.sleep(nanoseconds: 150_000_000)
        return s.fake.keysCalls
    }

    // MARK: Nothing is typed

    func testATypedReplyIsNotSentAndTheUserIsTold() async throws {
        let s = try await scene(Self.asking())
        defer { s.close() }

        XCTAssertFalse(s.app.reply(machine: s.key.machine, pane: s.pane, text: "rebase", keys: ["enter"]))
        XCTAssertEqual(s.host?.lastToastMessage, Self.words, "said on the Pane")
        XCTAssertEqual(s.app.lastQuestionPendingNotice?.key, s.key)
        XCTAssertEqual(s.app.lastQuestionPendingNotice?.text, Self.words)
        // Keys alone would pick or skip a line with none of agent.answer's checks: not sent either.
        XCTAssertFalse(s.app.reply(machine: s.key.machine, pane: s.pane, keys: ["1"]))
        XCTAssertFalse(s.app.reply(machine: s.key.machine, pane: s.pane, keys: ["escape"]))
        let keys = try await settledKeys(s)
        XCTAssertTrue(keys.isEmpty, "no pane.keys for an agent that asks with its picker: \(keys)")
        XCTAssertTrue(s.fake.answers.isEmpty, "and a refused reply answers nothing")
    }

    func testTheSameWithoutAQuestionToAnswer() async throws {
        // `questions` without `question` (before the picker is up, or after an answer): still nothing typed.
        let s = try await scene(Self.asking(question: nil))
        defer { s.close() }
        XCTAssertFalse(s.app.reply(machine: s.key.machine, pane: s.pane, text: "rebase", keys: ["enter"]))
        let keys = try await settledKeys(s)
        XCTAssertTrue(keys.isEmpty)
        XCTAssertEqual(s.host?.lastToastMessage, Self.words)
    }

    func testANotificationsReplyADiffCommentAndAChoiceAreNotSent() async throws {
        let s = try await scene(Self.asking())
        defer { s.close() }

        // A banner delivered before the agent began asking still has Reply….
        s.app.handleNotificationAction(machine: s.key.machine, pane: s.pane, action: "reply", text: "merge it", request: nil)
        XCTAssertEqual(s.app.lastQuestionPendingNotice?.key, s.key)
        s.app.lastQuestionPendingNotice = nil

        // A comment from the diff goes to the focused Pane.
        s.app.sendDiffComment("@clothod/src/daemon.rs:L10-L12: why this?")
        XCTAssertEqual(s.app.lastQuestionPendingNotice?.text, Self.words)
        s.app.lastQuestionPendingNotice = nil

        // A choice chip or Quick Reply left over on the Pane.
        s.host?.onChoose?("Merge main in")
        XCTAssertEqual(s.app.lastQuestionPendingNotice?.key, s.key)

        let keys = try await settledKeys(s)
        XCTAssertTrue(keys.isEmpty, "\(keys)")
        XCTAssertTrue(s.fake.answers.isEmpty)
    }

    func testTheDaemonsQuestionPendingReadsAsAQuestionAndIsNotRetried() async throws {
        let s = try await scene(Self.claude)
        defer { s.close() }

        // The agent begins asking in the daemon; the app hasn't heard yet when the reply goes.
        s.fake.setAgent(s.pane, Self.asking())
        XCTAssertTrue(s.app.reply(machine: s.key.machine, pane: s.pane, text: "the first one", keys: ["enter"]),
                      "the app's own check passed: the model still shows the old agent")
        try await ChangesFixture.wait("the refusal to be shown") { s.app.lastQuestionPendingNotice != nil }
        XCTAssertEqual(s.app.lastQuestionPendingNotice?.text, Self.words, "as a question, not a failure")
        XCTAssertEqual(s.host?.lastToastMessage, Self.words)
        let keys = try await settledKeys(s)
        XCTAssertEqual(keys.count, 1, "refused once by the daemon, and never sent again")
        XCTAssertTrue(s.fake.answers.isEmpty)
    }

    // MARK: Nothing offers a reply

    func testTheMenuTheSidebarAndTheNotificationOfferNoReply() async throws {
        let s = try await scene(Self.asking())
        defer { s.close() }
        let entry = try XCTUnwrap(s.entry)
        XCTAssertTrue(entry.canReply, "the daemon can type")
        XCTAssertFalse(entry.info.acceptsReplies)
        XCTAssertFalse(entry.offersReplies, "the sidebar row's Reply is Open Pane, and its menu has no replies")
        XCTAssertTrue(entry.info.pendingChoices.isEmpty, "no chip is built from its options")

        // Even told it may reply, the menu has none: no "Press 1", no Return, no Esc, no "Reply…".
        for canReply in [false, true] {
            let titles = s.app.agentMenu(machine: s.key.machine, pane: s.pane, canReply: canReply).items.map(\.title)
            XCTAssertTrue(titles.contains("Open Pane"), "\(titles)")
            XCTAssertFalse(titles.contains { $0.hasPrefix("Press") }, "\(titles)")
            XCTAssertFalse(titles.contains("Reply…"), "\(titles)")
        }

        XCTAssertNil(AppDelegate.noticeCategory(for: entry.info, canReply: true, hasRequest: false), "its banner has no Reply…")
    }

    // MARK: Other agents are as before

    func testAClaudeAgentsRepliesAreUnchanged() async throws {
        let s = try await scene(Self.claude)
        defer { s.close() }
        let entry = try XCTUnwrap(s.entry)
        XCTAssertTrue(entry.offersReplies)
        let titles = s.app.agentMenu(machine: s.key.machine, pane: s.pane, canReply: true).items.map(\.title)
        XCTAssertTrue(titles.contains("Reply…"), "\(titles)")
        XCTAssertTrue(titles.contains { $0.hasPrefix("Press 1") }, "\(titles)")
        XCTAssertNotNil(AppDelegate.noticeCategory(for: entry.info, canReply: true, hasRequest: false))

        XCTAssertTrue(s.app.reply(machine: s.key.machine, pane: s.pane, text: "the second", keys: ["enter"]))
        try await ChangesFixture.wait("the reply reached the daemon") { !s.fake.keysCalls.isEmpty }
        XCTAssertEqual(s.fake.keysCalls.first?.text, "the second")
        XCTAssertEqual(s.fake.keysCalls.first?.keys, ["enter"])
        XCTAssertNil(s.app.lastQuestionPendingNotice)
        XCTAssertNil(s.host?.lastToastMessage)

        // An Antigravity that only waits with a message (an older daemon, or one without its hooks'
        // questions) takes a typed reply as it did.
        s.fake.setAgent(s.pane, AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: "Which one?",
                                          attention: true, needsUser: true))
        try await ChangesFixture.wait("the agent") { s.app.store.state.pane(s.pane)?.agent?.kind == "antigravity" }
        XCTAssertEqual(s.entry?.offersReplies, true)
        XCTAssertTrue(s.app.reply(machine: s.key.machine, pane: s.pane, text: "rebase", keys: ["enter"]))
        try await ChangesFixture.wait("the second reply") { s.fake.keysCalls.count == 2 }
    }

    // MARK: The Overview's Quick Look

    func testQuickLookShowsTheQuestionsControlsBehindTheSettleAndNoReplyField() throws {
        _ = NSApplication.shared
        let info = Self.asking()
        let entry = AgentEntry(machine: "local", machineName: "macbook", pane: 4,
                               workspace: Workspace(id: 1, name: "clotho", tabs: [], activeTab: nil), tab: nil,
                               paneTitle: "zsh", tabTitle: "zsh", info: info, canReply: true, canMute: true)
        let card = try XCTUnwrap(OverviewCard(entry))
        let drawer = OverviewQuickLookDrawer()
        var answered: [(PaneKey, AgentAnswerTarget, AgentAnswer)] = []
        // Without `agent.answer.steps`: the question as a whole.
        let q1 = AgentAnswerTarget(questionID: "q1", index: nil)
        var replies = 0
        var opened = 0
        drawer.onAnswerQuestion = { key, target, answer in answered.append((key, target, answer)) }
        drawer.onReply = { _, _ in replies += 1 }
        drawer.onOpenPane = { _ in opened += 1 }

        let t0 = Date()
        var detail = OverviewQuickLookDetail(card: card, agent: info, canDecide: true, canReply: true, peekLines: [], changedFiles: [])
        detail.answerPolicy = info.answerPolicy(canAnswer: true)
        drawer.update(detail, now: t0)

        XCTAssertFalse(drawer.answerContainer.isHidden)
        XCTAssertTrue(drawer.askContainer.isHidden, "no permission request")
        XCTAssertEqual(drawer.replyField.superview?.isHidden, true, "no typed reply for it")
        XCTAssertEqual(drawer.answerPromptLabel.stringValue, "How should I update the branch?")
        XCTAssertEqual(drawer.answerView.optionButtons.count, 3)
        XCTAssertTrue(drawer.answerView.optionButtons.allSatisfy { !$0.isEnabled }, "off inside the settle")
        drawer.answerPressed(q1, .option(2), now: t0.addingTimeInterval(0.2))
        XCTAssertTrue(answered.isEmpty)

        drawer.refreshAnswer(now: t0.addingTimeInterval(0.6))
        XCTAssertTrue(drawer.answerView.optionButtons.allSatisfy(\.isEnabled))
        XCTAssertNotNil(drawer.answerView.writeInField)
        XCTAssertNotNil(drawer.answerView.skipButton)
        drawer.answerPressed(q1, .option(2), now: t0.addingTimeInterval(0.6))
        XCTAssertEqual(answered.count, 1)
        XCTAssertEqual(answered.first?.0, PaneKey(machine: "local", pane: 4))
        XCTAssertEqual(answered.first?.1, q1)
        XCTAssertTrue(drawer.answerPositionLabel.isHidden, "one question: no position")
        XCTAssertEqual(answered.first?.2, .option(2))

        // On its way: a second press sends nothing.
        detail.answerSending = true
        drawer.update(detail, now: t0.addingTimeInterval(0.7))
        XCTAssertTrue(drawer.answerView.optionButtons.allSatisfy { !$0.isEnabled })
        drawer.answerPressed(q1, .option(1), now: t0.addingTimeInterval(0.8))
        XCTAssertEqual(answered.count, 1)

        // Refused: the words, and the way to the Pane.
        detail.answerSending = false
        detail.answerFailure = .unsupported
        drawer.update(detail, now: t0.addingTimeInterval(0.9))
        XCTAssertEqual(drawer.answerView.failureLabel?.stringValue, AgentAnswerFailure.unsupported.message)
        drawer.answerView.openPaneButton?.performClick(nil)
        XCTAssertEqual(opened, 1)

        // View-only: the options to read.
        var viewOnly = Self.asking(question: nil)
        viewOnly.attention = true
        detail.agent = viewOnly
        detail.answerFailure = nil
        detail.answerPolicy = viewOnly.answerPolicy(canAnswer: true)
        drawer.update(detail, now: t0.addingTimeInterval(1))
        XCTAssertTrue(drawer.answerView.optionButtons.isEmpty)
        XCTAssertEqual(drawer.answerView.optionLabels.count, 3)
        XCTAssertEqual(drawer.answerView.viewOnlyLabel?.stringValue, "Answer in the terminal")
        XCTAssertEqual(drawer.answerView.openPaneButton?.title, "Open Pane")

        // Another agent: the section goes, the reply field is back.
        drawer.update(OverviewQuickLookDetail(card: card, agent: Self.claude, canDecide: true, canReply: true, peekLines: [], changedFiles: []),
                      now: t0.addingTimeInterval(2))
        XCTAssertTrue(drawer.answerContainer.isHidden)
        XCTAssertEqual(drawer.replyField.superview?.isHidden, false)
        XCTAssertEqual(replies, 0)
    }
}
