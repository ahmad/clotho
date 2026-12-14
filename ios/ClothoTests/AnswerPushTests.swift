import ClothoKit
import CryptoKit
@testable import Clotho
import UserNotifications
import XCTest

/// Alerts for an Antigravity that asks with its picker (`ask_question`, clothod 0.1.40; docs/push.md). Its
/// record carries `qs` and never `rq`: the alert shows the question and has nothing to press, neither the
/// option buttons a Claude `AskUserQuestion` gets nor Reply. The answer controls are in the Pane, which a
/// tap opens.
final class AnswerPushTests: XCTestCase {
    static let label = "00000000-0000-0000-0000-00000000C10D devbox"
    static let question = "Which database should we use?"
    static let options = ["PostgreSQL", "SQLite", "A flat file"]

    static func ask(_ labels: [String] = options) -> AskQuestion {
        AskQuestion(question: question, options: labels.map { AskQuestionOption(label: $0) })
    }

    /// As the notification service extension handles a push: sealed as clothod does, then opened once.
    private func delivered(_ alert: PushAlert) throws -> (content: UNMutableNotificationContent, payload: PushAlertPayload) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let collapse = PushLabel.collapseID(label: alert.m, pane: alert.p)
        let content = UNMutableNotificationContent()
        content.threadIdentifier = collapse
        content.userInfo = ["e": try PushAlert.seal(alert, collapseID: collapse, to: key.publicKey)]
        let out = try XCTUnwrap(PushAlert.decryptWithPayload(content, key: key))
        return (out.content, out.payload)
    }

    /// A hooked Antigravity's waiting record while it asks: `qs`, no `rq`, no `rk`.
    private func antigravity(questions: [AskQuestion]? = [AnswerPushTests.ask()], replyable: Bool? = true,
                             pt: Bool? = true) -> PushAlert {
        PushAlert(m: Self.label, p: 7, k: "antigravity", s: "waiting", msg: Self.question, w: "W", tb: "T", nu: true,
                  tr: "a", src: "hook", replyable: replyable, questions: questions, pt: pt)
    }

    private func actionIdentifiers(ofCategory identifier: String) -> [String]? {
        AlertActions.categories.first { $0.identifier == identifier }?.actions.map(\.identifier)
    }

    /// No category at all: no option buttons (those need `rq`, to answer with `agent.decide`), and no Reply,
    /// whatever `replyable` says (typed text can't answer a picker; clothod refuses it with `question_pending`).
    func testAntigravityQuestionAlertHasNoActions() throws {
        for replyable in [true, false, nil] as [Bool?] {
            let out = try delivered(antigravity(replyable: replyable))
            XCTAssertFalse(out.payload.canReply, "replyable \(String(describing: replyable))")
            XCTAssertFalse(out.payload.hasPermissionRequest)
            XCTAssertNil(AlertActions.dynamicQuestionCategory(for: out.payload), "no option actions without rq")
            XCTAssertEqual(AlertActions.category(for: out.payload), "")
            XCTAssertEqual(out.content.categoryIdentifier, "", "replyable \(String(describing: replyable))")
            XCTAssertFalse(out.content.categoryIdentifier.hasPrefix(AlertActions.dynamicChoiceCategoryPrefix))
            XCTAssertNil(actionIdentifiers(ofCategory: out.content.categoryIdentifier), "no registered category, so no Reply")
            XCTAssertNil(out.content.userInfo["request"])
            XCTAssertNil(out.content.userInfo["rk"])
        }
        // Whatever the question's shape: several options, multi-select, several questions.
        let multi = AskQuestion(question: Self.question, multiSelect: true, options: Self.options.map { AskQuestionOption(label: $0) })
        for questions in [[Self.ask(["Yes"])], [Self.ask(Array(repeating: "Option", count: 6))], [multi], [Self.ask(), Self.ask()]] {
            let out = try delivered(antigravity(questions: questions))
            XCTAssertEqual(out.content.categoryIdentifier, "")
            XCTAssertNil(AlertActions.dynamicQuestionCategory(for: out.payload))
        }
    }

    /// The body is the question. With `pt` (clothod 0.1.39 and later sends it for this wait) it is `msg` as
    /// typed; without it the question leads and its options follow as a numbered line, read-only.
    func testAntigravityQuestionAlertShowsTheQuestion() throws {
        let out = try delivered(antigravity())
        XCTAssertEqual(out.content.title, "W › T")
        XCTAssertEqual(out.content.body, Self.question)
        XCTAssertEqual(out.content.interruptionLevel, .timeSensitive)

        let unflagged = try delivered(antigravity(pt: nil))
        XCTAssertEqual(unflagged.content.body, "\(Self.question) 1. PostgreSQL · 2. SQLite · 3. A flat file")
        XCTAssertEqual(unflagged.content.categoryIdentifier, "")
    }

    /// A tap opens the Pane (RootView.openPane), not the QuestionAnswerSheet: that sheet answers with
    /// `agent.decide`, which needs a request. The questions still travel in `userInfo` for the staging sheet.
    func testAntigravityQuestionAlertPreviewIsNotAStructuredQuestion() throws {
        let out = try delivered(antigravity())
        let preview = try XCTUnwrap(AlertPreview(userInfo: out.content.userInfo))
        XCTAssertEqual(preview.questions, [Self.ask()])
        XCTAssertNil(preview.requestID)
        XCTAssertFalse(preview.isStructuredQuestion)
        XCTAssertEqual(preview.kind, "antigravity")
        XCTAssertEqual(preview.state, "waiting")
        XCTAssertEqual(preview.body, Self.question)
        XCTAssertEqual(out.content.userInfo["pane"] as? NSNumber, 7)
    }

    /// The sheet that stands in while the machine reconnects lists the options to read only: a policy that
    /// answers nothing, whatever the daemon offers. Any other preview gets none.
    @MainActor
    func testStagingSheetListsTheOptionsReadOnly() throws {
        let recommended = AskQuestion(question: Self.question, options: ["(Recommended) PostgreSQL", "SQLite"].map { AskQuestionOption(label: $0) })
        let out = try delivered(antigravity(questions: [recommended]))
        let preview = try XCTUnwrap(AlertPreview(userInfo: out.content.userInfo))
        let policy = try XCTUnwrap(DeepLinkStagingSheet.pickerPolicy(for: preview))
        XCTAssertEqual(policy.viewOnly, .notOffered)
        XCTAssertEqual(policy.viewOnlyText, "Answer in the terminal")
        XCTAssertNil(policy.questionID)
        XCTAssertFalse(policy.canAnswer)
        XCTAssertFalse(policy.allowsWriteIn)
        XCTAssertFalse(policy.allowsSkip)
        XCTAssertEqual(policy.options.map(\.title), ["PostgreSQL", "SQLite"])
        XCTAssertEqual(policy.options.map(\.tag), ["Recommended", nil])
        XCTAssertEqual(policy.options.map(\.canPick), [false, false])

        // A Claude question (it has a request), another kind, and an alert without questions: nothing listed.
        let claude = AlertPreview(title: "T", kind: "claude", requestID: "r-1", reqKind: .question, questions: [Self.ask()])
        XCTAssertNil(DeepLinkStagingSheet.pickerPolicy(for: claude))
        XCTAssertNil(DeepLinkStagingSheet.pickerPolicy(for: AlertPreview(title: "T", kind: "claude", questions: [Self.ask()])))
        XCTAssertNil(DeepLinkStagingSheet.pickerPolicy(for: AlertPreview(title: "T", kind: "antigravity")))
    }

    /// The app's own banner for the same agent: the questions in `userInfo`, no request, no category.
    @MainActor
    func testAntigravityQuestionBannerHasNoActions() throws {
        let machine = Machine(name: "devbox", host: "devbox", user: "user")
        let agent = AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: Self.question, attention: true,
                              needsUser: true, questions: [Self.ask()], plainText: true)
        XCTAssertTrue(agent.holdsPickerQuestion)
        let banner = try XCTUnwrap(AgentNotifier.banner(machine: machine, pane: 7,
                                                        place: .init(workspace: "W", workspaceID: 3, tab: "T"),
                                                        before: nil, after: agent))
        XCTAssertEqual(banner.content.categoryIdentifier, "")
        XCTAssertNil(banner.content.userInfo["request"])
        XCTAssertNil(banner.content.userInfo["rk"])
        XCTAssertNil(banner.content.userInfo["choices"], "an Antigravity never has choices")
        XCTAssertTrue(banner.content.body.contains(Self.question), banner.content.body)
        let preview = try XCTUnwrap(AlertPreview(userInfo: banner.content.userInfo))
        XCTAssertEqual(preview.questions, [Self.ask()])
        XCTAssertFalse(preview.isStructuredQuestion)
    }

    /// The gap: the phone only knows of the picker from `qs`. A record for the same wait without it (a push
    /// sent before the questions were known, or from a clothod before 0.1.40) with `replyable` true still
    /// offers Reply. clothod refuses that reply with `question_pending`, so nothing is typed into the picker.
    func testWithoutQuestionsReplyableStillOffersReply() throws {
        for questions in [nil, []] as [[AskQuestion]?] {
            let out = try delivered(antigravity(questions: questions))
            XCTAssertTrue(out.payload.canReply)
            XCTAssertEqual(out.content.categoryIdentifier, AlertActions.questionCategory)
            XCTAssertEqual(actionIdentifiers(ofCategory: out.content.categoryIdentifier)?.contains(AlertActions.reply), true)
            XCTAssertNil(out.content.userInfo["qs"])
            XCTAssertEqual(out.content.body, Self.question)
        }
        XCTAssertEqual(try delivered(antigravity(questions: nil, replyable: false)).content.categoryIdentifier, "")
        XCTAssertTrue(BackendError(code: "question_pending", message: "the agent is asking a question").isQuestionPending)
        XCTAssertEqual(AgentAnswerFailure(BackendError(code: "question_pending", message: "x")), .questionPending)
    }

    /// Unchanged: a Claude `AskUserQuestion` has `rq`, so its alert keeps the option buttons and Other…, and
    /// a tap stages the QuestionAnswerSheet. Another agent's `qs` never takes Reply away.
    func testClaudeAskUserQuestionIsUnchanged() throws {
        let claude = PushAlert(m: Self.label, p: 7, k: "claude", s: "waiting", msg: "Claude needs your permission to use AskUserQuestion",
                               w: "W", tb: "T", tool: "AskUserQuestion", cmd: Self.question, rq: "req-question-1", nu: true,
                               tr: "a", src: "hook", replyable: true, rk: "q", questions: [Self.ask()])
        let out = try delivered(claude)
        let category = try XCTUnwrap(AlertActions.dynamicQuestionCategory(for: out.payload))
        XCTAssertEqual(out.content.categoryIdentifier, category.identifier)
        XCTAssertTrue(category.identifier.hasPrefix(AlertActions.dynamicChoiceCategoryPrefix))
        XCTAssertEqual(category.actions.map(\.identifier),
                       [0, 1, 2].map(AlertActions.choiceIdentifier(index:)) + [AlertActions.choiceOther])
        XCTAssertEqual(category.actions.prefix(3).map(\.title), Self.options)
        XCTAssertEqual(out.content.userInfo["request"] as? String, "req-question-1")
        XCTAssertEqual(out.content.userInfo["rk"] as? String, "q")
        XCTAssertEqual(out.content.body, "\(Self.question) 1. PostgreSQL · 2. SQLite · 3. A flat file")
        let preview = try XCTUnwrap(AlertPreview(userInfo: out.content.userInfo))
        XCTAssertTrue(preview.isStructuredQuestion)
        XCTAssertEqual(preview.questions, [Self.ask()])

        // Four options are too many for buttons: the static question category, with Reply.
        var four = claude
        four.qs = PushAlert(m: Self.label, p: 7, k: "claude", s: "waiting",
                            questions: [Self.ask(Self.options + ["Something else"])]).qs
        XCTAssertEqual(try delivered(four).content.categoryIdentifier, AlertActions.questionCategory)

        // A coding agent other than Antigravity with `qs` and no `rq` keeps Reply.
        let plain = PushAlert(m: Self.label, p: 7, k: "claude", s: "waiting", msg: Self.question, w: "W", tb: "T", nu: true,
                              tr: "a", src: "hook", replyable: true, questions: [Self.ask()])
        XCTAssertEqual(try delivered(plain).content.categoryIdentifier, AlertActions.questionCategory)
        // And an Antigravity without its hook (osc) has no Reply, as before, with or without `qs`.
        let osc = PushAlert(m: Self.label, p: 7, k: "antigravity", s: "waiting", msg: Self.question, w: "W", tb: "T", nu: true,
                            tr: "a", src: "osc", replyable: false)
        XCTAssertEqual(try delivered(osc).content.categoryIdentifier, "")
    }
}
