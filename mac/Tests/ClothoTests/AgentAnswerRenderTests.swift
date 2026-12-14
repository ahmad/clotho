import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// Review images for an Antigravity question answered from the app (`agent.answer`, clothod 0.1.40), from
/// the app launched in this process on the fake backend, light and dark:
/// - the menu bar's Needs you card and the Pane's answer bar with three options, Write-in and Skip;
/// - both view-only (a multi-select question): the options to read, "Answer in the terminal";
/// - both with 8 options in the picker and 6 listed;
/// - a long question with long options, in the card, the bar (a wide Pane and a 420 pt one) and Quick Look;
/// - both after a refusal (`not_showing`);
/// - the Overview's Quick Look with the question;
/// - the card on an older daemon (no `agent.answer`): the text and "Quick reply to Antigravity…".
/// With `agent.answer.steps` (clothod 0.1.41), the card and the Pane's bar for a call of two questions:
/// question 1 of 2 (single-select); question 2 of 2 (multi-select) with two ticked and Submit All
/// Answers; a skip-only step; each reason a step is view-only; more options than listed; the busy note;
/// and one Quick Look image.
/// Every card's header names the agent's kind.
///
/// Runs only with CLOTHO_SNAPSHOT_DIR set. The views are drawn from their layers, never the screen.
@MainActor
final class AgentAnswerRenderTests: XCTestCase {
    private var saved: [String: Any] = [:]
    private var settleDelay: TimeInterval = 0

    override func setUp() {
        settleDelay = AskBar.settleDelay
    }

    override func tearDown() {
        AskBar.settleDelay = settleDelay
        ChangesFixture.restore(saved)
    }

    nonisolated static let prompt = "Which test option would you like to pick?"
    nonisolated static let labels = ["(Recommended) Option A – everything looks good", "Option B – testing another choice",
                         "Option C – just checking the layout"]

    static let longPrompt = "The migration touches both caches and the index. Which of the two caches should the daemon keep while the index is rebuilt, and what should happen to the entries that were written after the last checkpoint?"
    nonisolated static let longLabels = ["(Recommended) Keep both caches, rebuild them from the index once the migration has finished, and drop only the entries that fail their checksum",
                                            "Drop the disk cache now and let the daemon rebuild it lazily, one entry at a time, as the Panes ask for them",
                                            "Ask again"]

