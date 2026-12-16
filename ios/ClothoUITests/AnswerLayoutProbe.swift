import XCTest

/// The answer panel's rule, as the tests check it (AgentAnswerUITests on the iPhone, IPadUITests on the iPad): between a
/// press and the next step, nothing that can be pressed moves. The frames of the panel, its scrolling part, Submit,
/// Skip Question, the Write-in and its Send, every option in view and the bar's Resolve are taken from one snapshot
/// before the press, while the answer is on its way, and after it was refused, and must not change.
enum AnswerLayoutProbe {
    /// The file that lets a made-up `steps-refused` answer come back refused (`-FakeRefusalGate`): the answer stays on
    /// its way until the test makes it, so the test sees it sending however slow the simulator is. On the Mac's `/tmp`,
    /// where the runner and the app both are.
    static let refusalGate = "/tmp/cki-ios-refusal-gate"
    /// The launch arguments that hold the made-up refusal at `refusalGate`.
    static let gated = ["-FakeRefusalGate", refusalGate]

    /// Whether the element with this identifier is one whose place is checked.
    static func isChecked(_ identifier: String) -> Bool {
        identifier.hasPrefix("answerOption-")
            || ["agentAnswerPanel", "answerPanelScroll", "answerSubmit", "answerSkip", "answerWriteInField",
                "answerWriteInSend", "paneBarResolve"].contains(identifier)
    }

    /// The frames of what is checked under `root` (a bar, or the deck's card), by identifier, from one snapshot:
    /// the first element with each identifier, outermost first (an option's button, not its words).
    static func frames(_ root: XCUIElement) -> [String: CGRect] {
        guard let snapshot = try? root.snapshot() else { return [:] }
        var found: [String: CGRect] = [:]
        func walk(_ element: XCUIElementSnapshot) {
            if isChecked(element.identifier), found[element.identifier] == nil { found[element.identifier] = element.frame }
            element.children.forEach(walk)
        }
        walk(snapshot)
        return found
    }

