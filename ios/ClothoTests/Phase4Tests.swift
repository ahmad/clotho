import ClothoKit
import CryptoKit
import SwiftTerm
import SwiftUI
@testable import Clotho
import UIKit
import UserNotifications
import XCTest

/// Phase 4 unit tests covering:
/// 1. Notification overhaul (`PushPayload` v2 `rk`/`qs`, dropped `"Needs you · "`, no `"Allow AskUserQuestion:"`,
///    no double `??`, no boilerplate, dynamic Lock Screen choices with bounded rotating pool & `.authenticationRequired`,
///    dedicated `agent.plan` category, action mapping).
/// 2. Structured Question & Plan draft state (`QuestionDraftState`, single/multi-select, 1-of-N stepper, Other…,
///    live refresh preservation vs request/pane switch reset, `DecisionGuardModel` cross-pane scope reset).
/// 3. Terminal Copying overhaul (`CopyTextCodeBlocks`, `TerminalBufferExtractor`, `PaneHostView` output freeze
///    during active selection with 512 KiB cap and flush on end).
/// 4. Fast Pasting & Cursor Ergonomics (off-main-thread image downscale to 2048px with RGB/grayscale/P3/alpha
///    handling, `TextPasteRouter` thresholds & strict `unknown_method`-only fallback, `PasteHistoryStore`,
///    `KeyBar` native `UIPasteControl` + Layer 2 tools, `TrackpadScrubCalculator`, `CommandJump`).
/// 5. Speed & Smoothness (Metal GPU renderer preference default `true` + safe CG fallback, 120Hz / ~8ms
///    output coalescing with 0ms idle echo, and `ClothoZstd` / `ZstdDecoder` on iOS).
final class Phase4Tests: XCTestCase {
    private let machineA = UUID(uuidString: "00000000-0000-0000-0000-00000000C10D")!
    private var labelA: String { PushLabel.make(machine: machineA, name: "devbox") }

    // MARK: - 1. Notification Overhaul, PushPayload v2 (rk/qs), Dynamic Choices & Plan Category

    func testPushV2QuestionDecryptAndDynamicLockScreenChoices() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let collapse = PushLabel.collapseID(label: labelA, pane: 7)
        let question = AskQuestion(
            question: "Which database should we use?",
            header: "Storage",
            multiSelect: false,
            options: [
                AskQuestionOption(label: "PostgreSQL", description: "Relational & ACID"),
                AskQuestionOption(label: "SQLite", description: "Embedded zero-config"),
            ]
        )
        let payload = PushAlertPayload(
            version: 2,
            machine: labelA,
            pane: 7,
            kind: "claude",
            state: "waiting",
            message: "Claude needs your permission to use AskUserQuestion",
            timestamp: 1_761_512_345,
            workspace: "Platform",
            workspaceID: 3,
            tab: "api-server",
            project: "clotho",
            tool: "AskUserQuestion",
            toolInput: "Which database should we use?",
            requestID: "req-question-1",
            needsUser: true,
            tierCode: "a",
            source: "hook",
            replyable: true,
            reqKind: .question,
            questions: [question],
            needsYouPanes: [7]
        )
        let sealed = try PushCrypto.seal(payload, collapseID: collapse, to: key.publicKey)
        let rawContent = UNMutableNotificationContent()
        rawContent.sound = .default
        rawContent.userInfo = ["e": sealed, "cid": collapse]

        let decrypted = try XCTUnwrap(PushAlert.decryptWithPayload(rawContent, key: key))
        let out = decrypted.content

        // Drops "Needs you · ", drops "Allow AskUserQuestion:", never doubles "??", strips boilerplate.
        XCTAssertEqual(out.title, "Platform › api-server")
        XCTAssertFalse(out.title.contains("Needs you · "))
        XCTAssertEqual(out.body, "Which database should we use? 1. PostgreSQL · 2. SQLite")
        XCTAssertFalse(out.body.contains("Allow AskUserQuestion"))
        XCTAssertFalse(out.body.contains("??"))
        XCTAssertFalse(out.body.contains("needs your permission"))

        // Structured metadata stored in userInfo for instant QuestionAnswerSheet before SSH connects.
        XCTAssertEqual(out.userInfo["rk"] as? String, "q")
        let preview = try XCTUnwrap(AlertPreview(userInfo: out.userInfo))
        XCTAssertTrue(preview.isStructuredQuestion)
        XCTAssertEqual(preview.reqKind, .question)
        XCTAssertEqual(preview.requestID, "req-question-1")
        XCTAssertEqual(preview.questions, [question])