    private static func asking(_ labels: [String] = labels, question: AgentQuestion?, multiSelect: Bool = false, since: Double,
                               prompt: String = prompt) -> AgentInfo {
        AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: prompt, since: since, attention: true, needsUser: true,
                  questions: [AskQuestion(question: prompt, multiSelect: multiSelect, options: labels.map { AskQuestionOption(label: $0) })],
                  question: question)
    }

    private func popoverWindow(_ popover: TriagePopoverController) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 372, height: 380), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = popover.view
        return window
    }

    /// A picture of one view, cut from a picture of the window's content (drawn from its layers, the
    /// right way up whatever the view's own flipping).
    private func saveCloseUp(of view: NSView, in root: NSView, to path: String) {
        let whole = path + ".whole.png"
        saveSnapshot(of: root, to: whole)
        defer { try? FileManager.default.removeItem(atPath: whole) }
        guard let data = FileManager.default.contents(atPath: whole), let image = NSBitmapImageRep(data: data)?.cgImage,
              root.bounds.width > 0 else { return XCTFail("no picture of the window for \(path)") }
        let scale = CGFloat(image.width) / root.bounds.width
        var rect = view.convert(view.bounds, to: root)
        if !root.isFlipped { rect.origin.y = root.bounds.height - rect.maxY }
        let cut = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let part = image.cropping(to: cut) else { return XCTFail("\(path): the view is outside the window") }
        try? NSBitmapImageRep(cgImage: part).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// A picture of the popover's content as it draws itself (its cards are in a scroll view, which a
    /// layer render leaves empty).
    private func saveDisplay(of view: NSView, to path: String) {
        view.window?.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return XCTFail("no picture for \(path)") }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func testSnapshotsForReview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        saved = ChangesFixture.prepare(features: "pane.keys,agent.decide,agent.mute,agent.answer,peek")
        AskBar.settleDelay = 0
        let savedAppearance = NSApp.appearance
        let savedMotion = AgentMarkView.reducesMotion
        let bringsForward = AppDelegate.openingAgentBringsAppForward
        AppDelegate.openingAgentBringsAppForward = false
        AgentMarkView.reducesMotion = { true }
        // The images name a fixture's machine, not the Mac the test runs on.
        ComputerName.nameForTests = "macbook"
        let app = ChangesFixture.launch()
        let popover = TriagePopoverController(app: app)
        let popoverWindow = popoverWindow(popover)
        defer {
            popoverWindow.close()
            AgentMarkView.reducesMotion = savedMotion
            AppDelegate.openingAgentBringsAppForward = bringsForward
            ChangesFixture.quit(app)
            ComputerName.nameForTests = nil
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
        }
        try await ChangesFixture.wait("a workspace") { app.store.focusedWorkspace != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let first = app.store.state.workspaces.map(\.id)
        let now = Date().timeIntervalSince1970
        let local = AppDelegate.localKey
        let created = try await fake.createWorkspace(name: "clotho", spawn: SpawnOptions(command: ["/bin/zsh", "-f"], cwd: "/tmp"))
        for id in first { try await fake.closeWorkspace(id) }
        let pane = created.pane
        let key = PaneKey(machine: local, pane: pane)
        let cardKey = "\(local)|\(pane)"
        app.window.setContentSize(NSSize(width: 1000, height: 640))
        app.sidebarWidth.constant = 240
        try await fake.focus(.pane(pane))

        func settle() async throws {
            try await Task.sleep(nanoseconds: 150_000_000)
            app.window.contentView?.layoutSubtreeIfNeeded()
            app.window.displayIfNeeded()
        }
        func look(_ mode: Theme.Mode) async throws {
            app.setAppearance(mode)
            try await settle()
            app.appearanceChanged()
            try await settle()
        }
        /// The card as it is a second after it showed: the settle has passed.
        func drawCard() {
            if let id = app.store.state.pane(pane)?.agent?.question?.id {
                XCTAssertFalse(app.canAnswerSteps(on: local), "1.0.31's card: no agent.answer.steps")
                popover.armGuard(cardKey: cardKey, requestID: TriagePopoverController.answerGuardID(question: id),
                                 now: Date().addingTimeInterval(-1))
            }
            popover.reload(force: true)
            popover.view.layoutSubtreeIfNeeded()
        }
        func show(_ info: AgentInfo, _ what: String) async throws {
            fake.setAgent(pane, info)
            try await ChangesFixture.wait(what) {
                app.store.state.pane(pane)?.agent?.questions == info.questions && app.store.state.pane(pane)?.agent?.question == info.question
                    && app.paneHosts[key]?.chrome.agent?.question == info.question && app.paneHosts[key]?.answerBar != nil
            }
        }
        func save(_ name: String, _ mode: Theme.Mode) throws {
            let host = try XCTUnwrap(app.paneHosts[key])
            let bar = try XCTUnwrap(host.answerBar)
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(bar.isCompact, name)
            XCTAssertTrue(host.bounds.contains(bar.frame), "the bar is inside its Pane, \(name)")
            XCTAssertNil(host.askBar, name)
            XCTAssertNil(host.quickReplyBar, name)
            XCTAssertEqual(host.header.chip.text, "Antigravity \u{00B7} Needs you", name)
            for control in bar.answerView.optionButtons + bar.answerView.optionLabels as [NSView] {
                // A label's frame reaches a little past its alignment rect at the sides; the bar's own padding holds it.
                let frame = control.convert(control.bounds, to: bar)
                XCTAssertTrue(bar.bounds.insetBy(dx: 4, dy: 4).contains(frame), "every option is inside the bar, \(name): \(frame) in \(bar.bounds)")
            }
            saveCloseUp(of: bar, in: app.container, to: "\(folder)/answer-bar-\(name)-\(mode.rawValue).png")
            saveCloseUp(of: host, in: app.container, to: "\(folder)/answer-pane-\(name)-\(mode.rawValue).png")
            drawCard()
            let view = try XCTUnwrap(popover.answerViews[cardKey], name)
            XCTAssertNotNil(view.window, name)
            let header = popover.view.descendants(of: NSButton.self).first { !$0.isBordered && $0.title.contains(" \u{00B7} Antigravity \u{00B7} ") }
            XCTAssertNotNil(header, "the card's header names the kind, \(name)")
            saveDisplay(of: popover.view, to: "\(folder)/answer-card-\(name)-\(mode.rawValue).png")
        }

        // 1. Three options, Write-in and Skip.
        try await show(Self.asking(question: AgentQuestion(id: "q-three", answer: ["option", "text", "skip"], options: 3), since: now - 95),
                       "the question")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertEqual(bar.answerView.optionButtons.map(\.title), Self.labels)
            XCTAssertTrue(bar.answerView.optionButtons.allSatisfy(\.isEnabled))
            XCTAssertEqual(bar.answerView.writeInField?.placeholderString, "Write-in…")
            XCTAssertNotNil(bar.answerView.skipButton)
            try save("options", mode)
            let card = try XCTUnwrap(popover.answerViews[cardKey])
            XCTAssertEqual(card.optionButtons.map(\.title), Self.labels)
            XCTAssertTrue(card.optionButtons.allSatisfy(\.isEnabled))
            XCTAssertNotNil(card.writeInField)
            XCTAssertNotNil(card.skipButton)
        }
        saveSnapshot(of: try XCTUnwrap(app.window.contentView), to: "\(folder)/answer-window-options-dark.png")

        // The Overview's Quick Look with the same question.
        app.showOverview()
        try await ChangesFixture.wait("the Overview") { app.isOverviewShown && app.overview.shownCards.contains { $0.key == key } }
        app.overview.select(key)
        app.overview.openQuickLook(for: key)
        app.refreshOverviewQuickLook(for: key, fetchFiles: false)
        try await Task.sleep(nanoseconds: UInt64((DecisionGuard.defaultSettleDelay + 0.2) * 1_000_000_000))
        for mode in [Theme.Mode.dark, .light] {
            try await look(mode)
            let drawer = app.overview.quickLookDrawer
            XCTAssertFalse(drawer.answerContainer.isHidden)
            XCTAssertEqual(drawer.answerView.optionButtons.count, 3)
            XCTAssertTrue(drawer.answerView.optionButtons.allSatisfy(\.isEnabled))
            XCTAssertEqual(drawer.replyField.superview?.isHidden, true)
            saveCloseUp(of: drawer, in: app.container, to: "\(folder)/answer-quicklook-options-\(mode.rawValue).png")
        }
        app.overview.closeQuickLook()
        app.closeOverview(restoreKeyboard: false)
        try await ChangesFixture.wait("the Overview to close") { !app.isOverviewShown }

        // 2. View-only: a multi-select question lists no way to answer it.
        try await show(Self.asking(question: AgentQuestion(id: "q-multi", answer: [], options: 3), multiSelect: true, since: now - 95),
                       "the multi-select question")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertTrue(bar.answerView.optionButtons.isEmpty)
            XCTAssertEqual(bar.answerView.optionLabels.count, 3)
            XCTAssertEqual(bar.answerView.viewOnlyLabel?.stringValue, "Answer in the terminal")
            XCTAssertEqual(bar.answerView.openPaneButton?.title, "Go to Terminal")
            try save("view-only", mode)
            XCTAssertEqual(popover.answerViews[cardKey]?.openPaneButton?.title, "Open Pane")
        }

        // 3. Eight options in the picker, six listed.
        let six = ["(Recommended) Keep both caches", "Drop the disk cache", "Drop the memory cache", "Rebuild both from the index",
                   "Leave them and add a third", "Ask again after the migration"]
        try await show(Self.asking(six, question: AgentQuestion(id: "q-eight", answer: ["option", "text", "skip"], options: 8), since: now - 95),
                       "the long question")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertEqual(bar.answerView.optionButtons.count, 6)
            XCTAssertEqual(bar.answerView.moreOptionsLabel?.stringValue, "2 more options in the terminal")
            try save("more-options", mode)
        }

        // 3b. A long question with long options: both wrap, in the bar, the card and Quick Look.
        try await show(Self.asking(Self.longLabels, question: AgentQuestion(id: "q-long", answer: ["option", "text", "skip"], options: 3),
                                   since: now - 95, prompt: Self.longPrompt), "the long-worded question")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            try save("long", mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertGreaterThanOrEqual(bar.shownQuestionLines, 2, "the question wraps in the bar")
            XCTAssertGreaterThanOrEqual(bar.answerView.optionButtons[0].shownLineCount, 1)
            let card = try XCTUnwrap(popover.answerViews[cardKey])
            XCTAssertGreaterThanOrEqual(card.optionButtons[0].shownLineCount, 2, "a long option wraps in the card")
            let headline = try XCTUnwrap(popover.pickerHeadlines[cardKey])
            XCTAssertGreaterThan(headline.frame.height, 24, "the question wraps in the card")
        }
        // The same in a Pane 420 pt wide.
        let wideSidebar = app.sidebarWidth.constant
        app.window.setContentSize(NSSize(width: 240 + 420, height: 640))
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let host = try XCTUnwrap(app.paneHosts[key])
            let bar = try XCTUnwrap(host.answerBar)
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(bar.isCompact)
            XCTAssertGreaterThanOrEqual(bar.shownQuestionLines, 2, "the question wraps in a narrow Pane")
            XCTAssertGreaterThanOrEqual(bar.answerView.optionButtons[0].shownLineCount, 2, "so does a long option")
            XCTAssertTrue(host.bounds.contains(bar.frame))
            saveCloseUp(of: host, in: app.container, to: "\(folder)/answer-pane-long-narrow-\(mode.rawValue).png")
        }
        app.window.setContentSize(NSSize(width: 1000, height: 640))
        app.sidebarWidth.constant = wideSidebar
        try await settle()
        app.showOverview()
        try await ChangesFixture.wait("the Overview again") { app.isOverviewShown && app.overview.shownCards.contains { $0.key == key } }
        app.overview.select(key)
        app.overview.openQuickLook(for: key)
        app.refreshOverviewQuickLook(for: key, fetchFiles: false)
        try await Task.sleep(nanoseconds: UInt64((DecisionGuard.defaultSettleDelay + 0.2) * 1_000_000_000))
        for mode in [Theme.Mode.dark, .light] {
            try await look(mode)
            let drawer = app.overview.quickLookDrawer
            drawer.layoutSubtreeIfNeeded()
            XCTAssertFalse(drawer.answerContainer.isHidden)
            XCTAssertEqual(drawer.answerPromptLabel.stringValue, Self.longPrompt)
            XCTAssertGreaterThan(drawer.answerPromptLabel.frame.height, 24, "the question wraps in Quick Look")
            XCTAssertGreaterThanOrEqual(drawer.answerView.optionButtons[0].shownLineCount, 2, "a long option wraps in Quick Look")
            for button in drawer.answerView.optionButtons {
                XCTAssertLessThanOrEqual(button.frame.width, drawer.answerView.bounds.width + 0.5)
            }
            saveCloseUp(of: drawer, in: app.container, to: "\(folder)/answer-quicklook-long-\(mode.rawValue).png")
        }
        app.overview.closeQuickLook()
        app.closeOverview(restoreKeyboard: false)
        try await ChangesFixture.wait("the Overview to close again") { !app.isOverviewShown }

        // 4. A refusal: the picker isn't on the Pane's screen.
        try await show(Self.asking(question: AgentQuestion(id: "q-refused", answer: ["option", "text", "skip"], options: 3), since: now - 95),
                       "the question to refuse")
        fake.answerError = BackendError(code: "not_showing", message: "the picker is not on the pane's screen")
        app.answerQuestion(machine: local, pane: pane, target: AgentAnswerTarget(questionID: "q-refused", index: nil), .option(1))
        try await ChangesFixture.wait("the refusal on the bar") { app.paneHosts[key]?.answerBar?.failure == .notShowing }
        XCTAssertEqual(fake.answers.count, 1)
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertEqual(bar.answerView.failureLabel?.stringValue, AgentAnswerFailure.notShowing.message)
            XCTAssertEqual(bar.answerView.openPaneButton?.title, "Go to Terminal")
            try save("refused", mode)
            XCTAssertEqual(popover.answerViews[cardKey]?.failureLabel?.stringValue, AgentAnswerFailure.notShowing.message)
        }
        XCTAssertEqual(fake.answers.count, 1, "drawing a refusal sends nothing")
        XCTAssertTrue(fake.keysCalls.isEmpty, "and nothing was typed in any of it")
    }

    /// A daemon without `agent.answer` reports no `questions` for Antigravity: its wait is the text card
    /// with "Quick reply to Antigravity…", as before, and the Pane has no answer bar.
    func testOlderDaemonSnapshotsForReview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        saved = ChangesFixture.prepare(features: "pane.keys,agent.decide,agent.mute,peek")
        let savedAppearance = NSApp.appearance
        ComputerName.nameForTests = "macbook"
        let app = ChangesFixture.launch()
        let popover = TriagePopoverController(app: app)
        let popoverWindow = popoverWindow(popover)
        defer {
            popoverWindow.close()
            ChangesFixture.quit(app)
            ComputerName.nameForTests = nil
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
        }
        try await ChangesFixture.wait("a workspace") { app.store.focusedWorkspace != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        // A Workspace and Tab of the fixture's own: the first one is named after the Mac's user.
        let first = app.store.state.workspaces.map(\.id)
        let created = try await fake.createWorkspace(name: "clotho", spawn: SpawnOptions(command: ["/bin/zsh", "-f"], cwd: "/tmp"))
        for id in first { try await fake.closeWorkspace(id) }
        let pane = created.pane
        try await fake.focus(.pane(pane))
        let key = PaneKey(machine: AppDelegate.localKey, pane: pane)
        try await ChangesFixture.wait("the pane") { app.store.focusedPane?.id == pane && app.paneHosts[key] != nil }
        fake.setAgent(pane, AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: Self.prompt,
                                      since: Date().timeIntervalSince1970 - 95, attention: true, needsUser: true))
        try await ChangesFixture.wait("the agent") { app.paneHosts[key]?.chrome.agent?.kind == "antigravity" }
        for mode in [Theme.Mode.light, .dark] {
            app.setAppearance(mode)
            try await Task.sleep(nanoseconds: 150_000_000)
            app.appearanceChanged()
            popover.reload(force: true)
            popover.view.layoutSubtreeIfNeeded()
            XCTAssertTrue(popover.answerViews.isEmpty)
            XCTAssertNil(app.paneHosts[key]?.answerBar)
            let fields = popover.view.descendants(of: NSTextField.self).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertEqual(fields.map(\.placeholderString), ["Quick reply to Antigravity…"])
            saveDisplay(of: popover.view, to: "\(folder)/answer-card-older-daemon-\(mode.rawValue).png")
        }
        XCTAssertTrue(fake.answers.isEmpty, "never agent.answer for a daemon without it")
    }

    nonisolated static let theme = AskQuestion(question: "What editor theme do you prefer?",
                                               options: ["(Recommended) Dark mode", "Light mode", "Follow system"].map { AskQuestionOption(label: $0) })
    nonisolated static let languages = AskQuestion(question: "Which languages do you use most?", multiSelect: true,
                                                   options: ["Rust", "Swift", "Go", "Python"].map { AskQuestionOption(label: $0) })
    nonisolated static let tools = AskQuestion(question: "Which tools should the project use?", multiSelect: true,
                                               options: ["Ruff", "Black", "Mypy"].map { AskQuestionOption(label: $0) })
    nonisolated static let licence = AskQuestion(question: "Which licence?", options: ["MIT", "Apache-2.0"].map { AskQuestionOption(label: $0) })

    private static func stepping(_ questions: [AskQuestion] = [theme, languages], id: String, count: Int? = nil, step: AgentQuestion.Step?,
                                 since: Double) -> AgentInfo {
        AgentInfo(kind: "antigravity", state: .waiting, source: "hook", message: questions[0].question, since: since, attention: true,
                  needsUser: true, questions: questions,
                  question: AgentQuestion(id: id, answer: [], options: questions[0].options.count, count: count ?? questions.count, step: step))
    }

    private static func single(_ index: Int, options: Int = 3, answer: [String] = ["option", "text", "skip"]) -> AgentQuestion.Step {
        AgentQuestion.Step(index: index, multi: false, options: options, answer: answer)
    }

    private static func multi(_ index: Int, options: Int = 4, answer: [String] = ["options", "skip"]) -> AgentQuestion.Step {
        AgentQuestion.Step(index: index, multi: true, options: options, answer: answer)
    }

    func testStepsSnapshotsForReview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CLOTHO_SNAPSHOT_DIR"] else { throw XCTSkip("no CLOTHO_SNAPSHOT_DIR") }
        saved = ChangesFixture.prepare(features: "pane.keys,agent.decide,agent.mute,agent.answer,agent.answer.steps,peek")
        AskBar.settleDelay = 0
        let busyRetryDelay = AgentAnswerCenter.busyRetryDelay
        AgentAnswerCenter.busyRetryDelay = 0.02
        let savedAppearance = NSApp.appearance
        let savedMotion = AgentMarkView.reducesMotion
        let bringsForward = AppDelegate.openingAgentBringsAppForward
        AppDelegate.openingAgentBringsAppForward = false
        AgentMarkView.reducesMotion = { true }
        ComputerName.nameForTests = "macbook"
        let app = ChangesFixture.launch()
        let popover = TriagePopoverController(app: app)
        let popoverWindow = popoverWindow(popover)
        defer {
            popoverWindow.close()
            AgentMarkView.reducesMotion = savedMotion
            AppDelegate.openingAgentBringsAppForward = bringsForward
            AgentAnswerCenter.busyRetryDelay = busyRetryDelay
            ChangesFixture.quit(app)
            ComputerName.nameForTests = nil
            NSApp.appearance = savedAppearance
            Theme.followAppAppearance()
        }
        try await ChangesFixture.wait("a workspace") { app.store.focusedWorkspace != nil }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let first = app.store.state.workspaces.map(\.id)
        let now = Date().timeIntervalSince1970
        let local = AppDelegate.localKey
        let created = try await fake.createWorkspace(name: "clotho", spawn: SpawnOptions(command: ["/bin/zsh", "-f"], cwd: "/tmp"))
        for id in first { try await fake.closeWorkspace(id) }
        let pane = created.pane
        let key = PaneKey(machine: local, pane: pane)
        let cardKey = "\(local)|\(pane)"
        app.window.setContentSize(NSSize(width: 1000, height: 700))
        app.sidebarWidth.constant = 240
        try await fake.focus(.pane(pane))
        XCTAssertTrue(app.canAnswerSteps(on: local))

        func settle() async throws {
            try await Task.sleep(nanoseconds: 150_000_000)
            app.window.contentView?.layoutSubtreeIfNeeded()
            app.window.displayIfNeeded()
        }
        func look(_ mode: Theme.Mode) async throws {
            app.setAppearance(mode)
            try await settle()
            app.appearanceChanged()
            try await settle()
        }
        func policy() throws -> AgentAnswerPolicy {
            let agent = try XCTUnwrap(app.store.state.pane(pane)?.agent)
            return try XCTUnwrap(app.agentAnswers.policy(for: agent, machine: local, pane: pane, canAnswer: true, steps: true))
        }
        /// The card as it is a second after the step showed: its settle has passed.
        func drawCard() throws {
            if let id = TriagePopoverController.answerGuardID(try policy()) {
                popover.armGuard(cardKey: cardKey, requestID: id, now: Date().addingTimeInterval(-1))
            }
            popover.reload(force: true)
            popover.view.layoutSubtreeIfNeeded()
        }
        /// The agent as `info` has it, on every surface.
        func show(_ info: AgentInfo, _ what: String) async throws {
            fake.setAgent(pane, info)
            try await ChangesFixture.wait(what) {
                app.store.state.pane(pane)?.agent?.question == info.question && app.paneHosts[key]?.chrome.agent?.question == info.question
                    && app.paneHosts[key]?.answerBar != nil
            }
        }
        /// The picker turned to `step`, as the daemon's event says.
        func turn(to step: AgentQuestion.Step?, _ what: String) async throws {
            fake.showStep(pane, step)
            try await ChangesFixture.wait(what) {
                app.store.state.pane(pane)?.agent?.question?.step == step && app.paneHosts[key]?.chrome.agent?.question?.step == step
            }
        }
        /// Answers the step showing from here, as a press would.
        func answer(_ answer: AgentAnswer) async throws {
            let target = try XCTUnwrap(try policy().target)
            app.answerQuestion(machine: local, pane: pane, target: target, answer)
            try await ChangesFixture.wait("the answer to \(target)") { !app.agentAnswers.isSending(for: key) }
        }
        func tick(_ view: AgentAnswerView, _ places: [Int]) {
            for place in places where !view.optionButtons[place].isChecked { view.optionButtons[place].performClick(nil) }
        }
        func save(_ name: String, _ mode: Theme.Mode, ticks: [Int] = []) throws {
            let host = try XCTUnwrap(app.paneHosts[key])
            let bar = try XCTUnwrap(host.answerBar)
            host.layoutSubtreeIfNeeded()
            tick(bar.answerView, ticks)
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(bar.isCompact, name)
            XCTAssertTrue(host.bounds.contains(bar.frame), "the bar is inside its Pane, \(name)")
            XCTAssertEqual(host.header.chip.text, "Antigravity \u{00B7} Needs you", name)
            XCTAssertGreaterThanOrEqual(bar.answerView.frame.height, bar.answerView.preferredHeight(forWidth: bar.answerView.frame.width) - 1,
                                        "every control is inside the bar, \(name)")
            saveCloseUp(of: bar, in: app.container, to: "\(folder)/steps-bar-\(name)-\(mode.rawValue).png")
            try drawCard()
            let card = try XCTUnwrap(popover.answerViews[cardKey], name)
            tick(card, ticks)
            popover.view.layoutSubtreeIfNeeded()
            saveDisplay(of: popover.view, to: "\(folder)/steps-card-\(name)-\(mode.rawValue).png")
        }

        // 1. Question 1 of 2, single-select.
        try await show(Self.stepping(id: "q-steps", step: Self.single(1), since: now - 95), "question 1 of 2")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertEqual(bar.positionLabel.stringValue, "Question 1 of 2")
            XCTAssertEqual(bar.answerView.optionButtons.count, 3)
            XCTAssertTrue(bar.answerView.optionButtons.allSatisfy(\.isEnabled))
            try save("question-1-of-2", mode)
            XCTAssertEqual(popover.pickerPositions[cardKey]?.stringValue, "Question 1 of 2")
        }

        // 2. Question 2 of 2, multi-select: two ticked, Submit All Answers.
        try await turn(to: Self.multi(2), "question 2 of 2")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            try save("question-2-of-2-ticked", mode, ticks: [0, 2])
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertEqual(bar.answerView.ticked, [1, 3])
            XCTAssertEqual(bar.answerView.submitButton?.title, "Submit All Answers")
            XCTAssertEqual(bar.answerView.submitButton?.isEnabled, true)
            XCTAssertNotNil(bar.answerView.submitsAllLabel)
            XCTAssertNil(bar.answerView.writeInField)
            let card = try XCTUnwrap(popover.answerViews[cardKey])
            XCTAssertEqual(card.ticked, [1, 3])
            XCTAssertEqual(card.submitButton?.title, "Submit All Answers")
        }

        // The Overview's Quick Look on the same step.
        app.showOverview()
        try await ChangesFixture.wait("the Overview") { app.isOverviewShown && app.overview.shownCards.contains { $0.key == key } }
        app.overview.select(key)
        app.overview.openQuickLook(for: key)
        app.refreshOverviewQuickLook(for: key, fetchFiles: false)
        try await Task.sleep(nanoseconds: UInt64((DecisionGuard.defaultSettleDelay + 0.2) * 1_000_000_000))
        try await look(.dark)
        let drawer = app.overview.quickLookDrawer
        app.refreshOverviewQuickLook(for: key, fetchFiles: false)
        tick(drawer.answerView, [0, 2])
        drawer.layoutSubtreeIfNeeded()
        XCTAssertFalse(drawer.answerContainer.isHidden)
        XCTAssertEqual(drawer.answerPositionLabel.stringValue, "Question 2 of 2")
        XCTAssertEqual(drawer.answerView.submitButton?.title, "Submit All Answers")
        saveCloseUp(of: drawer, in: app.container, to: "\(folder)/steps-quicklook-question-2-of-2-dark.png")
        app.overview.closeQuickLook()
        app.closeOverview(restoreKeyboard: false)
        try await ChangesFixture.wait("the Overview to close") { !app.isOverviewShown }

        // 3. Skip only: a box is already ticked in the terminal.
        try await turn(to: Self.multi(2, answer: ["skip"]), "the skip-only step")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertTrue(bar.answerView.optionButtons.isEmpty)
            XCTAssertNotNil(bar.answerView.skipOnlyLabel)
            XCTAssertEqual(bar.answerView.skipButton?.isEnabled, true)
            XCTAssertEqual(bar.answerView.openPaneButton?.title, "Go to Terminal")
            try save("skip-only", mode)
        }

        // 4. More options than listed.
        try await turn(to: Self.multi(2, options: 7), "the step with seven options")
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            XCTAssertEqual(app.paneHosts[key]?.answerBar?.answerView.moreOptionsLabel?.stringValue, "3 more options in the terminal")
            try save("more-options", mode)
        }

        // 5. Each reason a step is view-only.
        func viewOnly(_ name: String, _ reason: AgentAnswerPolicy.ViewOnlyReason) async throws {
            XCTAssertEqual(try policy().viewOnly, reason, name)
            for mode in [Theme.Mode.light, .dark] {
                try await look(mode)
                let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
                XCTAssertEqual(bar.policy.viewOnly, reason, name)
                XCTAssertEqual(bar.answerView.viewOnlyLabel?.stringValue, bar.policy.viewOnlyText, name)
                XCTAssertTrue(bar.answerView.optionButtons.isEmpty, name)
                try save(name, mode)
            }
        }
        // Seen at question 2; now no page is provable.
        try await turn(to: nil, "no page")
        try await viewOnly("page-not-showing", .pageNotShowing)
        try await show(Self.stepping([Self.theme, Self.languages, Self.tools, Self.licence], id: "q-six", count: 6,
                                     step: Self.single(5), since: now - 95), "question 5 of 6")
        try await viewOnly("not-listed", .notListed)
        do {
            // Nothing listed to draw: just "Question 5 of 6" and the words, no empty question row and no
            // "more options" under no options.
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertNil(bar.answerView.moreOptionsLabel)
            XCTAssertTrue(bar.label.isHidden, "no empty question row in the bar")
            XCTAssertNil(popover.pickerHeadlines[cardKey], "no empty headline on the card")
            XCTAssertNil(popover.answerViews[cardKey]?.moreOptionsLabel)
            XCTAssertEqual(popover.pickerPositions[cardKey]?.stringValue, "Question 5 of 6")
        }
        try await show(Self.stepping(id: "q-none", step: Self.single(1, answer: []), since: now - 95), "a step with no way")
        try await viewOnly("not-answerable", .notAnswerable)
        // Answered from here: waiting for the next page, then back on it with ←, then every answer sent.
        try await show(Self.stepping(id: "q-answer", step: Self.single(1), since: now - 95), "a call to answer")
        try await answer(.option(1))
        try await ChangesFixture.wait("the step to leave") { app.paneHosts[key]?.chrome.agent?.question?.step == nil }
        try await viewOnly("awaiting-next-step", .awaitingNextStep)
        try await turn(to: Self.multi(2), "question 2, after question 1")
        try await turn(to: Self.single(1), "back on question 1")
        try await viewOnly("answered-from-here", .answeredFromHere)
        try await turn(to: Self.multi(2), "question 2 again")
        try await answer(.options([2, 4]))
        try await ChangesFixture.wait("the step to leave again") { app.paneHosts[key]?.chrome.agent?.question?.step == nil }
        try await viewOnly("all-answered", .answered)
        // The page changed in the terminal as the answer went.
        try await show(Self.stepping(id: "q-moved", step: Self.single(1), since: now - 95), "a call that moves on")
        fake.answerErrors = [BackendError(code: "stale", message: "question 1 is not the one showing")]
        try await answer(.option(2))
        try await viewOnly("moved-on", .movedOn)

        // 6. Busy twice: the note, and the buttons back.
        try await show(Self.stepping(id: "q-busy", step: Self.single(1), since: now - 95), "a call that stays busy")
        let busy = BackendError(code: "busy", message: "the screen has not caught up yet")
        fake.answerErrors = [busy, busy]
        try await answer(.option(1))
        try await ChangesFixture.wait("the busy note on the bar") { app.paneHosts[key]?.answerBar?.failure == .busy }
        for mode in [Theme.Mode.light, .dark] {
            try await look(mode)
            let bar = try XCTUnwrap(app.paneHosts[key]?.answerBar)
            XCTAssertEqual(bar.answerView.failureLabel?.stringValue, "The terminal was still catching up. Try again.")
            XCTAssertTrue(bar.answerView.optionButtons.allSatisfy(\.isEnabled))
            try save("busy", mode)
            XCTAssertEqual(popover.answerViews[cardKey]?.failureLabel?.stringValue, "The terminal was still catching up. Try again.")
        }
        XCTAssertTrue(fake.keysCalls.isEmpty, "nothing was typed in any of it")
    }
}
