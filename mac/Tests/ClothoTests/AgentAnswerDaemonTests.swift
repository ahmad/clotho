import AppKit
import ClothoKit
import Darwin
import XCTest
@testable import Clotho

/// End to end against a real clothod (0.1.40's `agent.answer`): the app's answer view, drawn from the
/// live agent's policy, sends one `agent.answer` when an option is pressed, and the stand-in for
/// Antigravity receives that option's key and nothing else.
///
/// Each test has an ephemeral daemon of its own under `/tmp/cmac-answer-…`, with the mac role's safe
/// environment (`LocalDaemon.environment`: a fixed PATH and a shell that reads no startup files), so no
/// real `agy`, `claude` or `codex` can start. The stand-in is a `/bin/sh` file named `agy` beside the
/// runtime dir, started by its absolute path; it calls `clothod report --antigravity-hook` itself, so
/// nothing is installed into `~/.gemini`, `~/.claude` or `~/.codex`. Skipped without `CLOTHOD_BIN`, and
/// when that clothod's hello lacks `agent.answer`.
@MainActor
final class AgentAnswerDaemonTests: XCTestCase {
    private var clothod: String!
    private var runtimeDir: String!
    private var standInDir: String { runtimeDir + "-agy" }
    private var window: NSWindow!

    /// The tool call of clothod's recorded `ask_question` event (its `pre_ask_single` fixture).
    private static let askID = "4502bbef-09dc-4edf-b808-60d790733f0c"
    private static let askText = "Which database should the notes app use?"
    private static let askLabels = ["(Recommended) SQLite", "PostgreSQL", "Plain JSON files"]

