import AppKit
import ClothoFake
import ClothoKit
import UserNotifications
import XCTest
@testable import Clotho

@MainActor
final class Phase4MacTests: XCTestCase {
    private var savedSettleDelay: TimeInterval = DecisionGuard.defaultSettleDelay
    private var savedCopyOnSelect: Bool = false
    private var savedUseMetal: Bool = true

    override func setUp() {
        _ = NSApplication.shared
        savedSettleDelay = AskBar.settleDelay
        savedCopyOnSelect = TerminalPreferences.copyOnSelect
        savedUseMetal = TerminalPreferences.useMetal
    }

    override func tearDown() {
        AskBar.settleDelay = savedSettleDelay
        TerminalPreferences.copyOnSelect = savedCopyOnSelect
        TerminalPreferences.useMetal = savedUseMetal
    }

    private func makeKeyEvent(_ keyCode: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags, windowNumber: Int = 0) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: mods,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: chars,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    // MARK: 1. AskBar Structured Multiple-Choice Questions & ExitPlanMode + DecisionGuard

    func testAskBarStructuredQuestionSingleSelectHotkeysAndDecisionGuard() async throws {
        AskBar.settleDelay = 0.25
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.close() }

        let backend = FakeBackend(extraFeatures: ["agent.decide", "agent.questions"])
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }
        let created = try await backend.createWorkspace(name: "Q", spawn: SpawnOptions(command: ["/bin/sleep", "10"]))
        try await Task.sleep(nanoseconds: 50_000_000)

        let host = PaneHostView(pane: store.state.pane(created.pane)!, store: store, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 380)
        win.contentView!.addSubview(host)
        host.isFocusedPane = true

        var receivedAnswers: [(String, [String: String])] = []
        host.onAnswer = { reqID, answers in receivedAnswers.append((reqID, answers)) }

        let qReq = PermissionRequest(
            id: "req-q1",
            tool: "AskUserQuestion",
            summary: "Which DB?",
            reqKind: .question,
            questions: [
                AskQuestion(
                    question: "Which \u{1b}[31mDB\u{1b}[0m should we use?",
                    header: "Storage",
                    multiSelect: false,
                    options: [
                        AskQuestionOption(label: "PostgreSQL", description: "Relational with JSONB"),
                        AskQuestionOption(label: "SQLite", description: "Embedded single file"),
                        AskQuestionOption(label: "DuckDB", description: "Analytics"),
                    ]
                )
            ]
        )
        host.chrome = PaneChrome(
            agent: AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [qReq]),
            canDecide: true
        )
        host.layoutSubtreeIfNeeded()

        let bar = try XCTUnwrap(host.askBar)
        XCTAssertTrue(bar.hasStructuredQuestions)
        XCTAssertEqual(bar.structuredOptionButtons.count, 3)
        // Untrusted ANSI escapes are neutralized via DiffText.display (no raw ESC byte).
        XCTAssertFalse(bar.label.stringValue.contains("\u{1b}"))
        XCTAssertEqual(bar.label.stringValue, "Storage: " + DiffText.display("Which \u{1b}[31mDB\u{1b}[0m should we use?"))
        XCTAssertEqual(bar.structuredOptionDescriptions[0].stringValue, "Relational with JSONB")

        // 0.5s DecisionGuard blocks clicks AND ⌘1/⌘2/⌘3 hotkeys while settling!
        XCTAssertTrue(win.makeFirstResponder(host.terminal))
        XCTAssertFalse(bar.isEnabled)
        XCTAssertFalse(bar.structuredOptionButtons[0].isEnabled)
        XCTAssertTrue(PaneHostView.handleAskKey(makeKeyEvent(19, "2", .command, windowNumber: win.windowNumber), firstResponder: host.terminal))
        bar.structuredOptionButtons[0].performClick(nil)
        XCTAssertTrue(receivedAnswers.isEmpty, "DecisionGuard must block clicks and ⌘2 while settling")

        // After settle delay elapses, ⌘2 selects option 2 ("SQLite") cleanly!
        try await Task.sleep(nanoseconds: 320_000_000)
        XCTAssertTrue(bar.isEnabled)
        XCTAssertTrue(bar.structuredOptionButtons[1].isEnabled)
        XCTAssertTrue(PaneHostView.handleAskKey(makeKeyEvent(19, "2", .command, windowNumber: win.windowNumber), firstResponder: host.terminal))
        XCTAssertEqual(receivedAnswers.count, 1)
        XCTAssertEqual(receivedAnswers[0].0, "req-q1")
        XCTAssertEqual(receivedAnswers[0].1, ["Which \u{1b}[31mDB\u{1b}[0m should we use?": "SQLite"])
    }

    func testAskBarMultiSelectMultiQuestionStepperOtherAndPlanReview() {
        AskBar.settleDelay = 0
        let multiReq = PermissionRequest(
            id: "req-multi",
            tool: "AskUserQuestion",
            reqKind: .question,
            questions: [
                AskQuestion(
                    question: "Features to enable?",
                    multiSelect: true,
                    options: [
                        AskQuestionOption(label: "Metal", description: "GPU"),
                        AskQuestionOption(label: "Zstd", description: "Compressed snapshots"),
                    ]
                ),
                AskQuestion(
                    question: "Target branch?",
                    multiSelect: false,
                    options: [
                        AskQuestionOption(label: "main"),
                        AskQuestionOption(label: "release"),
                    ]
                ),
            ]
        )
        let bar = AskBar(multiReq)
        bar.frame = NSRect(x: 0, y: 0, width: 640, height: bar.preferredHeight)
        bar.layoutSubtreeIfNeeded()

        var submitted: [String: String]?
        bar.onAnswer = { _, ans in submitted = ans }

        XCTAssertEqual(bar.questionStepLabel.stringValue, "1 of 2")
        XCTAssertFalse(bar.questionBackButton.isEnabled)
        XCTAssertFalse(bar.questionNextButton.isHidden)

        // Toggle both checkboxes in multi-select question 1.
        XCTAssertTrue(bar.selectStructuredOption(at: 0))
        XCTAssertTrue(bar.selectStructuredOption(at: 1))
        XCTAssertEqual(bar.selectedAnswers["Features to enable?"], "Metal, Zstd")

        // Step to question 2, then test Back -> Next, then type custom "Other…" and submit.
        bar.questionNextButton.performClick(nil)
        XCTAssertEqual(bar.questionStepLabel.stringValue, "2 of 2")
        XCTAssertTrue(bar.questionBackButton.isEnabled)
        bar.questionBackButton.performClick(nil)
        XCTAssertEqual(bar.questionStepLabel.stringValue, "1 of 2")
        bar.questionNextButton.performClick(nil)

        bar.otherField.stringValue = "mac/phase4"
        bar.otherSendButton.performClick(nil)
        XCTAssertEqual(submitted, [
            "Features to enable?": "Metal, Zstd",
            "Target branch?": "mac/phase4",
        ])

        // ExitPlanMode (`reqKind == .plan`): Approve Plan + Request Changes… (feedback on deny).
        let planReq = PermissionRequest(id: "req-plan", tool: "ExitPlanMode", summary: "Refactor cache", reqKind: .plan)
        let planBar = AskBar(planReq)
        planBar.frame = NSRect(x: 0, y: 0, width: 640, height: planBar.preferredHeight)
        planBar.layoutSubtreeIfNeeded()
        XCTAssertEqual(planBar.allow.title, "Approve Plan")
        XCTAssertEqual(planBar.deny.title, "Request Changes…")
        XCTAssertEqual(planBar.label.stringValue, "Plan ready to review: Refactor cache")

        var planDecisions: [(PermissionDecision, String?)] = []
        planBar.onDecide = { _, dec, msg in planDecisions.append((dec, msg)) }
        planBar.deny.performClick(nil)
        XCTAssertTrue(planBar.isDenyingWithReason, "clicking Request Changes… opens inline feedback field")
        planBar.reasonField.stringValue = "Add unit tests first"
        planBar.reasonSubmit.performClick(nil)
        XCTAssertEqual(planDecisions.count, 1)
        XCTAssertEqual(planDecisions[0].0, .deny)
        XCTAssertEqual(planDecisions[0].1, "Add unit tests first")
    }

    // MARK: 2. TriagePopover & OverviewQuickLookDrawer Question / Plan + DecisionGuard

    func testTriagePopoverAndQuickLookQuestionAndPlanWithDecisionGuard() throws {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let qReq = PermissionRequest(
            id: "q-card",
            tool: "AskUserQuestion",
            reqKind: .question,
            questions: [
                AskQuestion(question: "Ship tonight?", options: [
                    AskQuestionOption(label: "Yes", description: "Deploy now"),
                    AskQuestionOption(label: "Tomorrow", description: "Wait for QA"),
                ])
            ]
        )
        let agent = AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [qReq], needsUser: true)
        let entry = AgentEntry(machine: "local", machineName: "Mac", pane: 5, workspace: nil, tab: nil,
                               paneTitle: "work", tabTitle: "work", info: agent, canReply: true)

        let app = AppDelegate()
        let triage = TriagePopoverController(app: app)
        triage.loadView()
        var answered: [String: String]?
        triage.onAnswer = { _, _, _, ans in answered = ans }
        triage.armGuard(cardKey: "local|5", requestID: "q-card", now: now)

        // Blocked within 0.5s settle window.
        XCTAssertFalse(triage.performAnswer(cardKey: "local|5", entry: entry, request: qReq,
                                            answers: ["Ship tonight?": "Yes"], now: now.addingTimeInterval(0.2)))
        XCTAssertNil(answered)
        // Allowed after 0.5s settle window.
        XCTAssertTrue(triage.performAnswer(cardKey: "local|5", entry: entry, request: qReq,
                                           answers: ["Ship tonight?": "Yes"], now: now.addingTimeInterval(0.6)))
        XCTAssertEqual(answered, ["Ship tonight?": "Yes"])

        // OverviewQuickLookDrawer structured question + plan + DecisionGuard.
        let drawer = OverviewQuickLookDrawer()
        var qlAnswers: [String: String]?
        drawer.onAnswer = { _, _, ans in qlAnswers = ans }
        let card = try XCTUnwrap(OverviewCard(entry))
        drawer.update(OverviewQuickLookDetail(card: card, agent: agent, canDecide: true, canReply: true,
                                              peekLines: [], changedFiles: []), now: now)
        XCTAssertFalse(drawer.structuredQuestionStack.isHidden)
        XCTAssertFalse(drawer.submitAnswers(["Ship tonight?": "Tomorrow"], now: now.addingTimeInterval(0.1)),
                       "blocked while settling")
        XCTAssertNil(qlAnswers)
        XCTAssertTrue(drawer.submitAnswers(["Ship tonight?": "Tomorrow"], now: now.addingTimeInterval(0.6)))
        XCTAssertEqual(qlAnswers, ["Ship tonight?": "Tomorrow"])

        // Plan review in OverviewQuickLookDrawer.
        let planReq = PermissionRequest(id: "p-card", tool: "ExitPlanMode", summary: "Plan A", reqKind: .plan)
        let planAgent = AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [planReq], needsUser: true)
        drawer.update(OverviewQuickLookDetail(card: card, agent: planAgent, canDecide: true, canReply: true,
                                              peekLines: [], changedFiles: []), now: now)
        XCTAssertEqual(drawer.askTitleLabel.stringValue, "Plan ready to review")
        XCTAssertEqual(drawer.allowButton.title, "Approve Plan")
        XCTAssertEqual(drawer.denyReasonButton.title, "Request Changes…")
    }

    // MARK: 3. macOS Notification Categories, Dynamic Question Actions, & Empty Entitlements

    func testNotificationCategoriesDynamicChoicesDelegateAndEmptyEntitlements() async throws {
        // Static categories include `agent.plan`.
        let categories = AppDelegate.notificationCategories()
        let planCat = try XCTUnwrap(categories.first { $0.identifier == AppDelegate.planCategory })
        XCTAssertEqual(planCat.actions.map(\.identifier), ["approve_plan", "request_changes", "mute"])
        XCTAssertEqual(planCat.actions[0].title, "Approve Plan")
        XCTAssertEqual(planCat.actions[1].title, "Request Changes…")

        // Dynamic question category for 1..3 single-select options + Other…
        let q = AskQuestion(question: "Pick cache?", options: [
            AskQuestionOption(label: "Redis\u{1b}[31m"),
            AskQuestionOption(label: "Memory"),
        ])
        let dynCat = try XCTUnwrap(AppDelegate.dynamicQuestionCategory(requestID: "req-99", question: q))
        XCTAssertEqual(dynCat.actions.map(\.identifier), ["choice_0", "choice_1", "choice_other"])
        XCTAssertFalse(dynCat.actions[0].title.contains("\u{1b}"), "raw ESC neutralized via DiffText.display")
        XCTAssertEqual(dynCat.actions[0].title, DiffText.display("Redis\u{1b}[31m"))
        XCTAssertEqual(dynCat.actions[1].title, "Memory")
        XCTAssertEqual(dynCat.actions[2].title, "Other…")
        XCTAssertTrue(dynCat.actions[2] is UNTextInputNotificationAction)

        // Multi-select or >3 options do not create a dynamic single-choice banner category.
        let multiQ = AskQuestion(question: "Multi?", multiSelect: true, options: [AskQuestionOption(label: "A")])
        XCTAssertNil(AppDelegate.dynamicQuestionCategory(requestID: "req-m", question: multiQ))

        // Interruption level is strictly `.active` or `.passive` (NEVER `.timeSensitive`).
        let notice = AgentNotice(kind: "claude", state: "waiting", machine: "Mac", workspace: "Clotho",
                                 project: "clotho", duration: nil, result: nil, tool: "AskUserQuestion",
                                 toolInput: nil, needsUser: true, tab: "phase4", reqKind: .question, questions: [q])
        let actionContent = AppDelegate.makeNotificationContent(notice, machine: "local", workspaceID: 1, pane: 2,
                                                                tier: .action, category: dynCat.identifier,
                                                                request: "req-99", sound: true)
        XCTAssertEqual(actionContent.interruptionLevel, .active)
        let reviewContent = AppDelegate.makeNotificationContent(notice, machine: "local", workspaceID: 1, pane: 2,
                                                                tier: .review, category: AppDelegate.reviewCategory,
                                                                request: nil, sound: false)
        XCTAssertEqual(reviewContent.interruptionLevel, .passive)

        // Delegate action dispatch calls `agent.decide` with structured `answers` and plan decisions!
        let backend = FakeBackend(extraFeatures: ["agent.decide", "agent.questions"])
        let app = AppDelegate()
        let session = MachineConnection(machine: .local, backend: backend)
        app.connections[AppDelegate.localKey] = session
        try await session.store.start()
        defer { session.store.stop() }
        let ws = try await backend.createWorkspace(name: "N", spawn: SpawnOptions(command: ["/bin/sleep", "10"]))

        backend.setAgent(ws.pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [
            PermissionRequest(id: "req-99", tool: "AskUserQuestion", reqKind: .question, questions: [q])
        ]))
        app.handleNotificationAction(
            machine: AppDelegate.localKey, pane: ws.pane, action: "choice_1", text: nil, request: "req-99",
            userInfo: ["question": "Pick cache?", "choices": ["Redis", "Memory"]]
        )
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.decisionHistory.last?.request, "req-99")
        XCTAssertEqual(backend.decisionHistory.last?.decision, .allow)
        XCTAssertEqual(backend.decisionHistory.last?.answers, ["Pick cache?": "Memory"])

        backend.setAgent(ws.pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [
            PermissionRequest(id: "req-100", tool: "AskUserQuestion", reqKind: .question, questions: [q])
        ]))
        app.handleNotificationAction(
            machine: AppDelegate.localKey, pane: ws.pane, action: "choice_other", text: "SQLite", request: "req-100",
            userInfo: ["question": "Pick cache?", "choices": ["Redis", "Memory"]]
        )
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.decisionHistory.last?.answers, ["Pick cache?": "SQLite"])

        backend.setAgent(ws.pane, AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [
            PermissionRequest(id: "req-p", tool: "ExitPlanMode", reqKind: .plan)
        ]))
        app.handleNotificationAction(machine: AppDelegate.localKey, pane: ws.pane, action: "request_changes",
                                     text: "Simplify step 2", request: "req-p")
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(backend.decisionHistory.last?.decision, .deny)
        XCTAssertEqual(backend.decisionHistory.last?.message, "Simplify step 2")

        // Verify `mac/Resources/Clotho.entitlements` stays empty (`<dict/>`)!
        let repoMac = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let entitlementsURL = repoMac.appendingPathComponent("Resources/Clotho.entitlements")
        let entitlementsText = try String(contentsOf: entitlementsURL, encoding: .utf8)
        XCTAssertTrue(entitlementsText.contains("<dict/>"), "mac/Resources/Clotho.entitlements must stay empty")
        XCTAssertFalse(entitlementsText.contains("time-sensitive"), "NO time-sensitive entitlement on macOS")
    }

    // MARK: 4. Terminal Copying Overhaul (Vim Copy Mode, Mouse-Mode Pill, OSC 133 Command Jump)

    func testCopyModeEngineMotionsSearchVisualSelectAndYank() {
        let lines = [
            "alpha beta gamma",
            "second line here",
            "third target word",
            "fourth target line",
        ]
        var engine = CopyModeEngine(lines: lines, cols: 40, viewportRows: 4, startRow: 3, startCol: 0)
        XCTAssertEqual(engine.statusText, "COPY MODE")

        // g -> top, G -> bottom, k/j/h/l, w/b, 0/$
        XCTAssertEqual(engine.handleKey(characters: "g", keyCode: 5, control: false), .none)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 0, col: 0))
        XCTAssertEqual(engine.handleKey(characters: "w", keyCode: 13, control: false), .none)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 0, col: 6)) // "beta"
        XCTAssertEqual(engine.handleKey(characters: "b", keyCode: 11, control: false), .none)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 0, col: 0))
        XCTAssertEqual(engine.handleKey(characters: "$", keyCode: 21, control: false), .none)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 0, col: 15))
        XCTAssertEqual(engine.handleKey(characters: "0", keyCode: 29, control: false), .none)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 0, col: 0))

        // Ctrl-d / Ctrl-u half-page jumps
        XCTAssertEqual(engine.handleKey(characters: "d", keyCode: 2, control: true), .none)
        XCTAssertEqual(engine.cursor.row, 2)
        XCTAssertEqual(engine.handleKey(characters: "u", keyCode: 32, control: true), .none)
        XCTAssertEqual(engine.cursor.row, 0)

        // `/` search + `n` / `N`
        _ = engine.handleKey(characters: "/", keyCode: 44, control: false)
        XCTAssertTrue(engine.isSearching)
        for ch in "target" { _ = engine.handleKey(characters: String(ch), keyCode: 0, control: false) }
        _ = engine.handleKey(characters: "\r", keyCode: 36, control: false)
        XCTAssertFalse(engine.isSearching)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 2, col: 6))
        _ = engine.handleKey(characters: "n", keyCode: 45, control: false)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 3, col: 7))
        _ = engine.handleKey(characters: "N", keyCode: 45, control: false)
        XCTAssertEqual(engine.cursor, CopyModeEngine.Position(row: 2, col: 6))

        // Character-wise visual select (`v`) + `y` yank
        _ = engine.handleKey(characters: "v", keyCode: 9, control: false)
        XCTAssertEqual(engine.statusText, "COPY MODE · VISUAL")
        for _ in 0..<5 { _ = engine.handleKey(characters: "l", keyCode: 37, control: false) }
        XCTAssertEqual(engine.handleKey(characters: "y", keyCode: 16, control: false), .yank("target"))

        // Line-wise visual select (`V`) + Return yank
        _ = engine.handleKey(characters: "g", keyCode: 5, control: false)
        _ = engine.handleKey(characters: "V", keyCode: 9, control: false)
        XCTAssertEqual(engine.statusText, "COPY MODE · LINE")
        _ = engine.handleKey(characters: "j", keyCode: 38, control: false)
        let yanked = engine.handleKey(characters: "\r", keyCode: 36, control: false)
        if case .yank(let text) = yanked {
            XCTAssertTrue(text.contains("alpha beta gamma"))
            XCTAssertTrue(text.contains("second line here"))
        } else {
            XCTFail("expected yank action")
        }

        // Esc & q exit
        XCTAssertEqual(engine.handleKey(characters: "q", keyCode: 12, control: false), .exit)
        XCTAssertEqual(engine.handleKey(characters: nil, keyCode: 53, control: false), .exit)
    }

    func testPaneHeaderMouseModePillAndOSC133CommandJump() {
        let header = PaneHeader()
        header.frame = NSRect(x: 0, y: 0, width: 420, height: PaneHeader.height)
        header.layoutSubtreeIfNeeded()
        XCTAssertTrue(header.mouseModePill.isHidden)

        var toggled = 0
        header.onToggleSelectMode = { toggled += 1 }
        header.updateMouseMode(active: true, selectMode: false)
        header.layoutSubtreeIfNeeded()
        XCTAssertFalse(header.mouseModePill.isHidden)
        XCTAssertEqual(header.mouseModePill.attributedTitle.string, "Mouse")
        XCTAssertTrue(header.mouseModePill.toolTip?.contains("⌥-drag") == true)

        header.mouseModePill.performClick(nil)
        XCTAssertEqual(toggled, 1)

        header.updateMouseMode(active: true, selectMode: true)
        header.layoutSubtreeIfNeeded()
        XCTAssertEqual(header.mouseModePill.attributedTitle.string, "Select Mode")

        // OSC 133 CommandJump target rows (normal + trimmed scrollback offset).
        let marks = [
            CommandMark(index: 1, command: "ls", startedAt: 1, rowStart: 10, rowEnd: 15),
            CommandMark(index: 2, command: "pwd", startedAt: 2, rowStart: 30, rowEnd: 32),
            CommandMark(index: 3, command: "git status", startedAt: 3, rowStart: 60, rowEnd: 70),
        ]
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 55, totalLines: 100, direction: .previous), 30)
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 30, totalLines: 100, direction: .previous), 10)
        XCTAssertNil(CommandJump.targetRow(commands: marks, currentTop: 10, totalLines: 100, direction: .previous))
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 10, totalLines: 100, direction: .next), 30)
        XCTAssertEqual(CommandJump.targetRow(commands: marks, currentTop: 30, totalLines: 100, direction: .next), 60)
        XCTAssertNil(CommandJump.targetRow(commands: marks, currentTop: 60, totalLines: 100, direction: .next))
    }

    // MARK: 5. Fast Image Paste Downscale/Encoding, Large Paste Bar, & PasteHistoryPopover

    func testFastImagePasteDownscaleAndAlphaDetection() throws {
        // 1. Oversized opaque 3000x1500 image -> downscaled to 2048x1024 JPEG (.jpg) <= 4 MiB.
        let opaqueRep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 3000, pixelsHigh: 1500,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: opaqueRep) {
            NSGraphicsContext.current = ctx
            NSColor.systemBlue.setFill()
            NSRect(x: 0, y: 0, width: 3000, height: 1500).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let rawOpaque = try XCTUnwrap(opaqueRep.representation(using: .png, properties: [:]))
        let preparedOpaque = try XCTUnwrap(ImagePaste.prepareImage(from: rawOpaque))
        XCTAssertEqual(preparedOpaque.fileExtension, "jpg", "opaque images encode as JPEG 0.85")
        XCTAssertEqual(preparedOpaque.width, 2048)
        XCTAssertEqual(preparedOpaque.height, 1024)
        XCTAssertLessThanOrEqual(preparedOpaque.data.count, TerminalPaste.maxPasteFileBytes)

        // 2. Transparent 200x100 image -> preserved as PNG (.png) without upscaling.
        let alphaRep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: alphaRep) {
            NSGraphicsContext.current = ctx
            NSColor.clear.setFill()
            NSRect(x: 0, y: 0, width: 200, height: 100).fill()
            NSColor.red.withAlphaComponent(0.5).setFill()
            NSRect(x: 20, y: 20, width: 60, height: 60).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let rawAlpha = try XCTUnwrap(alphaRep.representation(using: .png, properties: [:]))
        let preparedAlpha = try XCTUnwrap(ImagePaste.prepareImage(from: rawAlpha))
        XCTAssertEqual(preparedAlpha.fileExtension, "png", "images with alpha preserve PNG")
        XCTAssertEqual(preparedAlpha.width, 200)
        XCTAssertEqual(preparedAlpha.height, 100)
    }

    func testLargePastePromptAndPasteHistoryPopover() async throws {
        let backend = FakeBackend(extraFeatures: ["pane.paste"])
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }
        let ws = try await backend.createWorkspace(name: "P", spawn: SpawnOptions(command: ["/bin/sleep", "10"]))
        try await Task.sleep(nanoseconds: 40_000_000)

        let host = PaneHostView(pane: store.state.pane(ws.pane)!, store: store, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)

        let bigText = String(repeating: "x", count: 12 * 1024)
        var pickedInline = 0, pickedFile = 0
        host.showLargePastePrompt(text: bigText, onInline: { pickedInline += 1 }, onAsFile: { pickedFile += 1 })
        host.layoutSubtreeIfNeeded()
        let bar = try XCTUnwrap(host.largePasteBar)
        XCTAssertEqual(bar.label.stringValue, "Large paste (12 KB)")
        bar.pasteAsFileButton.performClick(nil)
        XCTAssertEqual(pickedFile, 1)
        XCTAssertNil(host.largePasteBar)

        host.showLargePastePrompt(text: bigText, onInline: { pickedInline += 1 }, onAsFile: { pickedFile += 1 })
        host.largePasteBar?.pasteInlineButton.performClick(nil)
        XCTAssertEqual(pickedInline, 1)

        // PasteHistoryPopoverController renders and filters items cleanly.
        var ring = PasteHistoryBuffer()
        ring.record("first command")
        ring.record("second multi\nline payload")
        let vc = PasteHistoryPopoverController(items: ring.items)
        vc.loadView()
        XCTAssertEqual(vc.numberOfRows(in: vc.tableView), 2)
        XCTAssertEqual(vc.selectedItem()?.text, "second multi\nline payload")
    }

    // MARK: 6. Speed & Smoothness (Metal, 8ms Coalescing, LaunchCache, WarmPaneRetention)

    func testMetalPreferenceOutputCoalescingLaunchCacheAndWarmPaneRetention() async throws {
        // Default preferences: Copy-on-Select is opt-in (false), GPU Metal is enabled (true).
        UserDefaults.standard.removeObject(forKey: TerminalPreferences.copyOnSelectKey)
        UserDefaults.standard.removeObject(forKey: TerminalPreferences.useMetalKey)
        XCTAssertFalse(TerminalPreferences.copyOnSelect)
        XCTAssertTrue(TerminalPreferences.useMetal)

        let backend = FakeBackend()
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }
        let ws = try await backend.createWorkspace(name: "Speed", spawn: SpawnOptions(command: ["/bin/sleep", "10"]))
        try await Task.sleep(nanoseconds: 40_000_000)

        let host = PaneHostView(pane: store.state.pane(ws.pane)!, store: store, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        // Applying Metal renderer must never throw or crash even in headless CI environments.
        TerminalPreferences.useMetal = false
        host.applyMetalRenderer()
        XCTAssertFalse(host.isMetalActive)
        TerminalPreferences.useMetal = true
        host.applyMetalRenderer()

        // Display-paced output coalescing (~8ms):
        // 1) Idle echo flushes immediately on next main turn.
        host.paneOutput(seq: 0, bytes: Data("a".utf8))
        try await Task.sleep(nanoseconds: 3_000_000) // 3ms
        XCTAssertEqual(host.outputFlushCount, 1, "idle interactive echo flushes immediately (0ms added latency)")

        // 2) Rapid burst within 8ms coalesces into a single feed!
        for i in 1...10 {
            host.paneOutput(seq: UInt64(i), bytes: Data("x".utf8))
        }
        try await Task.sleep(nanoseconds: 25_000_000) // 25ms
        XCTAssertEqual(host.outputFlushCount, 2, "burst chunks within 8ms coalesce into 1 feed")

        // LaunchCache round-trip (atomic 0600 JSON + visible screen snapshot seeding).
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("clotho-lc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheFile = tempDir.appendingPathComponent("launch-cache.json")
        let cache1 = LaunchCache(fileURL: cacheFile)
        let snap = store.cacheSnapshot()
        cache1.update(machine: "remote-1", state: snap, screens: [ws.pane: "cached prompt $ "])
        cache1.save()

        let attrs = try FileManager.default.attributesOfItem(atPath: cacheFile.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600, "launch cache file must be 0600")

        let cache2 = LaunchCache(fileURL: cacheFile)
        XCTAssertEqual(cache2.snapshot(for: "remote-1")?.cachedState.state.workspaces.first?.name, "Speed")
        XCTAssertEqual(cache2.screenSnapshot(machine: "remote-1", pane: ws.pane), "cached prompt $ ")

        // WarmPaneRetention: 6-pane cap + oldest eviction + cancel on re-show + TTL expiry.
        let retention = WarmPaneRetention(ttl: 0.15, maxRetained: 6)
        var evicted: [PaneID] = []
        for id: PaneID in 1...7 {
            retention.park(PaneKey(machine: "m", pane: id)) { evicted.append(id) }
        }
        XCTAssertEqual(evicted, [1], "7th parked pane immediately evicts oldest (pane 1)")
        XCTAssertEqual(retention.retainedKeys.count, 6)

        // Returning to pane 2 cancels its eviction timer.
        retention.cancel(PaneKey(machine: "m", pane: 2))
        XCTAssertEqual(retention.retainedKeys.count, 5)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertFalse(evicted.contains(2), "re-shown pane 2 must stay warm and not be evicted")
        XCTAssertEqual(Set(evicted), Set([1, 3, 4, 5, 6, 7]), "remaining parked panes expire cleanly after TTL")
    }

    // MARK: 7. Review Blocker Regression Tests (Grayscale Downscale, >2 MiB Guard, QuickLook Refresh, Cached Screen Sanitization, Unfocused Context Menu)

    func testGrayscaleImageDownscaleAndOversizedInlinePasteGuard() async throws {
        // 1. Non-RGB (grayscale) 3000x1500 image downscales cleanly to 2048x1024 JPEG.
        let graySpace = CGColorSpaceCreateDeviceGray()
        let grayCtx = try XCTUnwrap(CGContext(
            data: nil, width: 3000, height: 1500, bitsPerComponent: 8, bytesPerRow: 3000,
            space: graySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        grayCtx.setFillColor(gray: 0.5, alpha: 1.0)
        grayCtx.fill(CGRect(x: 0, y: 0, width: 3000, height: 1500))
        let grayCG = try XCTUnwrap(grayCtx.makeImage())
        let preparedGray = try XCTUnwrap(ImagePaste.prepareImage(cgImage: grayCG))
        XCTAssertEqual(preparedGray.width, 2048, "grayscale >2048px image must downscale")
        XCTAssertEqual(preparedGray.height, 1024)
        XCTAssertEqual(preparedGray.fileExtension, "jpg")

        // 2. >2 MiB inline paste is rejected upfront with toast without calling backend.pasteText.
        let backend = FakeBackend(extraFeatures: ["pane.paste"])
        let app = AppDelegate()
        let session = MachineConnection(machine: .local, backend: backend)
        app.connections[AppDelegate.localKey] = session
        try await session.store.start()
        defer { session.store.stop() }
        let ws = try await backend.createWorkspace(name: "Big", spawn: SpawnOptions(command: ["/bin/sleep", "10"]))
        try await Task.sleep(nanoseconds: 40_000_000)

        let host = PaneHostView(pane: session.store.state.pane(ws.pane)!, store: session.store,
                                font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        host.terminal.machine = AppDelegate.localKey
        let huge = String(repeating: "a", count: TerminalPaste.maxPasteTextBytes + 1)
        app.pasteTextSmart(huge, into: host)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(host.lastToastMessage, "Paste exceeds 2 MiB inline limit — use Paste as File")
        XCTAssertTrue(backend.pasteCalls.isEmpty, ">2 MiB inline paste must not call pane.paste")
    }

    func testQuickLookPreservesOtherFieldAcrossLiveRefreshAndKeepsEmptySubmitDisabled() throws {
        let now = Date(timeIntervalSince1970: 3_000_000)
        let multiReq = PermissionRequest(
            id: "q-live",
            tool: "AskUserQuestion",
            reqKind: .question,
            questions: [
                AskQuestion(question: "Pick options?", multiSelect: true, options: [
                    AskQuestionOption(label: "A"),
                    AskQuestionOption(label: "B"),
                ])
            ]
        )
        let agent = AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [multiReq], needsUser: true)
        let entry = AgentEntry(machine: "local", machineName: "Mac", pane: 8, workspace: nil, tab: nil,
                               paneTitle: "work", tabTitle: "work", info: agent, canReply: true)
        let card = try XCTUnwrap(OverviewCard(entry))
        let drawer = OverviewQuickLookDrawer()

        let detail1 = OverviewQuickLookDetail(card: card, agent: agent, canDecide: true, canReply: true,
                                              peekLines: ["line 1"], changedFiles: [])
        drawer.update(detail1, now: now)
        let initialField = try XCTUnwrap(drawer.structuredOtherField)
        initialField.stringValue = "Custom typing in progress"

        // Simulated live peek refresh while same request stays active MUST preserve the Other field & text.
        let detail2 = OverviewQuickLookDetail(card: card, agent: agent, canDecide: true, canReply: true,
                                              peekLines: ["line 1", "line 2"], changedFiles: [])
        drawer.update(detail2, now: now.addingTimeInterval(0.6))
        XCTAssertTrue(drawer.structuredOtherField === initialField, "live refresh must not recreate Other field")
        XCTAssertEqual(drawer.structuredOtherField?.stringValue, "Custom typing in progress")

        // Empty Submit button MUST stay disabled even after 0.5s settle delay when no answer or Other text exists.
        initialField.stringValue = ""
        drawer.refreshDecisionButtons(requestID: "q-live", now: now.addingTimeInterval(0.6))
        XCTAssertEqual(drawer.structuredSubmitButton?.isEnabled, false, "Submit must remain disabled when answers are empty")

        // Empty PasteHistoryPopover wording uses Workspace/Tab/Pane terminology (never "session").
        let emptyPop = PasteHistoryPopoverController(items: [])
        emptyPop.loadView()
        let labels = emptyPop.view.subviews.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertFalse(labels.joined(separator: " ").lowercased().contains("session"))
    }

    func testQuickLookRebuildsStructuredQuestionWhenSwitchingCardsOrRequestsWhileEditingOtherField() throws {
        let now = Date(timeIntervalSince1970: 3_100_000)
        let win = FramelessWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 600),
                                  styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.close() }

        let drawer = OverviewQuickLookDrawer()
        drawer.frame = win.contentView!.bounds
        win.contentView!.addSubview(drawer)

        func makeDetail(pane: PaneID, reqID: String, question: String, options: [String]) throws -> OverviewQuickLookDetail {
            let req = PermissionRequest(
                id: reqID,
                tool: "AskUserQuestion",
                reqKind: .question,
                questions: [
                    AskQuestion(question: question, multiSelect: false, options: options.map { AskQuestionOption(label: $0) })
                ]
            )
            let agent = AgentInfo(kind: "claude", state: .waiting, source: "hook", attention: true, requests: [req], needsUser: true)
            let entry = AgentEntry(machine: "local", machineName: "Mac", pane: pane, workspace: nil, tab: nil,
                                   paneTitle: "p\(pane)", tabTitle: "t\(pane)", info: agent, canReply: true)
            let card = try XCTUnwrap(OverviewCard(entry))
            return OverviewQuickLookDetail(card: card, agent: agent, canDecide: true, canReply: true, peekLines: [], changedFiles: [])
        }

        var received: [(PaneKey, String, [String: String])] = []
        drawer.onAnswer = { key, reqID, answers in received.append((key, reqID, answers)) }

        // 1. Focus "Other…" on Card A (pane 1, req-A) and start typing (proving field editor is active).
        let detailA = try makeDetail(pane: 1, reqID: "req-A", question: "Question A?", options: ["Alpha", "Beta"])
        drawer.update(detailA, now: now)
        let fieldA = try XCTUnwrap(drawer.structuredOtherField)
        XCTAssertTrue(win.makeFirstResponder(fieldA))
        XCTAssertNotNil(fieldA.currentEditor(), "fieldA must have an active field editor before card switch")
        fieldA.stringValue = "Draft for A"

        // 2. While fieldA is STILL first responder, switch to Card B (pane 2, req-B) — must rebuild immediately!
        let switchTime = now.addingTimeInterval(0.6)
        let detailB = try makeDetail(pane: 2, reqID: "req-B", question: "Question B?", options: ["Gamma", "Delta"])
        drawer.update(detailB, now: switchTime)
        let fieldB = try XCTUnwrap(drawer.structuredOtherField)
        XCTAssertFalse(fieldB === fieldA, "switching cards while editing Other must rebuild structured UI")
        XCTAssertEqual(fieldB.stringValue, "", "new card Other field must start empty")
        XCTAssertFalse(drawer.decisionGuard.canDecide(requestID: "req-B", at: switchTime),
                       "new card must restart DecisionGuard 0.5s settle delay")

        // Verify the rendered buttons belong to Card B.
        func allButtons(in view: NSView) -> [NSButton] {
            var out: [NSButton] = []
            if let b = view as? NSButton { out.append(b) }
            for sub in view.subviews { out.append(contentsOf: allButtons(in: sub)) }
            return out
        }
        let buttonsB = allButtons(in: drawer)
        XCTAssertFalse(buttonsB.contains { $0.title == "Alpha" }, "Card A options must be gone")
        let gammaBtn = try XCTUnwrap(buttonsB.first { $0.title == "Gamma" })
        XCTAssertFalse(gammaBtn.isEnabled, "option button must be disabled during settle guard")

        // Settle guard elapses on Card B, user starts editing fieldB, then switches to Card C (pane 3)
        // which happens to reuse the SAME request ID ("req-B") while fieldB has an active field editor!
        let afterSettleB = switchTime.addingTimeInterval(0.6)
        drawer.refreshDecisionButtons(requestID: "req-B", now: afterSettleB)
        XCTAssertTrue(gammaBtn.isEnabled)
        XCTAssertTrue(win.makeFirstResponder(fieldB))
        XCTAssertNotNil(fieldB.currentEditor(), "fieldB must have an active field editor before pane switch")
        fieldB.stringValue = "Custom for B"

        let switchSameIDTime = afterSettleB.addingTimeInterval(0.2)
        let detailC = try makeDetail(pane: 3, reqID: "req-B", question: "Question C?", options: ["Epsilon"])
        drawer.update(detailC, now: switchSameIDTime)
        let fieldC = try XCTUnwrap(drawer.structuredOtherField)
        XCTAssertFalse(fieldC === fieldB, "switching panes with identical request ID must still rebuild")
        XCTAssertFalse(drawer.decisionGuard.canDecide(requestID: "req-B", at: switchSameIDTime),
                       "pane change with identical request ID must reset DecisionGuard settle window")
        let buttonsC = allButtons(in: drawer)
        let epsilonBtn = try XCTUnwrap(buttonsC.first { $0.title == "Epsilon" })
        XCTAssertFalse(buttonsC.contains { $0.title == "Gamma" })
        XCTAssertFalse(epsilonBtn.isEnabled)

        // Click Card C's actual rendered button after settle to verify its closure binds Card C's question key & pane!
        let afterSettleC = switchSameIDTime.addingTimeInterval(0.6)
        drawer.refreshDecisionButtons(requestID: "req-B", now: afterSettleC)
        XCTAssertTrue(epsilonBtn.isEnabled)
        epsilonBtn.performClick(nil)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0].0, PaneKey(machine: "local", pane: 3))
        XCTAssertEqual(received[0].1, "req-B")
        XCTAssertEqual(received[0].2, ["Question C?": "Epsilon"])
    }

    func testSeedCachedScreenSanitizesRawVTEscapesAndContextMenuTargetsRightClickedPane() async throws {
        let backend = FakeBackend(extraFeatures: ["pane.paste"])
        let app = AppDelegate()
        let win = FramelessWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.close() }
        app.window = win

        let session = MachineConnection(machine: .local, backend: backend)
        app.connections[AppDelegate.localKey] = session
        try await session.store.start()
        defer { session.store.stop() }
        let ws = try await backend.createWorkspace(name: "Split", spawn: SpawnOptions(command: ["/bin/sleep", "10"]))
        let split = try await backend.split(ws.pane, direction: .right, spawn: SpawnOptions(command: ["/bin/sleep", "10"]))
        try await Task.sleep(nanoseconds: 60_000_000)

        let hostA = PaneHostView(pane: session.store.state.pane(ws.pane)!, store: session.store,
                                 font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        let hostB = PaneHostView(pane: session.store.state.pane(split.pane)!, store: session.store,
                                 font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        hostA.terminal.machine = AppDelegate.localKey
        hostB.terminal.machine = AppDelegate.localKey
        hostA.frame = NSRect(x: 0, y: 0, width: 380, height: 400)
        hostB.frame = NSRect(x: 400, y: 0, width: 380, height: 400)
        win.contentView!.addSubview(hostA)
        win.contentView!.addSubview(hostB)

        let keyA = PaneKey(machine: AppDelegate.localKey, pane: ws.pane)
        let keyB = PaneKey(machine: AppDelegate.localKey, pane: split.pane)
        app.paneHosts[keyA] = hostA
        app.paneHosts[keyB] = hostB

        // 1. seedCachedScreen must neutralize raw ESC / OSC / C1 CSI escape sequences via DiffText.display.
        var clipboardHijacked = false
        hostA.terminal.writeClipboard = { _ in clipboardHijacked = true }
        hostA.seedCachedScreen("\u{1b}]52;c;ZXZpbA==\u{07}\u{1b}[31mhello\u{9b}2J")
        let screen = hostA.terminal.visibleScreenText()
        XCTAssertFalse(clipboardHijacked, "cached screen must never execute OSC 52")
        XCTAssertTrue(screen.contains("␛"), "ESC must be neutralized to visible symbol: \(screen)")
        XCTAssertTrue(screen.contains("hello"), "printable text preserved: \(screen)")

        // 2. Right-clicking unfocused pane A while pane B is focused must toggle Copy Mode on pane A!
        try await backend.focus(.pane(split.pane))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(app.focusedPaneID, split.pane)

        let menuA = try XCTUnwrap(app.paneMenu(for: keyA))
        let copyModeItem = try XCTUnwrap(menuA.items.first { $0.title == "Copy Mode" })
        _ = copyModeItem.target?.perform(copyModeItem.action, with: copyModeItem)
        XCTAssertNotNil(hostA.copyMode, "right-clicked pane A must enter Copy Mode")
        XCTAssertNil(hostB.copyMode, "focused pane B must stay untouched")
    }
}
