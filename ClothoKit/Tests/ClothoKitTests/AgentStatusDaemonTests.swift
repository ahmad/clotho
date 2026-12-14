@testable import ClothoKit
import Darwin
import XCTest

/// clothod 0.1.33's agent status against a real daemon, each test with its own ephemeral one: a
/// notification from any program (`source: "osc"`), a script's report under a kind of its own, what an
/// ack does to each, and a pane's progress. Skipped when clothod isn't built, and each test when hello
/// lacks its feature. (The change token's test is at the end, with GitChangesDaemonTests' repository.)
///
/// clothod 0.1.39's `idle` and `plain_text` are here too, with a stand-in for Antigravity: a `/bin/sh`
/// file named `agy` in a directory of the test's own, started by its absolute path, that prints the
/// bytes agy 1.5.27 prints. No real agent CLI runs (TestClothod's PATH and shell see to that), and no
/// hook is installed anywhere: the stand-in calls `clothod report --antigravity-hook` itself.
final class AgentStatusDaemonTests: XCTestCase {
    var clothod: String!
    var runtimeDir: String!
    /// The stand-in's directory, beside the runtime dir (so under the same `/tmp/cmac-*` prefix), once
    /// a test has made one.
    var standInDir: String?

    override func setUpWithError() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let binary = ProcessInfo.processInfo.environment["CLOTHOD_BIN"]
            ?? package.deletingLastPathComponent().appendingPathComponent("clothod/target/debug/clothod").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "clothod isn't built")
        // Assigned only once nothing can skip any more, so tearDown has a daemon to stop exactly when
        // one could have been started.
        clothod = binary
        let prefix = ProcessInfo.processInfo.environment["CLOTHOKIT_RUNTIME_PREFIX"] ?? "/tmp/ckt-"
        runtimeDir = "\(prefix)\(getpid())-\(UUID().uuidString.prefix(6))"
    }

    override func tearDown() {
        if let clothod, let runtimeDir {
            TestClothod.shutdown(clothod, runtimeDir: runtimeDir)
            try? FileManager.default.removeItem(atPath: runtimeDir)
        }
        if let standInDir { try? FileManager.default.removeItem(atPath: standInDir) }
        standInDir = nil
    }

    // MARK: Helpers

    typealias Collector = FakeBackendTests.Collector

    func waitFor(_ what: String, timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The pane as its latest `pane` event has it.
    static func latestPane(_ pane: PaneID, in collector: Collector) -> Pane? {
        for event in collector.all.reversed() {
            if case let .pane(found, _) = event, found.id == pane { return found }
        }
        return nil
    }

    /// The pane's agent as the latest event that says so has it (an `agent` event, a `pane` event or a
    /// whole `state`): `.some(nil)` when that says there is none, nil when nothing said anything yet.
    static func agent(_ pane: PaneID, in collector: Collector) -> AgentInfo?? {
        for event in collector.all.reversed() {
            if case let .agent(id, info) = event, id == pane { return .some(info) }
            if case let .pane(found, _) = event, found.id == pane { return .some(found.agent) }
            if case let .state(state) = event, let found = state.pane(pane) { return .some(found.agent) }
        }
        return nil
    }

    /// Whether the latest word on the pane's agent is that there is none.
    static func hasNoAgent(_ pane: PaneID, in collector: Collector) -> Bool {
        guard let said = agent(pane, in: collector) else { return false }
        return said == nil
    }

    /// A backend on the test's own ephemeral daemon, connected, with a Workspace whose pane is an
    /// interactive `/bin/sh`, subscribed (so its output can be read). Skips when this clothod's hello
    /// lacks `feature`. The rise bucket refills fast and the settle window is short, as in
    /// ClothodBackendTests. `command` nil is the daemon's default shell (TestClothod's safe one);
    /// `environment` is added to the daemon's.
    func connect(needing feature: Hello.Feature, command: [String]? = ["/bin/sh"], environment: [String: String] = [:]) async throws
        -> (backend: ClothodBackend, collector: Collector, reader: Task<Void, Never>, pane: PaneID) {
        let clothod = clothod!, dir = runtimeDir!
        let backend = ClothodBackend(configuration: .init(
            socketPath: ClothodBackend.defaultSocketPath(runtimeDir: dir), clientName: "clothokit-agent-status-tests",
            startDaemon: {
                // A private runtime dir needs an ephemeral instance, with its own config.
                _ = try TestClothod.run(clothod, ["start"], runtimeDir: dir, environment: [
                    "CLOTHOD_EPHEMERAL": "60", "CLOTHOD_CONFIG": dir + "/config.toml",
                    "CLOTHOD_TEST_SETTLE_MS": "300", "CLOTHOD_TEST_OSC_REFILL_MS": "200",
                ].merging(environment) { $1 })
            }))
        let collector = Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        do {
            try await backend.start()
            guard let hello = backend.locked({ backend.lastHello }), hello.features.contains(feature) else {
                throw XCTSkip("this clothod predates \(feature.rawValue)")
            }
            let created = try await backend.createWorkspace(name: "status", spawn: SpawnOptions(command: command, cwd: "/tmp"))
            _ = try await backend.subscribe(created.pane, haveSeq: nil, scrollback: 100, viewport: Size(cols: 100, rows: 24))
            return (backend, collector, reader, created.pane)
        } catch {
            backend.stop()
            reader.cancel()
            throw error
        }
    }

    /// Types a line into the pane's shell (or into the program reading there).
    func typeLine(_ line: String, into pane: PaneID, of backend: ClothodBackend) {
        backend.sendInput(pane, Data((line + "\n").utf8))
    }

    // MARK: The Antigravity stand-in (clothod 0.1.39)

    /// Whether a daemon version (hello's `version`, "0.1.39") is at least `minimum`, number by number.
    /// `idle` and `plain_text` have no feature name, so the version is all there is to go by.
    static func version(_ version: String, isAtLeast minimum: [Int]) -> Bool {
        let parts = version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for (index, wanted) in minimum.enumerated() {
            let have = index < parts.count ? parts[index] : 0
            if have != wanted { return have > wanted }
        }
        return true
    }

    /// Skips unless the connected daemon is 0.1.39 or newer.
    func skipUnlessTheDaemonSendsIdle(_ backend: ClothodBackend) throws {
        let version = backend.locked({ backend.lastHello })?.version ?? ""
        try XCTSkipUnless(Self.version(version, isAtLeast: [0, 1, 39]), "this clothod (\(version)) predates idle and plain_text (0.1.39)")
    }

    /// What the daemon is started with for these tests (as in clothod's own tests of the same flow).
    static let antigravityEnvironment = ["CLOTHOD_TEST_SETTLE_MS": "300", "CLOTHOD_TEST_OSC_REFILL_MS": "50", "CLOTHOD_TEST_MIN_TURN_MS": "0"]

    static let agyIdle = "7501;state=idle:app=antigravity"

    /// agy's `blocked` report with `text` as its message (base64, as agy sends it).
    static func agyBlocked(_ text: String) -> String {
        "7501;state=blocked:kind=permission:app=antigravity:msg=" + Data(text.utf8).base64EncodedString()
    }

    /// An executable `/bin/sh` file. Written under another name first, so the name that gets run was
    /// never open for writing.
    static func writeScript(_ path: String, _ body: String) throws {
        let draft = path + ".draft"
        XCTAssertTrue(FileManager.default.createFile(atPath: draft, contents: Data(body.utf8), attributes: [.posixPermissions: 0o755]), draft)
        try FileManager.default.moveItem(atPath: draft, toPath: path)
    }

    /// Makes the stand-in: `<runtime dir>-agy/agy`, a `/bin/sh` file under the name clothod reads as
    /// Antigravity. It asks as agy 1.5.27 does at its start (`OSC 7501 ; ?` between two colour queries,
    /// BEL-terminated), reads what the terminal answers into `agy.reply` (for up to 1.5 s after the
    /// last byte), says `agy-ready`, then takes lines until Ctrl-D: `!name` runs the hook script `name`
    /// from its directory (as agy runs its hooks, from its own process), `?name [kitty] [paste]` shows a
    /// screen and takes keys (`pick`), any other line is printed as a BEL-terminated OSC sequence.
    /// Returns its path.
    ///
    /// `?name` (as in clothod's own tests): the terminal goes raw, the keyboard modes named are switched
    /// on (kitty flags 5, bracketed paste, as agy 1.5.27 sets them), and `<name>.screen` from its
    /// directory is printed on a cleared screen. What then arrives is appended to `agy.keys`, until a
    /// read holds Ctrl-X. Then the terminal is as it was, the screen is clear, and it says
    /// `agy-keys-done-<name>`.
    func makeStandIn() throws -> String {
        let dir = runtimeDir! + "-agy"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        standInDir = dir
        let agy = dir + "/agy"
        try Self.writeScript(agy, """
            #!/bin/sh
            saved=$(stty -g)
            stty -icanon -echo min 0 time 15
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
        return agy
    }

    /// A hook script for the stand-in's `!name`: an Antigravity hook event handed to
    /// `clothod report --antigravity-hook` directly, as agy's installed hook would. The test's runtime
    /// dir is named both ways, so the report can only ever reach the test's daemon. Nothing is
    /// installed into `~/.gemini`, `~/.claude` or `~/.codex`.
    func makeHook(_ name: String, event: String, more: [String: Any] = [:]) throws {
        let dir = try XCTUnwrap(standInDir)
        var payload: [String: Any] = ["hookEventName": event, "conversationId": "0b6f1c1e-4d5a-4a0e-9f61-2c3d4e5f6a7b", "lastUserInput": "install the deps"]
        payload.merge(more) { $1 }
        try JSONSerialization.data(withJSONObject: payload).write(to: URL(fileURLWithPath: "\(dir)/\(name).json"))
        try Self.writeScript("\(dir)/\(name)", """
            #!/bin/sh
            CLOTHOD_RUNTIME_DIR='\(runtimeDir!)' '\(clothod!)' report --antigravity-hook --runtime-dir '\(runtimeDir!)' < '\(dir)/\(name).json'

            """)
    }

    /// Starts the stand-in in the pane by its absolute path and waits until it has asked, been
    /// answered, and takes lines.
    func startStandIn(_ agy: String, in pane: PaneID, of backend: ClothodBackend, collector: Collector) async throws {
        typeLine(agy, into: pane, of: backend)
        try await waitFor("the stand-in to be ready") { collector.output(of: pane).contains("agy-ready") }
        let reply = (try? Data(contentsOf: URL(fileURLWithPath: standInDir! + "/agy.reply"))) ?? Data()
        XCTAssertTrue(String(decoding: reply, as: UTF8.self).contains("]7501;?:states="),
                      "clothod answers Antigravity's query; the stand-in read \(String(decoding: reply, as: UTF8.self).debugDescription)")
    }

    /// The tool call id of clothod's recorded `ask_question` event (its `pre_ask_single` fixture).
    static let askID = "4502bbef-09dc-4edf-b808-60d790733f0c"
    static let askText = "Which database should the notes app use?"
    static let askLabels = ["(Recommended) SQLite", "PostgreSQL", "Plain JSON files"]

    /// The picker's list page for the stand-in's `?pick`, as agy 1.5.27 drew it (from clothod's tests):
    /// the heading and footer are what the daemon looks for before it sends an answer's keys.
    func makePickerScreen() throws {
        let dir = try XCTUnwrap(standInDir)
        let lines = [
            "? \(Self.askText)", "", "Question", "\u{2500}\u{2500}\u{2500}\u{2500}", "", "Question 1/1: \(Self.askText)", "",
            "> 1. (Recommended) SQLite", "  2. PostgreSQL", "  3. Plain JSON files", "  4. Write-in...", "",
            "  \u{2191}/\u{2193} Navigate \u{b7} enter Select \u{b7} esc Skip",
            "esc to cancel                                    Gemini 3.1 Pro \u{b7} low",
        ]
        try Data((lines.joined(separator: "\n") + "\nscreen-pick\n").utf8).write(to: URL(fileURLWithPath: "\(dir)/pick.screen"))
    }

    /// Every byte the stand-in's `?name` runs were sent.
    func pickerKeys() -> Data {
        (try? Data(contentsOf: URL(fileURLWithPath: (standInDir ?? "") + "/agy.keys"))) ?? Data()
    }

    /// The pane's agent as each `agent` and `pane` event had it, in order, with the event's index.
    static func agents(of pane: PaneID, in collector: Collector) -> [(index: Int, agent: AgentInfo?)] {
        collector.all.enumerated().compactMap { index, event -> (index: Int, agent: AgentInfo?)? in
            if case let .agent(id, info) = event, id == pane { return (index, info) }
            if case let .pane(found, _) = event, found.id == pane { return (index, found.agent) }
            return nil
        }
    }

    /// Whether an `agent.resolved` for this attention id was collected.
    static func resolved(_ attentionId: UInt64, of pane: PaneID, in collector: Collector) -> Bool {
        collector.all.contains { event in
            if case let .agentResolved(id, resolvedId) = event { return id == pane && resolvedId == attentionId }
            return false
        }
    }

    // MARK: Tests

    /// (0) The harness itself: a pane with no command (the daemon's default shell, run as a login
    /// shell) finds no agent CLI, and its PATH is TestClothod's fixed one.
    func testATestDaemonsDefaultShellFindsNoAgentCLI() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .agents, command: nil)
        defer { backend.stop(); reader.cancel() }

        // What is typed is echoed, so each expected line differs from the text that asks for it.
        typeLine(#"echo "found=[$(for c in agy claude codex; do command -v $c; done)]""#, into: pane, of: backend)
        typeLine(#"echo "path=[$PATH]""#, into: pane, of: backend)
        typeLine("echo harness-done-$((3+4))", into: pane, of: backend)
        try await waitFor("the shell's answers") { collector.output(of: pane).contains("harness-done-7") }
        let output = collector.output(of: pane)
        XCTAssertTrue(output.contains("found=[]"), "an agent CLI is on a test daemon's PATH: \(output.debugDescription)")
        XCTAssertTrue(output.contains("path=[\(TestClothod.safePath)]"), "the pane's PATH isn't the fixed one: \(output.debugDescription)")
    }

    /// (6) A fresh Antigravity (clothod 0.1.39): "Trust this folder?" is a real wait, up at once;
    /// answered, agy says `idle`, and that is an agent at rest: done with `idle`, no attention, in no
    /// group that shows, its text plain, the wait resolved by its id, and nothing raised afterwards.
    func testAntigravitysStartupPromptThenIdleIsARestingAgent() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .agentOsc, environment: Self.antigravityEnvironment)
        defer { backend.stop(); reader.cancel() }
        try skipUnlessTheDaemonSendsIdle(backend)
        let current = { Self.agent(pane, in: collector).flatMap { $0 } }

        let agy = try makeStandIn()
        try await startStandIn(agy, in: pane, of: backend, collector: collector)
        typeLine(Self.agyBlocked("Trust this folder?"), into: pane, of: backend)
        try await waitFor("the trust prompt's wait") { current()?.needsAttention == true }
        let waiting = try XCTUnwrap(current())
        XCTAssertEqual(waiting.kind, "antigravity")
        XCTAssertEqual(waiting.source, "osc")
        XCTAssertEqual(waiting.state, .waiting)
        XCTAssertEqual(waiting.message, "Trust this folder?")
        XCTAssertFalse(waiting.isIdle)
        XCTAssertEqual(waiting.attentionGroup, .needsYou)
        let attentionId = try XCTUnwrap(waiting.attentionId, "the wait has an attention id")

        // Answered: agy is at its prompt. Not the first agent event (those are `starting` / `detected`):
        // the one that says idle.
        typeLine(Self.agyIdle, into: pane, of: backend)
        try await waitFor("idle") { current()?.isIdle == true }
        let idle = try XCTUnwrap(current())
        XCTAssertEqual(idle.kind, "antigravity")
        XCTAssertEqual(idle.state, .done)
        XCTAssertNotEqual(idle.attention, true)
        XCTAssertFalse(idle.needsAttention)
        XCTAssertNil(idle.attentionGroup, "an idle agent is in no attention group")
        XCTAssertNil(idle.activeStatusGroup, "nor in the Mac's inbox, tab marks or Overview")
        XCTAssertEqual(idle.statusGroup, .working, "the iOS list's catch-all")
        XCTAssertTrue(idle.drawsPlainText)
        try await waitFor("agent.resolved for the wait") { Self.resolved(attentionId, of: pane, in: collector) }

        // Past the settle time (300 ms here): no later event raises attention, and it is still idle.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let history = Self.agents(of: pane, in: collector)
        let firstIdle = try XCTUnwrap(history.first { $0.agent?.isIdle == true }?.index)
        for entry in history where entry.index > firstIdle {
            XCTAssertNotEqual(entry.agent?.attention, true, "attention after idle: \(String(describing: entry.agent))")
            XCTAssertNotEqual(entry.agent?.needsAttention, true)
        }
        let state = try await backend.getState()
        XCTAssertEqual(state.pane(pane)?.agent?.isIdle, true, "state.get has it too")
        XCTAssertNotEqual(state.pane(pane)?.agent?.attention, true)
        // Ctrl-D ends the stand-in.
        backend.sendInput(pane, Data([0x04]))
    }

    /// (7) A hooked Antigravity (clothod 0.1.39): the agent is the hooks' (`source: "hook"`), but the
    /// wait its `blocked` report begins carries the terminal's text, flagged `plain_text`: shown as
    /// typed, Markdown characters and all. agy's `idle` ends that wait: idle, no flag, the turn's
    /// prompt and tool gone, the wait resolved.
    func testAHookedAntigravitysWaitIsPlainTextAndIdleEndsIt() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .agentOsc, environment: Self.antigravityEnvironment)
        defer { backend.stop(); reader.cancel() }
        try skipUnlessTheDaemonSendsIdle(backend)
        let current = { Self.agent(pane, in: collector).flatMap { $0 } }

        let agy = try makeStandIn()
        try makeHook("prompt", event: "PreInvocation")
        try makeHook("pre", event: "PreToolUse", more: ["toolCall": ["name": "run_command", "args": ["CommandLine": "touch x", "Cwd": "/p"]] as [String: Any]])
        try await startStandIn(agy, in: pane, of: backend, collector: collector)
        typeLine("!prompt", into: pane, of: backend)
        typeLine("!pre", into: pane, of: backend)
        try await waitFor("the tool, from the hook") { current()?.tool == "run_command" }
        let running = try XCTUnwrap(current())
        XCTAssertEqual(running.kind, "antigravity")
        XCTAssertEqual(running.source, "hook")
        XCTAssertEqual(running.state, .running)
        XCTAssertNotEqual(running.plainText, true)

        let text = "Approve Bash: touch `x_y` *now*"
        typeLine(Self.agyBlocked(text), into: pane, of: backend)
        try await waitFor("waiting, from its blocked report") { current()?.state == .waiting && current()?.needsAttention == true }
        let waiting = try XCTUnwrap(current())
        XCTAssertEqual(waiting.kind, "antigravity")
        XCTAssertEqual(waiting.source, "hook", "the agent stays the hooks'")
        XCTAssertFalse(waiting.isOscSourced)
        XCTAssertEqual(waiting.plainText, true)
        XCTAssertTrue(waiting.drawsPlainText)
        XCTAssertEqual(waiting.message, text)
        XCTAssertEqual(waiting.headline, text, "shown as typed: no Markdown reading of the terminal's text")
        XCTAssertFalse(waiting.isIdle)
        let attentionId = try XCTUnwrap(waiting.attentionId, "the wait has an attention id")

        // Cancelled: agy is back at its prompt.
        typeLine(Self.agyIdle, into: pane, of: backend)
        try await waitFor("idle") { current()?.isIdle == true }
        let idle = try XCTUnwrap(current())
        XCTAssertEqual(idle.source, "hook")
        XCTAssertEqual(idle.state, .done)
        XCTAssertFalse(idle.needsAttention)
        XCTAssertNil(idle.activeStatusGroup)
        XCTAssertNotEqual(idle.plainText, true, "the wait's text went with the wait")
        XCTAssertNil(idle.prompt, "so did the turn")
        XCTAssertNil(idle.tool)
        XCTAssertNil(idle.toolInput)
        try await waitFor("agent.resolved for the wait") { Self.resolved(attentionId, of: pane, in: collector) }
        // Ctrl-D ends the stand-in.
        backend.sendInput(pane, Data([0x04]))
    }

    /// (8) A hooked Antigravity asks with `ask_question` (clothod 0.1.40, feature `agent.answer`): the
    /// hook brings `questions`, and from then on typed text is refused. Its own `blocked` brings
    /// `question` with the ways to answer; `agent.answer` sends the picker's key, once.
    func testAHookedAntigravitysQuestionIsAnsweredThroughItsPicker() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .agentAnswer, environment: Self.antigravityEnvironment)
        defer { backend.stop(); reader.cancel() }
        let current = { Self.agent(pane, in: collector).flatMap { $0 } }

        let agy = try makeStandIn()
        try makePickerScreen()
        // The toolCall of clothod's recorded PreToolUse event for `ask_question` (pre_ask_single).
        try makeHook("ask", event: "PreToolUse", more: ["toolCall": [
            "id": Self.askID,
            "name": "ask_question",
            "args": ["questions": [["is_multi_select": false, "options": Self.askLabels, "question": Self.askText] as [String: Any]]],
        ] as [String: Any]])
        try await startStandIn(agy, in: pane, of: backend, collector: collector)

        // The hook: what it asks, before the picker draws. No `question` yet, so nothing to press.
        typeLine("!ask", into: pane, of: backend)
        try await waitFor("the questions, from the hook") { current()?.questions?.isEmpty == false }
        let asked = try XCTUnwrap(current())
        XCTAssertEqual(asked.kind, "antigravity")
        XCTAssertEqual(asked.source, "hook")
        XCTAssertEqual(asked.tool, "ask_question")
        XCTAssertEqual(asked.questions?.count, 1)
        XCTAssertEqual(asked.questions?.first?.question, Self.askText)
        XCTAssertEqual(asked.questions?.first?.multiSelect, false)
        XCTAssertEqual(asked.questions?.first?.options.map(\.label), Self.askLabels)
        XCTAssertNil(asked.question, "offered only once its own blocked says the picker is up")
        XCTAssertNil(asked.choices, "an Antigravity agent never has choices")
        XCTAssertTrue(asked.holdsPickerQuestion)
        XCTAssertEqual(asked.pendingChoices, [])
        XCTAssertFalse(asked.acceptsReplies)
        XCTAssertEqual(asked.answerPolicy(canAnswer: true)?.viewOnly, .notOffered)

        // No typed reply reaches it, from the hook's report on.
        do {
            try await backend.sendKeys(pane, text: "PostgreSQL", keys: ["enter"])
            XCTFail("text for an agent that asks with its picker")
        } catch {
            XCTAssertEqual((error as? BackendError)?.code, "question_pending")
            XCTAssertEqual(AgentAnswerFailure(error), .questionPending)
        }

        // agy's own blocked: waiting, and the question is offered with its three ways.
        typeLine(Self.agyBlocked(Self.askText), into: pane, of: backend)
        try await waitFor("waiting, with the question") { current()?.state == .waiting && current()?.question != nil }
        let waiting = try XCTUnwrap(current())
        let offered = try XCTUnwrap(waiting.question)
        XCTAssertEqual(offered.id, Self.askID)
        XCTAssertEqual(offered.answer, ["option", "text", "skip"])
        XCTAssertEqual(offered.options, 3)
        if backend.locked({ backend.lastHello })?.features.contains(.agentAnswerSteps) == true {
            // clothod 0.1.41: a call of one question always shows its question 1, read or not.
            XCTAssertEqual(offered.count, 1)
            XCTAssertEqual(offered.step, AgentQuestion.Step(index: 1, multi: false, options: 3, answer: ["option", "text", "skip"]))
        } else {
            XCTAssertNil(offered.count)
            XCTAssertNil(offered.step)
        }
        XCTAssertEqual(waiting.questions, asked.questions)
        XCTAssertTrue(waiting.needsAttention)
        XCTAssertFalse(waiting.acceptsReplies)
        let policy = try XCTUnwrap(waiting.answerPolicy(canAnswer: true))
        XCTAssertNil(policy.viewOnly)
        XCTAssertEqual(policy.questionID, Self.askID)
        XCTAssertEqual(policy.options.map(\.canPick), [true, true, true])
        XCTAssertEqual(policy.options.map(\.title), ["SQLite", "PostgreSQL", "Plain JSON files"])
        XCTAssertEqual(policy.options.first?.tag, "Recommended")
        XCTAssertTrue(policy.allowsWriteIn)
        XCTAssertTrue(policy.allowsSkip)
        XCTAssertEqual(policy.unlistedOptions, 0)

        // Another question's id answers nothing.
        do {
            try await backend.answer(pane: pane, question: "not-this-one", .option(2))
            XCTFail("a wrong id")
        } catch { XCTAssertEqual(AgentAnswerFailure(error), .changed, "\(error)") }

        // The picker is up (the stand-in shows its list, with agy's keyboard modes): option 2 is the
        // digit, and nothing else.
        typeLine("?pick kitty paste", into: pane, of: backend)
        try await waitFor("the picker's screen") { collector.output(of: pane).contains("screen-pick") }
        // The daemon reads its own screen for the check; give the list a moment to be on it.
        var sent = false
        for _ in 0 ..< 20 where !sent {
            do {
                try await backend.answer(pane: pane, question: Self.askID, .option(2))
                sent = true
            } catch {
                // Only "not on the screen yet" is worth another look, and (0.1.41) "the screen hasn't
                // caught up with what was typed yet" (busy, for at most 2 s): neither typed anything.
                // Anything else is the test's failure.
                let failure = AgentAnswerFailure(error)
                guard failure == .notShowing || failure == .busy else { throw error }
                try await Task.sleep(nanoseconds: failure == .busy ? 300_000_000 : 100_000_000)
            }
        }
        XCTAssertTrue(sent, "agent.answer went")
        try await waitFor("the key at the picker") { !self.pickerKeys().isEmpty }
        try await waitFor("question to leave the agent") { current()?.question == nil }
        let answered = try XCTUnwrap(current())
        XCTAssertNil(answered.question, "answered")
        XCTAssertEqual(answered.questions, asked.questions, "the questions stay until Antigravity moves on")
        XCTAssertEqual(answered.state, .waiting)
        XCTAssertTrue(answered.holdsPickerQuestion)
        XCTAssertEqual(answered.answerPolicy(canAnswer: true)?.viewOnly, .notOffered)

        // One answer per question.
        do {
            try await backend.answer(pane: pane, question: Self.askID, .skip)
            XCTFail("a second answer")
        } catch { XCTAssertEqual(AgentAnswerFailure(error), .changed, "\(error)") }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(String(decoding: pickerKeys(), as: UTF8.self), "2", "exactly the digit: no Enter, no second write")

        // Ctrl-X ends the picker, Ctrl-D the stand-in.
        backend.sendInput(pane, Data([0x18]))
        try await waitFor("the picker to end") { collector.output(of: pane).contains("agy-keys-done-pick") }
        backend.sendInput(pane, Data([0x04]))
    }

    /// (1) `printf '\033]9;Build finished\007'`: a notification from any program is an agent of kind
    /// `other`, source `osc`, waiting, with attention, that needs the user. Its text is plain.
    func testANotificationFromAnyProgram() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .agentOsc)
        defer { backend.stop(); reader.cancel() }

        typeLine(#"printf '\033]9;Build finished\007'"#, into: pane, of: backend)
        try await waitFor("the notification's agent") { Self.agent(pane, in: collector).flatMap { $0 }?.needsAttention == true }
        let agent = try XCTUnwrap(Self.agent(pane, in: collector).flatMap { $0 })
        XCTAssertEqual(agent.kind, "other")
        XCTAssertEqual(agent.source, "osc")
        XCTAssertTrue(agent.isOscSourced)
        XCTAssertEqual(agent.state, .waiting)
        XCTAssertEqual(agent.attention, true)
        XCTAssertEqual(agent.needsUser, true)
        XCTAssertEqual(agent.message, "Build finished")
        XCTAssertFalse(agent.isSummaryPending, "no model rewrites a program's output")
        // What the apps show for it.
        XCTAssertEqual(agent.headline, "Build finished")
        XCTAssertEqual(agent.kindName, "Agent")
        XCTAssertEqual(agent.kindSymbolName, AgentKind.genericSymbol)
        XCTAssertFalse(agent.acceptsReplies)
        let notice = AgentNotice(info: agent, machine: "devbox", workspace: "status")
        XCTAssertEqual(notice.title, "status · Agent needs you")
        XCTAssertEqual(notice.body, "Build finished")
        // The model has it too.
        let state = try await backend.getState()
        XCTAssertEqual(state.pane(pane)?.agent?.source, "osc")
        XCTAssertEqual(state.pane(pane)?.agent?.attention, true)
    }

    /// (2) `clothod report --kind deploy --state waiting --message …` typed at the prompt: an agent of
    /// kind `deploy` with attention. The reporter has ended, so an ack removes it.
    func testAScriptsReportUnderItsOwnKindIsRemovedByAnAck() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .agentKinds)
        defer { backend.stop(); reader.cancel() }

        // The runtime dir is named in the line too, so this report can only ever reach the test's daemon.
        typeLine("CLOTHOD_RUNTIME_DIR='\(runtimeDir!)' \"\(clothod!)\" report --kind deploy --state waiting --message 'Deploy needs approval'",
             into: pane, of: backend)
        try await waitFor("the report's agent") { Self.agent(pane, in: collector).flatMap { $0 }?.needsAttention == true }
        let agent = try XCTUnwrap(Self.agent(pane, in: collector).flatMap { $0 })
        XCTAssertEqual(agent.kind, "deploy", "a name of its own is kept")
        XCTAssertEqual(agent.state, .waiting)
        XCTAssertEqual(agent.attention, true)
        XCTAssertEqual(agent.message, "Deploy needs approval")
        XCTAssertFalse(agent.isOscSourced)
        XCTAssertEqual(agent.kindName, "deploy", "shown by its name")
        XCTAssertEqual(agent.kindSymbolName, AgentKind.genericSymbol)
        XCTAssertFalse(AgentKind.of(agent.kind).isKnown)
        XCTAssertFalse(agent.acceptsReplies, "a script has nobody to answer")

        // At the prompt again (the reporter was the whole job): the ack takes it out of the list.
        try await backend.ackAgent(pane)
        try await waitFor("the agent to be removed") { Self.hasNoAgent(pane, in: collector) }
        let state = try await backend.getState()
        XCTAssertNotNil(state.pane(pane), "the pane stays")
        XCTAssertNil(state.pane(pane)?.agent, "an ack removes a pane-bound agent whose program has ended")
    }

    /// (3) A notification acknowledged while its program still runs: the agent stays, without
    /// attention, and is gone once the program has ended.
    func testAnAckWhileTheProgramRunsKeepsTheAgentUntilItEnds() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .agentOsc)
        defer { backend.stop(); reader.cancel() }

        typeLine(#"sh -c 'printf "\033]9;hi\007"; sleep 20'"#, into: pane, of: backend)
        try await waitFor("the notification's agent") { Self.agent(pane, in: collector).flatMap { $0 }?.needsAttention == true }
        XCTAssertEqual(Self.agent(pane, in: collector).flatMap { $0 }?.message, "hi")

        try await backend.ackAgent(pane)
        // The next `pane` event after the ack: the agent, with attention false.
        try await waitFor("a pane event without attention") {
            guard let found = Self.latestPane(pane, in: collector) else { return false }
            return found.agent == nil || found.agent?.attention != true
        }
        let acked = try XCTUnwrap(Self.latestPane(pane, in: collector))
        let kept = try XCTUnwrap(acked.agent, "it stays listed while its program runs")
        XCTAssertNotEqual(kept.attention, true)
        XCTAssertFalse(kept.needsAttention)
        XCTAssertEqual(kept.source, "osc")
        XCTAssertEqual(kept.state, .waiting)
        XCTAssertEqual(kept.message, "hi")
        // Still there a moment later: sleep runs on.
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertFalse(Self.hasNoAgent(pane, in: collector), "not removed while its program runs")

        // Ctrl-C ends the program; the agent goes with it (the daemon looks once a second).
        backend.sendInput(pane, Data([0x03]))
        try await waitFor("the agent to go with its program", timeout: 15) { Self.hasNoAgent(pane, in: collector) }
        let state = try await backend.getState()
        XCTAssertNil(state.pane(pane)?.agent)
    }

    /// (4) OSC 9;4: the pane's progress appears with each state and clears, and never makes an agent.
    func testProgressAppearsWithEachStateAndClears() async throws {
        let (backend, collector, reader, pane) = try await connect(needing: .paneProgress)
        defer { backend.stop(); reader.cancel() }

        // A program that prints each line typed to it as an OSC sequence, and stays: a progress lasts
        // only while a program is behind it (one printed at the prompt is gone within 2 s).
        typeLine(#"sh -c 'echo printer-""ready; while IFS= read -r s; do printf "\033]%s\007" "$s"; done'"#, into: pane, of: backend)
        try await waitFor("the printer") { collector.output(of: pane).contains("printer-ready") }

        let steps: [(osc: String, progress: PaneProgress)] = [
            ("9;4;1;40", PaneProgress(state: .running, percent: 40)),
            ("9;4;2;55", PaneProgress(state: .error, percent: 55)),
            ("9;4;3", PaneProgress(state: .indeterminate)),
            ("9;4;4;70", PaneProgress(state: .paused, percent: 70)),
        ]
        for step in steps {
            typeLine(step.osc, into: pane, of: backend)
            try await waitFor("progress \(step.osc)") { Self.latestPane(pane, in: collector)?.progress == step.progress }
            XCTAssertEqual(Self.latestPane(pane, in: collector)?.progress, step.progress, step.osc)
            let state = try await backend.getState()
            XCTAssertEqual(state.pane(pane)?.progress, step.progress, "state.get has it too: \(step.osc)")
        }
        typeLine("9;4;0", into: pane, of: backend)
        try await waitFor("the clear") {
            guard let found = Self.latestPane(pane, in: collector) else { return false }
            return found.progress == nil
        }
        let cleared = try await backend.getState()
        XCTAssertNotNil(cleared.pane(pane))
        XCTAssertNil(cleared.pane(pane)?.progress)

        // Through all of it: no agent, in no event.
        for event in collector.all {
            switch event {
            case let .agent(id, info) where id == pane: XCTFail("progress sent an agent event: \(String(describing: info))")
            case let .pane(found, _) where found.id == pane: XCTAssertNil(found.agent, "progress made an agent")
            default: break
            }
        }
        XCTAssertNil(cleared.pane(pane)?.agent)
        // Ctrl-D ends the printer.
        backend.sendInput(pane, Data([0x04]))
    }
}

extension GitChangesDaemonTests {
    /// (5) The change token (feature `git.changes.token`, clothod 0.1.33): the pane's `changes.token` is
    /// the `git.changes` reply's, and it moves when a changed file is rewritten with every count left
    /// as it was.
    func testTheChangeTokenMovesWhenTheCountsStay() async throws {
        let (backend, collector, reader, created) = try await connect()
        defer { backend.stop(); reader.cancel() }
        try XCTSkipUnless(backend.locked({ backend.lastHello })?.features.contains(.gitChangesToken) == true,
                          "this clothod predates git.changes.token")
        let pane = created.pane
        let shown = { Self.latestPane(pane, in: collector)?.git?.changes }

        try await waitFor("the pane's changes", timeout: 20) { shown() != nil }
        let first = try await backend.gitChanges(pane, limit: nil)
        let token = try XCTUnwrap(first.token, "the reply carries a token")
        XCTAssertEqual(token.count, 16)
        // The pane's is the same (a summary run that ended meanwhile brings it within moments).
        try await waitFor("the pane's token to be the reply's") { shown()?.token == token }
        let before = try XCTUnwrap(shown())
        XCTAssertEqual(before.token, token, "the pane's token is the list's")
        XCTAssertEqual(before.uncommitted, PaneGit.Changes.Count(files: 4, added: 3, removed: 1))
        XCTAssertEqual(first.summary, before, "token included")

        // a.txt, already changed (+2 −1), rewritten: still +2 −1. Printing in the pane has the daemon
        // look again soon; an edit from elsewhere shows within 15 s either way.
        try write("a.txt", "one\nTWO\nthree\nfour\n")
        backend.sendInput(pane, Data("echo edited\n".utf8))
        try await waitFor("the token to move", timeout: 20) { shown().map { $0.token != token } == true }
        let after = try XCTUnwrap(shown())
        XCTAssertNotNil(after.token)
        XCTAssertNotEqual(after.token, token, "an edit that leaves the counts moves the token")
        XCTAssertEqual(after.counts, before.counts, "every count as it was")
        XCTAssertNotEqual(after, before, "so the two differ only by the token")

        // The list asked for now carries the new token, and the diff the new text.
        let second = try await backend.gitChanges(pane, limit: nil)
        XCTAssertNotEqual(second.token, token)
        try await waitFor("the pane's token to be the new reply's") { shown()?.token == second.token }
        XCTAssertEqual(second.uncommitted.total, first.uncommitted.total)
        XCTAssertEqual(second.uncommitted.added, first.uncommitted.added)
        XCTAssertEqual(second.uncommitted.removed, first.uncommitted.removed)
        let diff = try await backend.gitDiff(pane, path: "a.txt", group: .uncommitted, oldPath: nil, context: nil)
        XCTAssertTrue(diff.hunks.flatMap(\.lines).contains { $0.text == "TWO" })
    }
}