        // Dynamic Lock Screen category uses bounded pool slot with choice actions + Other…, ALL requiring unlock.
        let expectedSlot = AlertActions.poolSlot(for: "req-question-1")
        XCTAssertEqual(out.categoryIdentifier, "\(AlertActions.dynamicChoiceCategoryPrefix)\(expectedSlot)")
        let dynCat = try XCTUnwrap(AlertActions.dynamicQuestionCategory(for: decrypted.payload))
        XCTAssertEqual(dynCat.identifier, out.categoryIdentifier)
        XCTAssertEqual(dynCat.actions.map(\.identifier), ["choice.0", "choice.1", "choice.other"])
        XCTAssertEqual(dynCat.actions.map(\.title), ["PostgreSQL", "SQLite", "Other…"])
        XCTAssertTrue(dynCat.actions.last is UNTextInputNotificationAction)
        for action in dynCat.actions {
            XCTAssertTrue(action.options.contains(.authenticationRequired),
                          "Dynamic choice action \(action.identifier) must require authentication")
        }

        // Multi-select or >3 options or >1 question MUST NOT create dynamic choice buttons (falls back to agent.question).
        var multi = question
        multi.multiSelect = true
        XCTAssertNil(AlertActions.dynamicQuestionCategory(requestID: "req-m", questions: [multi]))
        var fourOpts = question
        fourOpts.options = (1...4).map { AskQuestionOption(label: "Opt \($0)") }
        XCTAssertNil(AlertActions.dynamicQuestionCategory(requestID: "req-4", questions: [fourOpts]))
        XCTAssertNil(AlertActions.dynamicQuestionCategory(requestID: "req-2q", questions: [question, question]))
    }

    func testDynamicCategoryPoolStaysBoundedAndPreservesActiveSlots() throws {
        let q = AskQuestion(
            question: "Proceed?",
            options: [AskQuestionOption(label: "Yes"), AskQuestionOption(label: "No")]
        )
        var registered = AlertActions.categories
        for i in 0..<40 {
            let dyn = try XCTUnwrap(AlertActions.dynamicQuestionCategory(requestID: "request-\(i)", questions: [q]))
            registered = AlertActions.mergedCategories(existing: registered, adding: dyn)
        }
        let dynamicOnly = registered.filter { $0.identifier.hasPrefix(AlertActions.dynamicChoiceCategoryPrefix) }
        XCTAssertLessThanOrEqual(dynamicOnly.count, AlertActions.dynamicChoicePoolSize)
        XCTAssertTrue(registered.contains { $0.identifier == AlertActions.permissionCategory })
        XCTAssertTrue(registered.contains { $0.identifier == AlertActions.planCategory })
        XCTAssertTrue(registered.contains { $0.identifier == AlertActions.questionCategory })
        XCTAssertTrue(registered.contains { $0.identifier == AlertActions.reviewCategory })

        // Non-question merge (`adding: nil`) must NOT wipe previously registered dynamic pool categories.
        let afterNonQuestion = AlertActions.mergedCategories(existing: registered, adding: nil)
        let survivingDynamic = afterNonQuestion.filter { $0.identifier.hasPrefix(AlertActions.dynamicChoiceCategoryPrefix) }
        XCTAssertEqual(survivingDynamic.count, dynamicOnly.count)
    }

    func testPlanCategoryAndAllSensitiveLockScreenActionsRequireAuth() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let collapse = PushLabel.collapseID(label: labelA, pane: 9)
        let payload = PushAlertPayload(
            version: 2,
            machine: labelA,
            pane: 9,
            kind: "claude",
            state: "waiting",
            message: "Claude needs your permission to use ExitPlanMode",
            timestamp: 1_761_512_345,
            workspace: "Clotho",
            workspaceID: 1,
            tab: "phase4",
            tool: "ExitPlanMode",
            toolInput: "Implement iOS Phase 4",
            requestID: "req-plan-1",
            needsUser: true,
            tierCode: "a",
            source: "hook",
            replyable: true,
            reqKind: .plan,
            needsYouPanes: [9]
        )
        let raw = UNMutableNotificationContent()
        raw.userInfo = ["e": try PushCrypto.seal(payload, collapseID: collapse, to: key.publicKey), "cid": collapse]
        let out = try XCTUnwrap(PushAlert.decryptWithPayload(raw, key: key)).content
        XCTAssertEqual(out.categoryIdentifier, AlertActions.planCategory)
        XCTAssertEqual(out.userInfo["rk"] as? String, "p")
        XCTAssertEqual(out.body, "Plan ready to review: Implement iOS Phase 4")

        // Exhaustive check: EVERY Lock Screen action sending decisions/answers/text MUST require unlock.
        let sensitiveIDs: Set<String> = [
            AlertActions.allow,
            AlertActions.deny,
            AlertActions.denyWithReason,
            AlertActions.approvePlan,
            AlertActions.requestChanges,
            AlertActions.reply,
            AlertActions.choiceOther,
        ]
        let byID = Dictionary(uniqueKeysWithValues: AlertActions.categories.map { ($0.identifier, $0) })
        let planCat = try XCTUnwrap(byID[AlertActions.planCategory])
        XCTAssertEqual(planCat.actions.map(\.identifier), [AlertActions.approvePlan, AlertActions.requestChanges, AlertActions.mute])
        XCTAssertTrue(planCat.actions[1] is UNTextInputNotificationAction)

        for cat in AlertActions.categories {
            for action in cat.actions where sensitiveIDs.contains(action.identifier) {
                XCTAssertTrue(action.options.contains(.authenticationRequired),
                              "\(cat.identifier)/\(action.identifier) must set .authenticationRequired")
            }
        }
    }

    func testNotificationActionMappingUsesExactQuestionKeysAndOptionLabels() throws {
        // Option label has control char so button title is sanitized, while submitted answer stays verbatim.
        let q = AskQuestion(
            question: "Choose target?",
            options: [
                AskQuestionOption(label: "iOS\u{001B}prod"),
                AskQuestionOption(label: "Simulator"),
            ]
        )
        let encoded = try XCTUnwrap(AlertPreview.encodeQuestions([q]))
        let userInfo: [AnyHashable: Any] = ["qs": encoded, "rk": "q", "request": "r1"]

        let dynCat = try XCTUnwrap(AlertActions.dynamicQuestionCategory(requestID: "r1", questions: [q]))
        XCTAssertTrue(dynCat.actions[0].title.contains("\u{241B}"), "button title must be sanitized via DiffText.display")

        XCTAssertEqual(
            AgentNotifier.actionKind(for: "choice.0", userText: nil, userInfo: userInfo),
            .answerQuestion(answers: ["Choose target?": "iOS\u{001B}prod"])
        )
        XCTAssertEqual(
            AgentNotifier.actionKind(for: "choice.1", userText: nil, userInfo: userInfo),
            .answerQuestion(answers: ["Choose target?": "Simulator"])
        )
        XCTAssertEqual(
            AgentNotifier.actionKind(for: AlertActions.choiceOther, userText: "  Custom answer  ", userInfo: userInfo),
            .answerQuestion(answers: ["Choose target?": "Custom answer"])
        )
        XCTAssertNil(
            AgentNotifier.actionKind(for: AlertActions.choiceOther, userText: "   ", userInfo: userInfo),
            "empty Other… text opens the sheet instead of submitting blank"
        )
        XCTAssertEqual(AgentNotifier.actionKind(for: AlertActions.approvePlan, userText: nil, userInfo: userInfo), .allow)
        XCTAssertEqual(
            AgentNotifier.actionKind(for: AlertActions.requestChanges, userText: "Add tests", userInfo: userInfo),
            .deny(reason: "Add tests")
        )
    }

    @MainActor
    func testLocalBannerEncodesStructuredQuestionAndPlanMetadata() throws {
        let machine = Machine(id: machineA, name: "devbox", host: "devbox", user: "user")
        let place = AgentNotifier.Place(workspace: "Platform", workspaceID: 3, tab: "api")
        let q = AskQuestion(question: "Deploy now?", options: [
            AskQuestionOption(label: "Yes"),
            AskQuestionOption(label: "Later"),
        ])
        let qReq = PermissionRequest(id: "req-q", tool: "AskUserQuestion", summary: "Deploy now?", reqKind: .question, questions: [q])
        let qAgent = AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [qReq], needsUser: true)
        let qBanner = try XCTUnwrap(AgentNotifier.banner(machine: machine, pane: 5, place: place, before: nil, after: qAgent))
        XCTAssertEqual(qBanner.content.title, "Platform › api")
        XCTAssertEqual(qBanner.content.body, "Deploy now? 1. Yes · 2. Later")
        XCTAssertEqual(qBanner.content.userInfo["rk"] as? String, "q")
        XCTAssertEqual(AlertPreview(userInfo: qBanner.content.userInfo)?.questions, [q])
        XCTAssertTrue(qBanner.content.categoryIdentifier.hasPrefix(AlertActions.dynamicChoiceCategoryPrefix))

        let pReq = PermissionRequest(id: "req-p", tool: "ExitPlanMode", summary: "Phase 4 plan", reqKind: .plan)
        let pAgent = AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [pReq], needsUser: true)
        let pBanner = try XCTUnwrap(AgentNotifier.banner(machine: machine, pane: 6, place: place, before: nil, after: pAgent))
        XCTAssertEqual(pBanner.content.categoryIdentifier, AlertActions.planCategory)
        XCTAssertEqual(pBanner.content.body, "Plan ready to review: Phase 4 plan")
    }

    // MARK: - 2. QuestionDraftState & Cross-Pane DecisionGuard Reset

    func testQuestionDraftStateMultiSelectStepperAndRefreshPreservation() {
        let q1 = AskQuestion(
            question: "Select targets",
            multiSelect: true,
            options: [
                AskQuestionOption(label: "iOS"),
                AskQuestionOption(label: "macOS"),
                AskQuestionOption(label: "daemon"),
            ]
        )
        let q2 = AskQuestion(
            question: "Run CI?",
            multiSelect: false,
            options: [
                AskQuestionOption(label: "Full suite"),
                AskQuestionOption(label: "Unit only"),
            ]
        )
        let questions = [q1, q2]

        var draft = QuestionDraftState(requestKey: "M1/1/req-1")
        XCTAssertFalse(draft.isComplete(for: questions))

        // Select options out of order -> output preserves option order + trimmed Other.
        draft.toggleMultiOption("daemon", at: 0)
        draft.toggleMultiOption("iOS", at: 0)
        draft.setOtherText("  watchOS  ", at: 0)
        XCTAssertEqual(draft.answer(for: q1, at: 0), "iOS, daemon, watchOS")
        XCTAssertEqual(draft.answeredCount(for: questions), 1)
        XCTAssertFalse(draft.isComplete(for: questions))

        // Step 2: select option then type Other -> Other overrides single selection cleanly.
        draft.selectSingleOption("Full suite", at: 1)
        XCTAssertEqual(draft.answer(for: q2, at: 1), "Full suite")
        draft.setOtherText("Smoke tests", at: 1)
        XCTAssertEqual(draft.answer(for: q2, at: 1), "Smoke tests")
        XCTAssertTrue(draft.isComplete(for: questions))
        XCTAssertEqual(draft.answers(for: questions), [
            "Select targets": "iOS, daemon, watchOS",
            "Run CI?": "Smoke tests",
        ])

        // Same-request live refresh MUST NOT wipe user typing or selections.
        XCTAssertFalse(draft.sync(requestKey: "M1/1/req-1"))
        XCTAssertEqual(draft.otherText(at: 1), "Smoke tests")

        // Switching to a different pane or request MUST reset draft cleanly.
        XCTAssertTrue(draft.sync(requestKey: "M1/2/req-1"))
        XCTAssertTrue(draft.answers(for: questions).isEmpty)
        XCTAssertEqual(draft.currentStep, 0)
    }

    @MainActor
    func testDecisionGuardScopeKeyResetsAcrossPanesWithSameRequestID() async {
        let model = DecisionGuardModel()
        model.sync(requestID: "req-same", scopeKey: "M/1", settleDelay: 0.15)
        XCTAssertTrue(model.isSettling)
        try? await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertTrue(model.canDecide(requestID: "req-same"))

        // Same scope + same requestID does NOT re-arm settle.
        model.sync(requestID: "req-same", scopeKey: "M/1", settleDelay: 0.15)
        XCTAssertTrue(model.canDecide(requestID: "req-same"))

        // Different pane (`M/2`) reusing the same requestID MUST re-arm the 0.5s settle guard!
        model.sync(requestID: "req-same", scopeKey: "M/2", settleDelay: 0.25)
        XCTAssertTrue(model.isSettling)
        XCTAssertFalse(model.canDecide(requestID: "req-same"))
    }

    // MARK: - 3. Terminal Copying & Selection Output Freeze

    func testCopyTextCodeBlocksExtractsDeduplicatesAndCleansTUI() {
        let reply = """
        Here is the fix:
        ```swift
        let x = 42
        ```
        """
        let output = """
        ```swift
        let x = 42
        ```
        ```bash
        cargo test --all
        ```
        """
        let screen = """
        ╭──────────────────╮
        │ ```json          │
        │ {"ok": true}     │
        │ ```              │
        ╰──────────────────╯
        """
        let cleanedScreen = TerminalCopy.smartClean(screen, stripBoxGutters: true)
        let blocks = CopyTextCodeBlocks.extract(lastReply: reply, lastOutput: output, screen: cleanedScreen)
        XCTAssertEqual(blocks.count, 3, "duplicate swift block must be deduplicated")
        XCTAssertEqual(blocks[0].source, "Last Reply")
        XCTAssertEqual(blocks[0].language, "swift")
        XCTAssertEqual(blocks[0].code, "let x = 42")
        XCTAssertEqual(blocks[1].source, "Last Output")
        XCTAssertEqual(blocks[1].language, "bash")
        XCTAssertEqual(blocks[1].code, "cargo test --all")
        XCTAssertEqual(blocks[2].source, "Screen")
        XCTAssertEqual(blocks[2].language, "json")
        XCTAssertEqual(blocks[2].code, #"{"ok": true}"#)

        XCTAssertEqual(TerminalBufferExtractor.trimTrailingEmptyLines(["a", "b", "  ", ""]), ["a", "b"])
    }

    func testPendingQuestionSubmissionReconcilesRequestIDSafely() {
        let queued = PendingQuestionSubmission(requestID: "req-A", answers: ["DB?": "PostgreSQL"])
        XCTAssertEqual(queued.reconcile(isLiveConnected: false, hasSyncedModel: true, liveRequestID: "req-A"), .wait)
        XCTAssertEqual(queued.reconcile(isLiveConnected: true, hasSyncedModel: false, liveRequestID: nil), .wait)
        XCTAssertEqual(
            queued.reconcile(isLiveConnected: true, hasSyncedModel: true, liveRequestID: "req-A"),
            .submit(requestID: "req-A", answers: ["DB?": "PostgreSQL"])
        )
        XCTAssertEqual(
            queued.reconcile(isLiveConnected: true, hasSyncedModel: true, liveRequestID: nil),
            .clearedRemotely
        )
        XCTAssertEqual(
            queued.reconcile(isLiveConnected: true, hasSyncedModel: true, liveRequestID: "req-B"),
            .superseded(message: PendingQuestionSubmission.supersededMessage)
        )
    }

    @MainActor
    func testPaneHostViewFreezesOutputDuringSelectionAndCapsAt512KiB() {
        let backend = ClothodBackend(configuration: .init(transport: Phase4StubTransport()))
        let store = ModelStore(backend: backend)
        let host = PaneHostView(pane: Pane(id: 1, cols: 80, rows: 24), store: store)

        // Seed initial snapshot.
        host.paneSnapshot(seq: 10, cols: 80, rows: 24, bytes: Data("hello\r\n".utf8))
        let flushesBefore = host.outputFlushCount
        XCTAssertEqual(host.haveSeq, 10)

        // Activate selection freeze -> incoming output buffers without feeding SwiftTerm.
        host.setSelectionFrozenForTesting(true)
        host.paneOutput(seq: 10, bytes: Data("line1\r\n".utf8))
        host.paneOutput(seq: 17, bytes: Data("line2\r\n".utf8))
        XCTAssertEqual(host.outputFlushCount, flushesBefore, "output must not feed while selection is active")
        XCTAssertEqual(host.deferredSelectionByteCount, 14)
        XCTAssertEqual(host.haveSeq, 10)

        // End selection -> deferred output flushes cleanly and advances haveSeq.
        host.setSelectionFrozenForTesting(false)
        XCTAssertEqual(host.deferredSelectionByteCount, 0)
        XCTAssertEqual(host.outputFlushCount, flushesBefore + 1)
        XCTAssertEqual(host.haveSeq, 24)
        XCTAssertTrue(host.readAllBufferText().contains("line2"))

        // Exceeding 512 KiB while frozen drops the buffer cleanly (bounded RAM) and marks overflow.
        host.setSelectionFrozenForTesting(true)
        let bigChunk = Data(repeating: 0x41, count: 300 * 1024)
        host.paneOutput(seq: 24, bytes: bigChunk)
        XCTAssertEqual(host.deferredSelectionByteCount, 300 * 1024)
        XCTAssertFalse(host.deferredSelectionOverflowed)
        host.paneOutput(seq: 24 + UInt64(bigChunk.count), bytes: bigChunk)
        XCTAssertTrue(host.deferredSelectionOverflowed, "must cap selection buffer at 512 KiB")
        XCTAssertEqual(host.deferredSelectionByteCount, 0)
        host.setSelectionFrozenForTesting(false)
        XCTAssertFalse(host.deferredSelectionOverflowed)
    }

    @MainActor
    func testPaneHostViewSelectionFreezePreservesPendingOrder() {
        let backend = ClothodBackend(configuration: .init(transport: Phase4StubTransport()))
        let store = ModelStore(backend: backend)
        let host = PaneHostView(pane: Pane(id: 11, cols: 80, rows: 24), store: store)

        host.paneSnapshot(seq: 100, cols: 80, rows: 24, bytes: Data("INIT\r\n".utf8))
        // Queue pending output (not yet flushed on main runloop).
        let first = Data("FIRST-".utf8)
        let second = Data("SECOND\r\n".utf8)
        host.paneOutput(seq: 100, bytes: first)
        // Activate selection freeze BEFORE the scheduled flush runs, then receive newer output.
        host.setSelectionFrozenForTesting(true)
        host.paneOutput(seq: 100 + UInt64(first.count), bytes: second)
        XCTAssertEqual(host.deferredSelectionByteCount, first.count + second.count)

        // End selection and verify FIRST- precedes SECOND in exact order without interleaving.
        host.setSelectionFrozenForTesting(false)
        XCTAssertEqual(host.haveSeq, 100 + UInt64(first.count + second.count))
        let screen = host.readAllBufferText()
        XCTAssertTrue(screen.contains("FIRST-SECOND"), "expected FIRST-SECOND in order, got:\n\(screen)")
        XCTAssertFalse(screen.contains("SECOND\nFIRST-") || screen.contains("SECONDFIRST-"))
    }

    @MainActor
    func testPaneHostViewSelectionFreezeSnapshotPlusDeltaAndOverflow() {
        let backend = ClothodBackend(configuration: .init(transport: Phase4StubTransport()))
        let store = ModelStore(backend: backend)
        let host = PaneHostView(pane: Pane(id: 12, cols: 80, rows: 24), store: store)

        // 1. Snapshot + post-snapshot delta during selection must apply BOTH in order and advance haveSeq.
        host.setSelectionFrozenForTesting(true)
        host.paneSnapshot(seq: 500, cols: 80, rows: 24, bytes: Data("SNAP_BASE\r\n".utf8))
        let delta = Data("POST_SNAP_DELTA\r\n".utf8)
        host.paneOutput(seq: 500, bytes: delta)
        XCTAssertEqual(host.deferredSelectionByteCount, delta.count)
        XCTAssertFalse(host.deferredSelectionOverflowed)

        host.setSelectionFrozenForTesting(false)
        XCTAssertEqual(host.haveSeq, 500 + UInt64(delta.count))
        let screen = host.readAllBufferText()
        XCTAssertTrue(screen.contains("SNAP_BASE"), "missing snapshot base:\n\(screen)")
        XCTAssertTrue(screen.contains("POST_SNAP_DELTA"), "missing post-snapshot delta:\n\(screen)")

        // 2. Snapshot + post-snapshot overflow (>512 KiB) must clear snapshot & buffer and reset haveSeq for resync.
        host.setSelectionFrozenForTesting(true)
        host.paneSnapshot(seq: 900, cols: 80, rows: 24, bytes: Data("STALE_SNAP\r\n".utf8))
        let big = Data(repeating: 0x42, count: 300 * 1024)
        host.paneOutput(seq: 900, bytes: big)
        host.paneOutput(seq: 900 + UInt64(big.count), bytes: big)
        XCTAssertTrue(host.deferredSelectionOverflowed)
        XCTAssertEqual(host.deferredSelectionByteCount, 0)

        host.setSelectionFrozenForTesting(false)
        XCTAssertFalse(host.deferredSelectionOverflowed)
        XCTAssertNil(host.haveSeq, "overflow after snapshot must reset haveSeq for resync instead of applying stale snapshot")
        XCTAssertFalse(host.readAllBufferText().contains("STALE_SNAP"))
    }

    // MARK: - 4. Fast Image Paste, Text Paste Router, Paste History, Trackpad Scrub & Command Jump

    func testImagePasteDownscaleRGBGrayscaleWideGamutAndAlpha() throws {
        // 1. Oversized opaque RGB (3000x1500) -> downscaled to 2048x1024 JPEG.
        let rgb = try makeTestCGImage(width: 3000, height: 1500, colorSpace: CGColorSpaceCreateDeviceRGB(), alpha: false)
        let preparedRGB = try XCTUnwrap(ImagePaste.prepareImage(cgImage: rgb))
        XCTAssertEqual(preparedRGB.width, 2048)
        XCTAssertEqual(preparedRGB.height, 1024)
        XCTAssertEqual(preparedRGB.fileExtension, "jpg")
        XCTAssertLessThanOrEqual(preparedRGB.data.count, TerminalPaste.maxPasteFileBytes)

        // 2. Transparent RGBA image -> preserved as PNG.
        let alphaImg = try makeTestCGImage(width: 200, height: 100, colorSpace: CGColorSpaceCreateDeviceRGB(), alpha: true)
        let preparedAlpha = try XCTUnwrap(ImagePaste.prepareImage(cgImage: alphaImg))
        XCTAssertEqual(preparedAlpha.fileExtension, "png")
        XCTAssertEqual(preparedAlpha.data.prefix(4), Data([0x89, 0x50, 0x4e, 0x47]))

        // 3. Grayscale oversized image -> safely downscaled via RGB color space without failure.
        let gray = try makeTestCGImage(width: 2600, height: 1300, colorSpace: CGColorSpaceCreateDeviceGray(), alpha: false)
        let preparedGray = try XCTUnwrap(ImagePaste.prepareImage(cgImage: gray))
        XCTAssertEqual(preparedGray.width, 2048)
        XCTAssertEqual(preparedGray.height, 1024)
        XCTAssertEqual(preparedGray.fileExtension, "jpg")

        // 4. Wide-gamut Display P3 image -> handled cleanly.
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            let wide = try makeTestCGImage(width: 2400, height: 1200, colorSpace: p3, alpha: false)
            let preparedWide = try XCTUnwrap(ImagePaste.prepareImage(cgImage: wide))
            XCTAssertEqual(preparedWide.width, 2048)
            XCTAssertEqual(preparedWide.height, 1024)
        }
    }

    func testTextPasteRouterThresholdsAndStrictUnknownMethodFallback() {
        XCTAssertEqual(TextPasteRouter.route(text: "ls -la", supportsPanePaste: true), .terminalDirect)
        XCTAssertEqual(TextPasteRouter.route(text: "line1\nline2", supportsPanePaste: true), .rpcPaste)
        XCTAssertEqual(TextPasteRouter.route(text: String(repeating: "a", count: 1500), supportsPanePaste: true), .rpcPaste)
        XCTAssertEqual(TextPasteRouter.route(text: "line1\nline2", supportsPanePaste: false), .terminalDirect)

        let large = String(repeating: "x", count: TerminalPaste.largePasteThreshold + 10)
        XCTAssertEqual(TextPasteRouter.route(text: large, supportsPanePaste: true), .promptLarge(byteCount: large.utf8.count))
        XCTAssertEqual(TextPasteRouter.route(text: large, supportsPanePaste: false), .terminalDirect)

        let over2MiB = String(repeating: "y", count: TerminalPaste.maxPasteTextBytes + 1)
        XCTAssertEqual(TextPasteRouter.route(text: over2MiB, supportsPanePaste: true), .rejectTooLargeInline(canPasteAsFile: true))
        XCTAssertEqual(TextPasteRouter.route(text: over2MiB, supportsPanePaste: false), .rejectTooLargeInline(canPasteAsFile: false))

        let over4MiB = String(repeating: "z", count: TerminalPaste.maxPasteFileBytes + 1)
        XCTAssertEqual(TextPasteRouter.route(text: over4MiB, supportsPanePaste: true), .rejectTooLargeInline(canPasteAsFile: false))

        // Strict fallback rule: ONLY BackendError(code: "unknown_method") may fall back to raw terminal paste.
        XCTAssertTrue(TextPasteRouter.shouldFallbackToRawPaste(on: BackendError(code: "unknown_method", message: "no pane.paste")))
        XCTAssertFalse(TextPasteRouter.shouldFallbackToRawPaste(on: BackendError(code: "bad_request", message: "too big")))
        XCTAssertFalse(TextPasteRouter.shouldFallbackToRawPaste(on: BackendError(code: "internal", message: "boom")))
        XCTAssertFalse(TextPasteRouter.shouldFallbackToRawPaste(on: NSError(domain: "test", code: 1)))
    }

    @MainActor
    func testPasteHistoryStoreTrackpadScrubAndCommandJump() {
        let store = PasteHistoryStore.shared
        store.clear()
        defer { store.clear() }
        store.record("first")
        store.record("second")
        store.record("first")
        XCTAssertEqual(store.items.map(\.text), ["first", "second"], "deduplicates and moves to MRU head")

        // Trackpad Cursor Scrub step emission.
        var scrub = TrackpadScrubCalculator(stepDistance: 18)
        XCTAssertTrue(scrub.update(translation: CGPoint(x: 10, y: 0)).isEmpty)
        XCTAssertEqual(scrub.update(translation: CGPoint(x: 40, y: 0)), [.right, .right])
        XCTAssertEqual(scrub.update(translation: CGPoint(x: 40, y: -22)), [.up])
        XCTAssertEqual(scrub.update(translation: CGPoint(x: 15, y: -22)), [.left])
        scrub.reset()
        XCTAssertEqual(scrub.update(translation: CGPoint(x: 0, y: 20)), [.down])

        // OSC 133 Command Jump target row calculation.
        let marks: [CommandMark] = [
            CommandMark(index: 1, command: "ls", startedAt: 100, endedAt: 100.12, exitCode: 0, rowStart: 10, rowEnd: 15),
            CommandMark(index: 2, command: "git status", startedAt: 200, endedAt: 200.40, exitCode: 0, rowStart: 40, rowEnd: 55),
            CommandMark(index: 3, command: "cargo test", startedAt: 300, endedAt: 300.90, exitCode: 1, rowStart: 80, rowEnd: 95),
        ]
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 90, totalLines: 120, direction: .previous), 80)
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 80, totalLines: 120, direction: .previous), 40)
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 10, totalLines: 120, direction: .previous), nil)
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 10, totalLines: 120, direction: .next), 40)
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 80, totalLines: 120, direction: .next), nil)
    }

    // MARK: - 5. Metal GPU Renderer, 120Hz Output Coalescing & ClothoZstd on iOS

    @MainActor
    func testMetalRendererDefaultAndSafeFallback() {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: TerminalPreferences.useMetalKey)
        defer {
            if let original { defaults.set(original, forKey: TerminalPreferences.useMetalKey) }
            else { defaults.removeObject(forKey: TerminalPreferences.useMetalKey) }
        }
        defaults.removeObject(forKey: TerminalPreferences.useMetalKey)
        XCTAssertTrue(TerminalPreferences.useMetal, "Metal GPU acceleration must default to true")

        let backend = ClothodBackend(configuration: .init(transport: Phase4StubTransport()))
        let store = ModelStore(backend: backend)
        let host = PaneHostView(pane: Pane(id: 1, cols: 80, rows: 24), store: store)

        // Turning Metal off always succeeds cleanly without crashing.
        TerminalPreferences.useMetal = false
        host.applyMetalRenderer()
        XCTAssertFalse(host.isMetalActive)

        // Turning Metal back on either activates Metal or falls back cleanly to CoreGraphics.
        TerminalPreferences.useMetal = true
        host.applyMetalRenderer()
        // Never crashes regardless of Simulator GPU capability.
    }

    @MainActor
    func testOutputCoalescingZeroLatencyIdleAndBurstBatching() async {
        let backend = ClothodBackend(configuration: .init(transport: Phase4StubTransport()))
        let store = ModelStore(backend: backend)
        let host = PaneHostView(pane: Pane(id: 1, cols: 80, rows: 24), store: store)

        // First chunk after idle (>8ms since init) flushes on the immediate next main turn (0ms added delay).
        try? await Task.sleep(nanoseconds: 15_000_000)
        host.paneOutput(seq: 0, bytes: Data("A".utf8))
        await Task.yield()
        try? await Task.sleep(nanoseconds: 5_000_000)
        let afterFirst = host.outputFlushCount
        XCTAssertEqual(afterFirst, 1, "idle keystroke echo must flush immediately")

        // Rapid burst within <8ms coalesces multiple chunks into a single flush.
        host.paneOutput(seq: 1, bytes: Data("B".utf8))
        host.paneOutput(seq: 2, bytes: Data("C".utf8))
        host.paneOutput(seq: 3, bytes: Data("D".utf8))
        host.paneOutput(seq: 4, bytes: Data("E".utf8))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(host.outputFlushCount, afterFirst + 1, "rapid burst chunks must coalesce into 1 batched flush")
        XCTAssertEqual(host.haveSeq, 5)
    }

    func testClothoZstdDecompressesOnIOS() throws {
        // Minimal valid RFC 8878 zstd frame encoding "hello clotho" (raw literal block, magic 0xFD2FB528).
        // Header: 28 B5 2F FD (magic), 20 (single-segment, 1-byte FCS), 0C (content size 12),
        // Block header: (12 << 3) | 1 = 0x61 0x00 0x00 (last=1, type=raw(0), size=12), followed by "hello clotho".
        let frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x0C, 0x61, 0x00, 0x00]) + Data("hello clotho".utf8)
        let decoded = try ZstdDecoder.decompress(frame)
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), "hello clotho")
        XCTAssertThrowsError(try ZstdDecoder.decompress(Data()))
        XCTAssertThrowsError(try ZstdDecoder.decompress(Data([0x00, 0x01, 0x02])))
        XCTAssertEqual(Hello.Feature.snapshotZstd.rawValue, "snapshot.zstd")
        XCTAssertEqual(Hello.Feature.agentQuestions.rawValue, "agent.questions")
        XCTAssertEqual(Hello.Feature.panePaste.rawValue, "pane.paste")
    }

    // MARK: - Helpers

    private func makeTestCGImage(width: Int, height: Int, colorSpace: CGColorSpace, alpha: Bool) throws -> CGImage {
        let bitmapInfo: UInt32
        if colorSpace.model == .monochrome {
            bitmapInfo = CGImageAlphaInfo.none.rawValue
        } else if alpha {
            bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        } else {
            bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
        }
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "Phase4Tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "CGContext creation failed"])
        }
        if alpha {
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 0.5)
            ctx.fill(CGRect(x: 10, y: 10, width: width / 2, height: height / 2))
        } else if colorSpace.model == .monochrome {
            ctx.setFillColor(gray: 0.5, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        } else {
            ctx.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(ctx.makeImage())
    }
}

private final class Phase4StubTransport: ClothodTransport {
    var name: String { "phase4-stub" }
    var maxReconnectDelay: TimeInterval { 5 }
    var heartbeatInterval: TimeInterval? { nil }
    func open(progress: @escaping @Sendable (String) -> Void) throws -> ByteStream {
        throw CancellationError()
    }
}