    override func setUp() async throws {
        guard let binary = ProcessInfo.processInfo.environment["CLOTHOD_BIN"], !binary.isEmpty else {
            throw XCTSkip("no CLOTHOD_BIN: the end-to-end answer test needs a clothod built from main")
        }
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "CLOTHOD_BIN (\(binary)) isn't an executable")
        _ = NSApplication.shared
        clothod = binary
        runtimeDir = "/tmp/cmac-answer-\(getpid())-\(UUID().uuidString.prefix(6))"
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }

    override func tearDown() async throws {
        window?.close()
        guard clothod != nil, let runtimeDir else { return }
        _ = try? run(["shutdown"])
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-f", "runtime-dir \(runtimeDir)"]
        try? pkill.run()
        pkill.waitUntilExit()
        for path in [runtimeDir, runtimeDir + ".sh", standInDir] { try? FileManager.default.removeItem(atPath: path) }
    }

    // MARK: The daemon

    /// `clothod <args> --runtime-dir <dir>` with the mac role's safe test environment. Output goes to a
    /// file, not a pipe: `start` forks the daemon, which must not hold a pipe this reads to its end.
    @discardableResult
    private func run(_ args: [String], environment extra: [String: String] = [:]) throws -> String {
        let dir = runtimeDir!
        let safeShell = LocalDaemon.prepareSafeShell(runtimeDir: dir, devBuild: true)
        XCTAssertEqual(safeShell, dir + ".sh", "the test daemon gets the safe shell")
        var environment = LocalDaemon.environment(base: ProcessInfo.processInfo.environment, runtimeDir: dir, installDir: nil, safeShell: safeShell)
        XCTAssertEqual(environment["PATH"], LocalDaemon.safePath)
        environment.merge(extra) { $1 }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: clothod)
        process.arguments = args + ["--runtime-dir", dir]
        process.environment = environment
        let output = "/tmp/cmac-answer-out-\(UUID().uuidString.prefix(8))"
        FileManager.default.createFile(atPath: output, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: output) }
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: output))
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = handle
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + 15) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        }
        return (try? String(contentsOfFile: output, encoding: .utf8)) ?? ""
    }

    /// What the daemon said, as it came.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [SessionEvent] = []
        func add(_ event: SessionEvent) { lock.withLock { events.append(event) } }
        var all: [SessionEvent] { lock.withLock { events } }

        var hello: Hello? {
            for event in all.reversed() { if case .connected(let hello) = event { return hello } }
            return nil
        }

        func output(of pane: PaneID) -> String {
            var bytes = Data()
            for event in all {
                if case let .output(p, _, b) = event, p == pane { bytes.append(b) }
                if case let .snapshot(p, _, _, _, b) = event, p == pane { bytes = b }
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        /// The pane's agent as the latest event that says so has it.
        func agent(_ pane: PaneID) -> AgentInfo? {
            for event in all.reversed() {
                if case let .agent(id, info) = event, id == pane { return info }
                if case let .pane(found, _) = event, found.id == pane { return found.agent }
                if case let .state(state) = event, let found = state.pane(pane) { return found.agent }
            }
            return nil
        }
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw Failure("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// A backend on the test's own ephemeral daemon with one Pane running `/bin/sh`, subscribed. Skips
    /// when this clothod has no `agent.answer`.
    private func connect() async throws -> (backend: ClothodBackend, collector: Collector, reader: Task<Void, Never>, pane: PaneID) {
        let start: @Sendable () throws -> Void = { [clothod = clothod!, dir = runtimeDir!] in
            // Not on the main actor: the same environment `run` builds, for `clothod start`.
            let safeShell = LocalDaemon.prepareSafeShell(runtimeDir: dir, devBuild: true)
            var environment = LocalDaemon.environment(base: ProcessInfo.processInfo.environment, runtimeDir: dir, installDir: nil, safeShell: safeShell)
            environment.merge(["CLOTHOD_EPHEMERAL": "60", "CLOTHOD_TEST_SETTLE_MS": "300", "CLOTHOD_TEST_OSC_REFILL_MS": "50",
                               "CLOTHOD_TEST_MIN_TURN_MS": "0"]) { $1 }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: clothod)
            process.arguments = ["start", "--runtime-dir", dir]
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
        let backend = ClothodBackend(configuration: .init(socketPath: ClothodBackend.defaultSocketPath(runtimeDir: runtimeDir),
                                                          clientName: "clotho-mac-answer-tests", startDaemon: start))
        let collector = Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        do {
            try await backend.start()
            try await waitFor("hello") { collector.hello != nil }
            guard collector.hello?.features.contains(.agentAnswer) == true else {
                throw XCTSkip("this clothod (\(collector.hello?.version ?? "?")) has no agent.answer: build one from main")
            }
            let created = try await backend.createWorkspace(name: "answer", spawn: SpawnOptions(command: ["/bin/sh"], cwd: "/tmp"))
            _ = try await backend.subscribe(created.pane, haveSeq: nil, scrollback: 100, viewport: Size(cols: 100, rows: 24))
            return (backend, collector, reader, created.pane)
        } catch {
            backend.stop()
            reader.cancel()
            throw error
        }
    }

    // MARK: The stand-in

    /// An executable `/bin/sh` file, written under another name first.
    private func writeScript(_ path: String, _ body: String) throws {
        let draft = path + ".draft"
        XCTAssertTrue(FileManager.default.createFile(atPath: draft, contents: Data(body.utf8), attributes: [.posixPermissions: 0o755]), draft)
        try FileManager.default.moveItem(atPath: draft, toPath: path)
    }

    /// `<runtime dir>-agy/agy`, as in ClothoKit's and clothod's own tests: it asks `OSC 7501 ; ?` as agy
    /// 1.5.27 does, says `agy-ready`, then takes lines until Ctrl-D. `!name` runs the hook script `name`;
    /// `?name [kitty] [paste]` goes raw, switches the named keyboard modes on, prints `<name>.screen`
    /// and appends every byte it is sent to `agy.keys` until a read holds Ctrl-X; any other line is
    /// printed as a BEL-terminated OSC sequence. Also the hook for `ask_question` and the picker's list
    /// page as agy drew it.
    private func makeStandIn() throws -> String {
        let dir = standInDir
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let agy = dir + "/agy"
        try writeScript(agy, """
            #!/bin/sh
            saved=$(stty -g)
            stty raw -echo min 0 time 15
            printf '\\033]11;?\\007\\033]7501;?\\007\\033]11;?\\007'
            dd bs=1 count=200 2>/dev/null > '\(dir)/agy.reply'
            stty "$saved"
            pick() {
              n=$1; shift
              was=$(stty -g); stty raw -echo opost onlcr; printf '\\033[2J\\033[H'
              for f; do case "$f" in kitty) printf '\\033[>5u';; paste) printf '\\033[?2004h';; esac; done
              cat '\(dir)'/"$n.screen"
              while :; do
                dd bs=4096 count=1 2>/dev/null > '\(dir)/agy.chunk'
                [ -s '\(dir)/agy.chunk' ] || break
                cat '\(dir)/agy.chunk' >> '\(dir)/agy.keys'
                case "$(od -An -tx1 '\(dir)/agy.chunk')" in *18*) break;; esac
              done
              stty "$was"; printf '\\033[<u\\033[?2004l\\033[2J\\033[H'; echo agy-keys-done-$n
            }
            echo agy-ready
            while IFS= read -r s; do case "$s" in '!'*) /bin/sh '\(dir)'/"${s#!}";; '?'*) pick ${s#?};; *) printf '\\033]%s\\007' "$s";; esac; done
            echo agy-ended

            """)

        let payload: [String: Any] = [
            "hookEventName": "PreToolUse", "conversationId": "0b6f1c1e-4d5a-4a0e-9f61-2c3d4e5f6a7b", "lastUserInput": "set up the notes app",
            "toolCall": [
                "id": Self.askID, "name": "ask_question",
                "args": ["questions": [["is_multi_select": false, "options": Self.askLabels, "question": Self.askText] as [String: Any]]],
            ] as [String: Any],
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: URL(fileURLWithPath: "\(dir)/ask.json"))
        try writeScript("\(dir)/ask", """
            #!/bin/sh
            CLOTHOD_RUNTIME_DIR='\(runtimeDir!)' '\(clothod!)' report --antigravity-hook --runtime-dir '\(runtimeDir!)' < '\(dir)/ask.json'

            """)

        let lines = [
            "? \(Self.askText)", "", "Question", "\u{2500}\u{2500}\u{2500}\u{2500}", "", "Question 1/1: \(Self.askText)", "",
            "> 1. (Recommended) SQLite", "  2. PostgreSQL", "  3. Plain JSON files", "  4. Write-in...", "",
            "  \u{2191}/\u{2193} Navigate \u{b7} enter Select \u{b7} esc Skip",
            "esc to cancel                                    Gemini 3.1 Pro \u{b7} low",
        ]
        try Data((lines.joined(separator: "\n") + "\nscreen-pick\n").utf8).write(to: URL(fileURLWithPath: "\(dir)/pick.screen"))
        return agy
    }

    private func pickerKeys() -> Data {
        (try? Data(contentsOf: URL(fileURLWithPath: standInDir + "/agy.keys"))) ?? Data()
    }

    private func typeLine(_ line: String, into pane: PaneID, of backend: ClothodBackend) {
        backend.sendInput(pane, Data((line + "\n").utf8))
    }

    /// Starts the stand-in, lets its hook report the question, then its own `blocked`: the agent waits
    /// with `questions` and an offered `question`. No picker is on the screen yet.
    private func ask(in pane: PaneID, of backend: ClothodBackend, collector: Collector) async throws -> AgentInfo {
        let agy = try makeStandIn()
        typeLine(agy, into: pane, of: backend)
        try await waitFor("the stand-in to be ready") { collector.output(of: pane).contains("agy-ready") }
        typeLine("!ask", into: pane, of: backend)
        try await waitFor("the questions, from the hook") { collector.agent(pane)?.questions?.isEmpty == false }
        XCTAssertNil(collector.agent(pane)?.question, "offered only once its own blocked says the picker is up")
        typeLine("7501;state=blocked:kind=permission:app=antigravity:msg=" + Data(Self.askText.utf8).base64EncodedString(), into: pane, of: backend)
        try await waitFor("waiting, with the question") { collector.agent(pane)?.state == .waiting && collector.agent(pane)?.question != nil }
        let agent = try XCTUnwrap(collector.agent(pane))
        XCTAssertEqual(agent.kind, "antigravity")
        XCTAssertEqual(agent.source, "hook")
        XCTAssertEqual(agent.question, AgentQuestion(id: Self.askID, answer: ["option", "text", "skip"], options: 3))
        XCTAssertEqual(agent.questions?.first?.options.map(\.label), Self.askLabels)
        return agent
    }

    /// The answer view for `agent`, in the test's window, sending through the real backend as the app
    /// does: one `agent.answer` per press, its end kept in `tracker`.
    @MainActor
    private final class Presses {
        var sent: [(question: String, answer: AgentAnswer)] = []
        var tracker = AgentAnswerTracker()
        var finished = 0
    }

    private func answerView(for agent: AgentInfo, pane: PaneID, backend: ClothodBackend, presses: Presses) throws -> AgentAnswerView {
        let policy = try XCTUnwrap(agent.answerPolicy(canAnswer: true))
        let view = AgentAnswerView(frame: NSRect(x: 0, y: 0, width: 340, height: 300))
        window.contentView?.subviews.forEach { $0.removeFromSuperview() }
        window.contentView?.addSubview(view)
        view.onAnswer = { question, answer in
            guard presses.tracker.begin(questionID: question, answer) else { return }
            presses.sent.append((question, answer))
            Task { @MainActor in
                var failure: Error?
                do { try await backend.answer(pane: pane, question: question, answer) } catch { failure = error }
                presses.tracker.finish(questionID: question, error: failure, questions: agent.questions ?? [])
                presses.finished += 1
            }
        }
        // Inside the settle nothing can be pressed.
        view.configure(policy: policy, enabled: false, sending: false, failure: nil, style: .card, agentName: agent.shortKindName)
        view.layoutSubtreeIfNeeded()
        return view
    }

    // MARK: Tests

    func testPressingAnOptionSendsItsKeyToThePicker() async throws {
        let (backend, collector, reader, pane) = try await connect()
        defer { backend.stop(); reader.cancel() }
        let agent = try await ask(in: pane, of: backend, collector: collector)

        // Typed text never reaches it: `pane.keys` is refused, and reads as a question.
        do {
            try await backend.sendKeys(pane, text: "PostgreSQL", keys: ["enter"])
            XCTFail("text for an agent that asks with its picker")
        } catch {
            XCTAssertEqual((error as? BackendError)?.isQuestionPending, true, "\(error)")
            XCTAssertEqual(AgentAnswerFailure(error), .questionPending)
        }

        // The picker is up, with agy's keyboard modes.
        typeLine("?pick kitty paste", into: pane, of: backend)
        try await waitFor("the picker's screen") { collector.output(of: pane).contains("screen-pick") }

        let presses = Presses()
        var guardState = DecisionGuard()
        let policy = try XCTUnwrap(agent.answerPolicy(canAnswer: true))
        let guardID = try XCTUnwrap(TriagePopoverController.answerGuardID(policy))
        guardState.show(requestID: guardID, now: Date(), settleDelay: AskBar.settleDelay)
        let view = try answerView(for: agent, pane: pane, backend: backend, presses: presses)
        XCTAssertEqual(view.optionButtons.map(\.title), Self.askLabels)
        XCTAssertNotNil(view.writeInField)
        XCTAssertNotNil(view.skipButton)

        // A press inside the settle sends nothing.
        view.optionButtons[1].performClick(nil)
        XCTAssertTrue(presses.sent.isEmpty)
        try await waitFor("the settle") { guardState.canDecide(requestID: guardID, at: Date()) }
        view.configure(policy: policy, enabled: true, sending: false, failure: nil, style: .card, agentName: agent.shortKindName)

        // The second option, pressed once. (Should the daemon not have the picker on its screen yet it
        // answers not_showing and types nothing; the user presses again, which is a new press.)
        for attempt in 1...20 {
            view.optionButtons[1].performClick(nil)
            XCTAssertEqual(presses.sent.count, attempt, "one press, one agent.answer")
            let expected = attempt
            try await waitFor("the answer's end") { presses.finished == expected }
            guard let failure = presses.tracker.failure else { break }
            guard failure == .notShowing else { return XCTFail("agent.answer was refused: \(failure)") }
            XCTAssertTrue(pickerKeys().isEmpty, "a refusal types nothing")
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        XCTAssertNil(presses.tracker.failure)
        XCTAssertEqual(presses.sent.last?.question, Self.askID, "with the id of the agent's question")
        XCTAssertEqual(presses.sent.last?.answer, .option(2), "and the option's place in the picker")

        try await waitFor("the key at the picker") { !self.pickerKeys().isEmpty }
        try await waitFor("question to leave the agent") { collector.agent(pane)?.question == nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(String(decoding: pickerKeys(), as: UTF8.self), "2", "exactly option 2's key: no Enter, no text, no second write")

        // Answered: the questions stay, nothing more can be pressed, and typed text is still refused.
        let after = try XCTUnwrap(collector.agent(pane))
        XCTAssertTrue(after.holdsPickerQuestion)
        XCTAssertTrue(presses.tracker.isAnswered(after))
        let answered = try XCTUnwrap(after.answerPolicy(canAnswer: true, answered: presses.tracker.isAnswered(after)))
        XCTAssertEqual(answered.viewOnly, .answered)
        view.configure(policy: answered, enabled: true, sending: false, failure: nil, style: .card, agentName: after.shortKindName)
        XCTAssertTrue(view.optionButtons.isEmpty)
        XCTAssertEqual(view.viewOnlyLabel?.stringValue, "Answered. Waiting for Antigravity.")
        // A second answer for the same question is refused by the tracker before it is sent...
        XCTAssertFalse(presses.tracker.begin(questionID: Self.askID, .option(1)))
        // ...and by the daemon, had it been.
        do {
            try await backend.answer(pane: pane, question: Self.askID, .skip)
            XCTFail("a second answer")
        } catch { XCTAssertEqual(AgentAnswerFailure(error), .changed, "\(error)") }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(String(decoding: pickerKeys(), as: UTF8.self), "2")

        // Ctrl-X ends the picker, Ctrl-D the stand-in.
        backend.sendInput(pane, Data([0x18]))
        try await waitFor("the picker to end") { collector.output(of: pane).contains("agy-keys-done-pick") }
        backend.sendInput(pane, Data([0x04]))
    }

    func testAPressBeforeThePickerIsDrawnTypesNothingAndSaysSo() async throws {
        let (backend, collector, reader, pane) = try await connect()
        defer { backend.stop(); reader.cancel() }
        let agent = try await ask(in: pane, of: backend, collector: collector)
        let policy = try XCTUnwrap(agent.answerPolicy(canAnswer: true))

        // The question is offered, but the stand-in still takes lines: no picker on the Pane's screen.
        let presses = Presses()
        let view = try answerView(for: agent, pane: pane, backend: backend, presses: presses)
        view.configure(policy: policy, enabled: true, sending: false, failure: nil, style: .card, agentName: agent.shortKindName)
        view.optionButtons[0].performClick(nil)
        XCTAssertEqual(presses.sent.count, 1)
        XCTAssertEqual(presses.sent.first?.question, Self.askID)
        XCTAssertEqual(presses.sent.first?.answer, .option(1))
        try await waitFor("the refusal") { presses.finished == 1 }
        XCTAssertEqual(presses.tracker.failure, .notShowing)

        // The words show where the user pressed, with the way to the Pane; nothing was typed.
        view.configure(policy: policy, enabled: true, sending: false, failure: presses.tracker.failure, style: .card,
                       agentName: agent.shortKindName)
        XCTAssertEqual(view.failureLabel?.stringValue,
                       "The question isn't on the Pane's screen right now. Try again once it is, or answer it in the terminal.")
        XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(presses.sent.count, 1, "never retried on its own")
        XCTAssertTrue(pickerKeys().isEmpty, "nothing reached the stand-in")
        XCTAssertEqual(collector.agent(pane)?.question?.id, Self.askID, "a refusal marks nothing: the question is still offered")

        // The daemon would take an answer once the picker is back, so every way stays to press: a
        // second press by the user is a second `agent.answer`, and the daemon decides again.
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled), "the question can still be answered")
        XCTAssertEqual(view.writeInField?.isEnabled, true)
        XCTAssertEqual(view.skipButton?.isEnabled, true)
        view.optionButtons[0].performClick(nil)
        XCTAssertEqual(presses.sent.count, 2, "one press, one send")
        try await waitFor("the second refusal") { presses.finished == 2 }
        XCTAssertEqual(presses.tracker.failure, .notShowing)
        XCTAssertTrue(pickerKeys().isEmpty, "still nothing reached the stand-in")

        backend.sendInput(pane, Data([0x04]))
    }
}