    /// `frames` without the options and the Write-in that are scrolled out of the bar's view: what a tap can reach.
    static func reachable(_ frames: [String: CGRect]) -> [String: CGRect] {
        guard let scroll = frames["answerPanelScroll"] else { return frames }
        return frames.filter { identifier, frame in
            guard identifier.hasPrefix("answerOption-") || identifier == "answerWriteInField" else { return true }
            return scroll.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
    }
}

extension XCTestCase {
    /// The rule on one path. The panel under `root` (the Pane's or the Briefing's bar, or the deck's card) shows
    /// `steps-refused` (question 2 of 2, multi-select: `single` false) or `steps-refused1` (question 1 of 2,
    /// single-select, with the Write-in), launched with `AnswerLayoutProbe.gated`: each answer is on its way until this
    /// lets it be refused `not_showing` (`refusalGate`), once the frames while sending are taken. The control
    /// pressed is as far down as can be: on question 1 the lowest option in view, on question 2 a tick on the lowest
    /// box in view, then Submit All Answers. Before the press, while it is on its way (Sending), after the refusal,
    /// and the same again for a second press, nothing checked (`AnswerLayoutProbe`) moved; the note says why and is
    /// on screen, Open Pane is there and on screen where `openPane`, a ticked box is still ticked and in view, the
    /// control pressed takes a press again, the panel is within `limit` (where one is given) and under the navigation
    /// bar, and its options keep at least an option's room. Screenshots before, sending and refused, named by `place`.
    func assertAPressMovesNothing(_ app: XCUIApplication, in root: XCUIElement, single: Bool, openPane: Bool,
                                  limit: CGFloat?, place: String) {
        func part(_ identifier: String) -> XCUIElement {
            root.descendants(matching: .any).matching(identifier: identifier).firstMatch
        }
        func button(_ identifier: String) -> XCUIElement { root.buttons.matching(identifier: identifier).firstMatch }
        func text(_ element: XCUIElement) -> String {
            guard element.exists else { return "" }
            return element.label.isEmpty ? ((element.value as? String) ?? "") : element.label
        }
        func waitFor(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() > deadline { return false }
                usleep(150_000)
            }
            return true
        }
        func sent() -> Int {
            let log = text(part("fakeAnswerLog"))
            guard log.hasPrefix("sent "), let colon = log.range(of: ": ") else { return 0 }
            return Int(log[log.index(log.startIndex, offsetBy: 5)..<colon.lowerBound]) ?? 0
        }
        let notShowing = "The question isn't on the Pane's screen right now. Try again once it is, or answer it in the terminal."
        let panel = part("agentAnswerPanel")
        let scroll = root.scrollViews.matching(identifier: "answerPanelScroll").firstMatch
        let window = app.windows.firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 15), "\(place): no answer panel")
        XCTAssertTrue(waitFor(10) { text(part("answerPosition")) == (single ? "Question 1 of 2" : "Question 2 of 2") },
                      "\(place): the panel shows \(text(part("answerPosition")))")

        // What scrolls: the bar's question, or the deck's whole card. In view: its middle inside that (and, on the
        // card, where a tap reaches it).
        let container = scroll.exists ? scroll : root.scrollViews.firstMatch
        func inView(_ element: XCUIElement) -> Bool {
            guard element.exists, !element.frame.isEmpty, container.exists else { return false }
            let middle = CGPoint(x: element.frame.midX, y: element.frame.midY)
            return container.frame.contains(middle) && (scroll.exists || element.isHittable)
        }
        // Scrolls until the element is in view, towards where it is: short, slow drags held at their end, so
        // nothing coasts. Done before the frames are taken; the press itself scrolls nothing.
        func reveal(_ element: XCUIElement) {
            for _ in 0..<16 where !inView(element) && element.exists && container.exists {
                // Within what scrolls, where its part is short (a large text size, held sideways).
                let most = max(8, min(120, container.frame.height - 16))
                let step = max(-most, min(most, element.frame.midY - container.frame.midY))
                let middle = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                middle.withOffset(CGVector(dx: 0, dy: step / 2))
                    .press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -step / 2)),
                           withVelocity: .slow, thenHoldForDuration: 0.3)
            }
        }
        let options = (1...(single ? 3 : 4)).map { button("answerOption-\($0)") }
        // At a large text size the question can fill what shows of it: its first option is brought into view.
        if !options.contains(where: inView), let first = options.first { reveal(first) }
        guard let lowest = options.last(where: inView) else {
            XCTFail("\(place): no option in view")
            return
        }
        XCTAssertTrue(waitFor(10) { lowest.isEnabled }, "\(place): \(lowest.identifier) never took a tap")
        let pressed: XCUIElement
        if single {
            pressed = lowest
        } else {
            lowest.tap()
            XCTAssertTrue(waitFor(5) { lowest.value as? String == "checked" }, "\(place): \(lowest.identifier) didn't tick")
            pressed = button("answerSubmit")
            XCTAssertTrue(waitFor(5) { pressed.isEnabled }, "\(place): Submit All Answers stays off with a box ticked")
            // The card scrolls Submit with the options: into view. (The bar pins it under them.)
            if !scroll.exists { reveal(pressed) }
        }
        let tickedInView = !single && inView(lowest)
        XCTAssertTrue(inView(pressed) || pressed.isHittable, "\(place): \(pressed.identifier) isn't in view: \(pressed.frame)")
        // Past the tick's own redraw.
        sleep(1)
        let before = AnswerLayoutProbe.reachable(AnswerLayoutProbe.frames(root))
        for wanted in [pressed.identifier, "agentAnswerPanel"] {
            XCTAssertNotNil(before[wanted], "\(place): \(wanted) wasn't found before the press: \(before.keys.sorted())")
        }
        attachScreen("answer press moves nothing, \(place), before")
        let count = sent()

        for round in 1...2 {
            let when = round == 1 ? "" : " (pressed again)"
            try? FileManager.default.removeItem(atPath: AnswerLayoutProbe.refusalGate)
            pressed.tap()
            let sending = part("answerSending")
            // The answer stays on its way until the gate is made below, however long a query takes.
            XCTAssertTrue(sending.waitForExistence(timeout: 10), "\(place)\(when): nothing says the answer is on its way")
            let whileSending = AnswerLayoutProbe.frames(root)
            if round == 1 { attachScreen("answer press moves nothing, \(place), sending") }
            assertSameFrames(before, whileSending, "\(place), sending\(when)")
            XCTAssertTrue(sending.exists, "\(place)\(when): the answer was no longer on its way when its frames were taken")
            XCTAssertTrue(FileManager.default.createFile(atPath: AnswerLayoutProbe.refusalGate, contents: Data()),
                          "\(place)\(when): couldn't let the refusal come (\(AnswerLayoutProbe.refusalGate))")

            let note = part("answerNote")
            XCTAssertTrue(waitFor(15) { text(note) == notShowing }, "\(place)\(when): the note reads \(text(note))")
            XCTAssertTrue(waitFor(5) { !sending.exists },
                          "\(place)\(when): still sending beside the refusal: \(sending.debugDescription)")
            XCTAssertEqual(sent(), count + round, "\(place)\(when): not one send for one press")
            // Past any animation.
            sleep(1)
            let refused = AnswerLayoutProbe.frames(root)
            assertSameFrames(before, refused, "\(place), refused\(when)")
            XCTAssertTrue(note.isHittable, "\(place)\(when): the note isn't on screen: \(note.frame)")
            XCTAssertLessThanOrEqual(note.frame.maxY, window.frame.maxY + 0.5, "\(place)\(when): the note is off the bottom: \(note.frame)")
            let open = button("answerOpenPane")
            if openPane {
                XCTAssertTrue(open.exists && open.isHittable, "\(place)\(when): no Open Pane on screen after the refusal: \(open.frame)")
            } else {
                XCTAssertFalse(open.exists, "\(place)\(when): Open Pane where the panel is in the Pane")
            }
            if !single {
                XCTAssertEqual(lowest.value as? String, "checked", "\(place)\(when): the refusal cleared the tick")
                if tickedInView {
                    XCTAssertTrue(inView(lowest), "\(place)\(when): the ticked box went out of view: \(lowest.frame)")
                }
            }
            XCTAssertTrue(waitFor(5) { pressed.isEnabled }, "\(place)\(when): \(pressed.identifier) takes no second press after not_showing")
            if let limit {
                XCTAssertLessThanOrEqual(panel.frame.height, limit + 0.5, "\(place)\(when): the panel (\(panel.frame)) is taller than \(limit)")
            }
            // A bar's panel stays under the navigation bar; the deck's card scrolls under its own.
            let navigation = app.navigationBars.firstMatch
            if scroll.exists, navigation.exists {
                XCTAssertGreaterThanOrEqual(panel.frame.minY, navigation.frame.maxY - 0.5,
                                            "\(place)\(when): the panel (\(panel.frame)) is under the navigation bar (\(navigation.frame))")
            }
            if scroll.exists {
                XCTAssertGreaterThanOrEqual(scroll.frame.height, 43.5, "\(place)\(when): no room left for the options: \(scroll.frame)")
            }
            if round == 1 { attachScreen("answer press moves nothing, \(place), refused") }
        }
    }

    /// Where the Pane's bar is up, in Terminal: the terminal, between what is above it (the navigation bar, the Briefing
    /// and Terminal choice) and the bar, keeps at least two lines (of the app's usual 11 pt font: 2 × 13 pt), and the
    /// floating "Fit to phone" and "Bottom", where they show, lie over neither the choice nor the navigation bar.
    func assertTerminalKeepsItsRoom(_ app: XCUIApplication, place: String) {
        let bar = app.descendants(matching: .any).matching(identifier: "paneAgentBar").firstMatch
        let navigation = app.navigationBars.firstMatch
        let modes = app.segmentedControls["paneModeToggle"]
        guard bar.exists, navigation.exists else {
            XCTFail("\(place): no bar or navigation bar to measure the terminal between")
            return
        }
        let top = max(navigation.frame.maxY, modes.exists ? modes.frame.maxY : 0)
        let terminal = bar.frame.minY - top
        XCTAssertGreaterThanOrEqual(terminal, 26, "\(place): the terminal has \(terminal) pt between \(top) and the bar (\(bar.frame)), under two lines")
        for identifier in ["fitToPhone", "scrollToBottom"] {
            let control = app.buttons.matching(identifier: identifier).firstMatch
            guard control.exists, !control.frame.isEmpty else { continue }
            XCTAssertFalse(control.frame.intersects(navigation.frame),
                           "\(place): \(identifier) (\(control.frame)) lies over the navigation bar (\(navigation.frame))")
            if modes.exists {
                XCTAssertFalse(control.frame.intersects(modes.frame),
                               "\(place): \(identifier) (\(control.frame)) lies over the Briefing and Terminal choice (\(modes.frame))")
            }
            XCTAssertLessThanOrEqual(control.frame.maxY, bar.frame.minY + 0.5, "\(place): \(identifier) (\(control.frame)) lies over the bar")
        }
    }

    /// Every frame in `before` is in `after`, where it was.
    func assertSameFrames(_ before: [String: CGRect], _ after: [String: CGRect], _ what: String) {
        for (identifier, frame) in before.sorted(by: { $0.key < $1.key }) {
            guard let now = after[identifier] else {
                XCTFail("\(what): \(identifier) went (it was at \(frame))")
                continue
            }
            let moved = abs(now.minX - frame.minX) > 0.5 || abs(now.minY - frame.minY) > 0.5
                || abs(now.width - frame.width) > 0.5 || abs(now.height - frame.height) > 0.5
            XCTAssertFalse(moved, "\(what): \(identifier) moved from \(frame) to \(now)")
        }
    }
}
