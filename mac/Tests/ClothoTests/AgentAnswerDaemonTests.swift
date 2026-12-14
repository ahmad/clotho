import AppKit
import ClothoKit
import Darwin
import XCTest
@testable import Clotho

/// End to end against a real clothod (0.1.40's `agent.answer`): the app's answer view, drawn from the
/// live agent's policy, sends one `agent.answer` when an option is pressed, and the stand-in for
/// Antigravity receives that option's key and nothing else. With 0.1.41's `agent.answer.steps`, the app
/// itself answers a call of two questions (a single-select, then a multi-select) a step at a time, and
/// the stand-in's picker (`?quiz`, clothod's own) reports what agy would.
///
/// Each test has an ephemeral daemon of its own under `/tmp/cmac-answer-…`, with the mac role's safe
/// environment (`LocalDaemon.environment`: a fixed PATH and a shell that reads no startup files), so no
/// real `agy`, `claude` or `codex` can start. The stand-in is a `/bin/sh` file named `agy` beside the
/// runtime dir, started by its absolute path; it calls `clothod report --antigravity-hook` itself, so
/// nothing is installed into `~/.gemini`, `~/.claude` or `~/.codex`. Skipped without `CLOTHOD_BIN`, and
/// when that clothod's hello lacks `agent.answer` (or, for the steps, `agent.answer.steps`).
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

    /// The call of two questions the user's Antigravity asked (clothod's `pre_ask_user` fixture): a
    /// single-select of three options, then a multi-select of four.
    private static let quizID = "cd497527-e640-477f-904b-3d0e9842ba33"
    private static let quizText = "What editor theme do you prefer?"
    private static let quizQuestions: [[String: Any]] = [
        ["is_multi_select": false, "options": ["(Recommended) Dark mode", "Light mode", "Follow system"], "question": quizText],
        ["is_multi_select": true, "options": ["Rust", "Swift", "Go", "Python"], "question": "Which languages do you use most?"],
    ]

    /// What turns the stand-in picker's one-column stand-ins `^ _ < = ~ # +` into `↑ ↓ ← → · ✓ ─`, so a
    /// line is cut to the pane's width by its columns (clothod's `qsed`).
    private static let quizSed = "s/\\^/\u{2191}/g;s/_/\u{2193}/g;s/</\u{2190}/g;s/=/\u{2192}/g;s/~/\u{b7}/g;s/#/\u{2713}/g;s/+/\u{2500}/g"

    /// The stand-in's `quiz`, word for word clothod's `AGY_QUIZ` (`crates/clothod/tests/e2e.rs`): agy
    /// 1.5.27's question picker for a call of several questions, with its state. POSIX sh. It reads `$d`
    /// (the stand-in's dir) and `$qsed`. `?quiz [kitty] [paste] <spec...>`: one question per spec, `s<n>`
    /// (single-select) or `m<n>` (multi-select) with n options. A digit selects its line on a
    /// single-select page and toggles its box on a multi-select one, Enter submits, and every read is
    /// appended to `agy.keys`. The last question's answer ends it, with what agy would report in
    /// `agy.result` (`A1: 1`, `A2: 2, 3`).
    private static let agyQuiz = #"""
quiz_toggle() { eval "c=\$qc_${qi}_$1"; eval "qc_${qi}_$1=$((1 - c))"; }
quiz_checked() {
  v=; j=1
  while [ $j -le $n ]; do eval "c=\$qc_${qi}_$j"; [ $c = 1 ] && v="${v:+$v, }$j"; j=$((j + 1)); done
}
quiz_land() {
  hl=1; wi=0
  eval "k=\$qk_$qi a=\$qa_$qi"
  if [ $k = s ]; then case "$a" in [1-9]) hl=$a;; esac; fi
}
quiz_advance() { if [ $qi -ge $qN ]; then qend=done; else qi=$((qi + 1)); quiz_land; fi; }
quiz_esc() {
  if [ $wi = 1 ]; then wi=0; return; fi
  eval "qa_$qi='User Skipped'"; quiz_advance
}
quiz_next() {
  [ $wi = 0 ] && [ $qi -lt $qN ] || return 0
  eval "a=\$qa_$qi"; [ -n "$a" ] || eval "qa_$qi='User Skipped'"
  qi=$((qi + 1)); quiz_land
}
quiz_back() { [ $wi = 0 ] && [ $qi -gt 1 ] || return 0; qi=$((qi - 1)); quiz_land; }
quiz_move() {
  [ $wi = 0 ] || return 0
  eval "n=\$qn_$qi"; hl=$((hl + $1))
  [ $hl -lt 1 ] && hl=1; [ $hl -gt $((n + 1)) ] && hl=$((n + 1)); return 0
}
quiz_type() { printf "\\$(printf %03o 0x$1)" >> "$d/agy.wtext"; }
quiz_enter() {
  eval "k=\$qk_$qi n=\$qn_$qi"
  if [ $wi = 1 ]; then
    t=$(cat "$d/agy.wtext"); [ -n "$t" ] || return 0
    v=; [ $k = m ] && quiz_checked
    v="${v:+$v, }text $t"; eval "qa_$qi=\$v"; quiz_advance
  elif [ $hl -gt $n ]; then wi=1; : > "$d/agy.wtext"
  elif [ $k = m ]; then quiz_checked; eval "qa_$qi=\$v"; quiz_advance
  else eval "qa_$qi=$hl"; quiz_advance
  fi
}
quiz_key() {
  if [ $wi = 1 ]; then quiz_type $1; return; fi
  eval "k=\$qk_$qi n=\$qn_$qi"
  case "$1" in
    3[1-9]) dg=${1#3}
      if [ $dg -le $n ]; then
        if [ $k = m ]; then quiz_toggle $dg; hl=$dg; else eval "qa_$qi=$dg"; quiz_advance; fi
      elif [ $dg -eq $((n + 1)) ]; then hl=$dg; wi=1; : > "$d/agy.wtext"
      fi;;
    20) if [ $k = m ] && [ $hl -le $n ]; then quiz_toggle $hl; fi;;
  esac
}
quiz_bytes() {
  while [ $# -gt 0 ] && [ -z "$qend" ]; do
    case "$1" in
      18) qend=keys;;
      1b)
        if [ "${2-}" = 5b ]; then
          case "${3-} ${4-} ${5-} ${6-}" in
            "32 37 75 "*) shift 5; quiz_esc;;
            "41 "*) shift 3; quiz_move -1;;
            "42 "*) shift 3; quiz_move 1;;
            "43 "*) shift 3; quiz_next;;
            "44 "*) shift 3; quiz_back;;
            "32 30 30 7e") shift 6
              while [ $# -gt 0 ]; do
                if [ "$1 ${2-} ${3-} ${4-} ${5-} ${6-}" = "1b 5b 32 30 31 7e" ]; then shift 6; break; fi
                [ $wi = 1 ] && quiz_type $1
                shift
              done;;
            *) shift 2;;
          esac
        else shift; quiz_esc
        fi;;
      0d) shift; quiz_enter;;
      *) qb=$1; shift; quiz_key $qb;;
    esac
  done
}
quiz_draw() {
  set -- $(stty size 2>/dev/null); cols=${2:-${COLUMNS:-80}}
  eval "k=\$qk_$qi n=\$qn_$qi a=\$qa_$qi"
  last=; [ $qN -gt 1 ] && [ $qi = $qN ] && last=' All'
  {
    j=1; while [ $j -le $qN ]; do echo "? Q$j"; j=$((j + 1)); done
    printf '\nQuestion\n++++++++\n\n'
    echo "Question $qi/$qN: Q$qi"; echo
    j=1
    while [ $j -le $n ]; do
      m=' '; [ $j = $hl ] && m='>'
      b=
      if [ $k = m ]; then eval "c=\$qc_${qi}_$j"; b='[ ] '; [ $c = 1 ] && b='[x] '
      elif [ "$a" = $j ]; then b='# '
      fi
      echo "$m $j. ${b}Option $j"
      j=$((j + 1))
    done
    m=' '; [ $hl -gt $n ] && m='>'
    echo "$m $((n + 1)). Write-in..."; echo
    if [ $wi = 1 ]; then
      echo "  Your answer: $(cat "$d/agy.wtext")"; printf '\n\n\n\n'
      f="  enter Submit$last ~ esc Back"
    else
      f='  ^/_ Navigate'
      [ $qi -gt 1 ] && f="$f ~ < Back"
      [ $qi -lt $qN ] && f="$f ~ = Next"
      e=Select; [ -n "$last" ] && e="Submit$last"
      if [ $k = m ]; then f="$f ~ space Toggle"; e="Submit$last"; fi
      [ $hl -gt $n ] && e=Write-in
      f="$f ~ enter $e ~ esc Skip"
    fi
    echo "$f" | cut -c1-$cols
    echo 'esc to cancel                                    Gemini 3.1 Pro ~ low' | cut -c1-$cols
  } | sed "$qsed" > "$d/agy.screen"
  printf '\033[2J\033[H'; cat "$d/agy.screen"
}
quiz() {
  was=$(stty -g); stty raw -echo opost onlcr
  qN=0; qi=1; qend=; qslow=
  for f; do
    case "$f" in
      slow) qslow=0.4;;
      kitty) printf '\033[>5u';;
      paste) printf '\033[?2004h';;
      [sm][1-9]) qN=$((qN + 1)); eval "qk_$qN=${f%?} qn_$qN=${f#?} qa_$qN="
        j=1; while [ $j -le 9 ]; do eval "qc_${qN}_$j=0"; j=$((j + 1)); done;;
    esac
  done
  : > "$d/agy.wtext"; quiz_land; quiz_draw
  while [ -z "$qend" ]; do
    dd bs=4096 count=1 2>/dev/null > "$d/agy.chunk"
    [ -s "$d/agy.chunk" ] || break
    cat "$d/agy.chunk" >> "$d/agy.keys"
    echo $(wc -c < "$d/agy.chunk") >> "$d/agy.reads"
    quiz_bytes $(od -An -tx1 -v "$d/agy.chunk")
    [ -z "$qslow" ] || sleep $qslow
    [ -n "$qend" ] || quiz_draw
  done
  stty "$was"; printf '\033[<u\033[?2004l\033[2J\033[H'
  if [ "$qend" = done ]; then
    j=1; while [ $j -le $qN ]; do eval "a=\$qa_$j"; echo "A$j: $a"; j=$((j + 1)); done > "$d/agy.result"
    echo agy-quiz-done
  else echo agy-keys-done-quiz
  fi
}
"""#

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
        let start = startDaemon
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

    /// `clothod start` for the test's daemon. Not on the main actor: the same environment `run` builds.
    private var startDaemon: @Sendable () throws -> Void {
        { [clothod = clothod!, dir = runtimeDir!] in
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
    }

    /// The app itself on the test's own ephemeral daemon, as `AgentAnswerViewTests.app(features:)` has it
    /// on the fake: an `AppDelegate` whose local machine is a `ClothodBackend`, its store started, and one
    /// Pane running `/bin/sh`. Skips when this clothod has no `agent.answer.steps`.
    private func connectApp() async throws -> (app: AppDelegate, session: MachineConnection, backend: ClothodBackend, pane: PaneID) {
        let backend = ClothodBackend(configuration: .init(socketPath: ClothodBackend.defaultSocketPath(runtimeDir: runtimeDir),
                                                          clientName: "clotho-mac-answer-tests", startDaemon: startDaemon))
        let app = AppDelegate()
        let session = MachineConnection(machine: .local, backend: backend)
        app.connections[AppDelegate.localKey] = session
        do {
            try await session.store.start()
            try await waitFor("hello") { session.store.hello != nil }
            guard session.store.hello?.features.contains(.agentAnswerSteps) == true else {
                throw XCTSkip("this clothod (\(session.store.hello?.version ?? "?")) has no agent.answer.steps: build one from main")
            }
            XCTAssertTrue(app.canAnswerQuestions(on: AppDelegate.localKey))
            XCTAssertTrue(app.canAnswerSteps(on: AppDelegate.localKey))
            let created = try await backend.createWorkspace(name: "steps", spawn: SpawnOptions(command: ["/bin/sh"], cwd: "/tmp"))
            try await waitFor("the pane") { session.store.state.pane(created.pane) != nil }
            return (app, session, backend, created.pane)
        } catch {
            session.store.stop()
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
            . '\(dir)/quiz.sh'
            echo agy-ready
            : > '\(dir)/agy.ready'
            while IFS= read -r s; do case "$s" in '!'*) /bin/sh '\(dir)'/"${s#!}";; '?quiz '*) quiz ${s#?quiz};; '?'*) pick ${s#?};; *) printf '\\033]%s\\007' "$s";; esac; done
            echo agy-ended

            """)
        // The picker of a call of several questions, as clothod's own tests have it (`AGY_QUIZ`).
        let quiz = "d='\(dir)'\nqsed='\(Self.quizSed)'\n" + Self.agyQuiz
        try Data(quiz.utf8).write(to: URL(fileURLWithPath: "\(dir)/quiz.sh"))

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

        // `!user`: the call of two questions, in the shape the user's Antigravity sent it.
        let user: [String: Any] = [
            "hookEventName": "PreToolUse", "conversationId": "6bea6ba9-8514-4f20-b274-667ca3d9b916", "lastUserInput": "set up my editor",
            "toolCall": ["id": Self.quizID, "name": "ask_question", "args": ["questions": Self.quizQuestions]] as [String: Any],
        ]
        try JSONSerialization.data(withJSONObject: user).write(to: URL(fileURLWithPath: "\(dir)/user.json"))
        try writeScript("\(dir)/user", """
            #!/bin/sh
            CLOTHOD_RUNTIME_DIR='\(runtimeDir!)' '\(clothod!)' report --antigravity-hook --runtime-dir '\(runtimeDir!)' < '\(dir)/user.json'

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
        let question = try XCTUnwrap(agent.question)
        XCTAssertEqual(question.id, Self.askID)
        XCTAssertEqual(question.answer, ["option", "text", "skip"])
        XCTAssertEqual(question.options, 3)
        if collector.hello?.features.contains(.agentAnswerSteps) == true {
            // 0.1.41: one question, always its own step 1.
            XCTAssertEqual(question.count, 1)
            XCTAssertEqual(question.step?.index, 1)
            XCTAssertEqual(question.step?.multi, false)
            XCTAssertEqual(question.step?.options, 3)
        } else {
            XCTAssertNil(question.count)
            XCTAssertNil(question.step)
        }
        XCTAssertEqual(agent.questions?.first?.options.map(\.label), Self.askLabels)
        return agent
    }

    /// The answer view for `agent`, in the test's window, sending through the real backend as 1.0.31's
    /// app does (no `index`): one `agent.answer` per press, its end kept in `tracker`.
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
        view.onAnswer = { target, answer in
            let question = target.questionID
            XCTAssertNil(target.index, "the legacy policy has no step")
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
        // answers not_showing and types nothing; should the screen not have caught up with the typed
        // input yet (0.1.41) it answers busy. The user presses again, which is a new press.)
        for attempt in 1...20 {
            view.optionButtons[1].performClick(nil)
            XCTAssertEqual(presses.sent.count, attempt, "one press, one agent.answer")
            let expected = attempt
            try await waitFor("the answer's end") { presses.finished == expected }
            guard let failure = presses.tracker.failure else { break }
            guard failure == .notShowing || failure == .busy else { return XCTFail("agent.answer was refused: \(failure)") }
            XCTAssertTrue(pickerKeys().isEmpty, "a refusal types nothing")
            try await Task.sleep(nanoseconds: failure == .busy ? 600_000_000 : 150_000_000)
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
        // A daemon of 0.1.41 answers busy while the screen hasn't caught up with what was typed into the
        // Pane (for at most 2 s): the user presses again until it says what it sees.
        var pressed = 0
        repeat {
            if pressed > 0 { try await Task.sleep(nanoseconds: 600_000_000) }
            view.optionButtons[0].performClick(nil)
            pressed += 1
            XCTAssertEqual(presses.sent.count, pressed, "one press, one send")
            let expected = pressed
            try await waitFor("the refusal") { presses.finished == expected }
        } while presses.tracker.failure == .busy && pressed < 8
        XCTAssertEqual(presses.sent.first?.question, Self.askID)
        XCTAssertEqual(presses.sent.first?.answer, .option(1))
        XCTAssertEqual(presses.tracker.failure, .notShowing)

        // The words show where the user pressed, with the way to the Pane; nothing was typed.
        view.configure(policy: policy, enabled: true, sending: false, failure: presses.tracker.failure, style: .card,
                       agentName: agent.shortKindName)
        XCTAssertEqual(view.failureLabel?.stringValue,
                       "The question isn't on the Pane's screen right now. Try again once it is, or answer it in the terminal.")
        XCTAssertEqual(view.openPaneButton?.title, "Open Pane")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(presses.sent.count, pressed, "never retried on its own")
        XCTAssertTrue(pickerKeys().isEmpty, "nothing reached the stand-in")
        XCTAssertEqual(collector.agent(pane)?.question?.id, Self.askID, "a refusal marks nothing: the question is still offered")

        // The daemon would take an answer once the picker is back, so every way stays to press: a
        // second press by the user is a second `agent.answer`, and the daemon decides again.
        XCTAssertTrue(view.optionButtons.allSatisfy(\.isEnabled), "the question can still be answered")
        XCTAssertEqual(view.writeInField?.isEnabled, true)
        XCTAssertEqual(view.skipButton?.isEnabled, true)
        view.optionButtons[0].performClick(nil)
        XCTAssertEqual(presses.sent.count, pressed + 1, "one press, one send")
        try await waitFor("the second refusal") { presses.finished == pressed + 1 }
        XCTAssertEqual(presses.tracker.failure, .notShowing)
        XCTAssertTrue(pickerKeys().isEmpty, "still nothing reached the stand-in")

        backend.sendInput(pane, Data([0x04]))
    }

    /// The app answers the user's call of two questions a step at a time, as a user would: from the
    /// shared answer view drawn from `app.agentAnswers.policy`, sent through `app.answerQuestion`.
    /// Question 1 of 2 (single-select): option 1, once its settle has passed. Nothing to press until the
    /// daemon's event brings step 2. Question 2 of 2 (multi-select): options 2 and 3 ticked, then Submit
    /// All Answers. Antigravity gets "1", then "23" and Enter, and reports both answers.
    func testTheAppAnswersTwoQuestionsAStepAtATime() async throws {
        let (app, session, backend, pane) = try await connectApp()
        defer { session.store.stop() }
        let local = AppDelegate.localKey
        let key = PaneKey(machine: local, pane: pane)
        let store = session.store
        func agent() -> AgentInfo? { store.state.pane(pane)?.agent }
        func policy() -> AgentAnswerPolicy? {
            guard let agent = agent() else { return nil }
            return app.agentAnswers.policy(for: agent, machine: local, pane: pane, canAnswer: app.canAnswerQuestions(on: local),
                                           steps: app.canAnswerSteps(on: local))
        }
        func typeLine(_ line: String) { backend.sendInput(pane, Data((line + "\n").utf8)) }

        // The stand-in asks: its hook reports the two questions, then its `blocked`, then its picker.
        let agy = try makeStandIn()
        typeLine(agy)
        try await waitFor("the stand-in to be ready") { FileManager.default.fileExists(atPath: self.standInDir + "/agy.ready") }
        typeLine("!user")
        try await waitFor("the questions, from the hook") { agent()?.questions?.count == 2 }
        typeLine("7501;state=blocked:kind=question:app=antigravity:msg=" + Data(Self.quizText.utf8).base64EncodedString())
        try await waitFor("waiting, with the question") { agent()?.state == .waiting && agent()?.question?.id == Self.quizID }
        XCTAssertEqual(agent()?.question?.count, 2)
        XCTAssertEqual(agent()?.question?.answer, [], "0.1.40's key stays empty for a call of several questions")
        typeLine("?quiz s3 m4 kitty paste")
        try await waitFor("question 1, offered") { policy()?.target?.index == 1 && policy()?.canAnswer == true }

        // The answer view, as every surface hosts it: off until the step has been shown for the settle.
        let view = AgentAnswerView(frame: NSRect(x: 0, y: 0, width: 340, height: 360))
        window.contentView?.subviews.forEach { $0.removeFromSuperview() }
        window.contentView?.addSubview(view)
        var settle = DecisionGuard()
        view.onAnswer = { target, answer in app.answerQuestion(machine: local, pane: pane, target: target, answer) }
        @discardableResult
        func draw() throws -> AgentAnswerPolicy {
            let shown = try XCTUnwrap(policy())
            settle.show(requestID: TriagePopoverController.answerGuardID(shown), now: Date(), settleDelay: AskBar.settleDelay)
            let ready = TriagePopoverController.answerGuardID(shown).map { settle.canDecide(requestID: $0) } ?? false
            view.configure(policy: shown, enabled: ready, sending: app.agentAnswers.isSending(for: key),
                           failure: app.agentAnswers.failure(for: key), style: .card, agentName: agent()?.shortKindName ?? "")
            view.layoutSubtreeIfNeeded()
            return shown
        }
        var pressable: [NSControl] {
            let others: [NSControl?] = [view.writeInField, view.sendButton, view.skipButton, view.submitButton]
            return (view.optionButtons + others.compactMap { $0 }).filter(\.isEnabled)
        }
        /// Presses until the daemon takes it: a press while the screen catches up with typed input (busy,
        /// after the app's own retry) or before the page is proven (not_showing) is pressed again, as a
        /// user would. Each press is one send.
        func press(_ what: String, _ pressing: () -> Void) async throws {
            for _ in 1...8 {
                let before = pickerKeys()
                pressing()
                XCTAssertTrue(app.agentAnswers.isSending(for: key), "\(what): on its way from the press on")
                try await waitFor("\(what) to go") { !app.agentAnswers.isSending(for: key) }
                guard let failure = app.agentAnswers.failure(for: key) else { return }
                guard failure == .busy || failure == .notShowing else { throw Failure("\(what) was refused: \(failure)") }
                XCTAssertEqual(pickerKeys(), before, "a refusal types nothing")
                try await Task.sleep(nanoseconds: 600_000_000)
                try draw()
            }
            throw Failure("\(what) never went")
        }

        // Question 1 of 2: nothing to press inside its settle.
        var shown = try draw()
        XCTAssertEqual(shown.positionText, "Question 1 of 2")
        XCTAssertEqual(shown.prompt, Self.quizText)
        XCTAssertEqual(shown.options.map(\.label), ["(Recommended) Dark mode", "Light mode", "Follow system"])
        XCTAssertEqual(view.accessibilityLabel(), "Antigravity asks, Question 1 of 2: \(Self.quizText)")
        XCTAssertEqual(view.optionButtons.count, 3)
        XCTAssertNil(view.submitButton, "single-select: one button per option")
        XCTAssertTrue(pressable.isEmpty, "inside the settle nothing can be pressed")
        view.optionButtons[0].performClick(nil)
        XCTAssertFalse(app.agentAnswers.isSending(for: key), "a press inside the settle sends nothing")
        try await waitFor("the settle") { settle.canDecide(requestID: TriagePopoverController.answerGuardID(shown) ?? "", at: Date()) }
        try draw()
        XCTAssertFalse(pressable.isEmpty)
        try await press("option 1") { view.optionButtons[0].performClick(nil) }

        // Sent: nothing is pressable until the daemon's event brings step 2.
        let deadline = Date().addingTimeInterval(15)
        while policy()?.target?.index != 2 {
            try draw()
            XCTAssertTrue(pressable.isEmpty, "between the steps nothing can be pressed")
            if Date() > deadline { throw Failure("timed out waiting for question 2") }
            try await Task.sleep(nanoseconds: 30_000_000)
        }

        // Question 2 of 2: a settle of its own, then boxes to tick and Submit All Answers.
        shown = try draw()
        XCTAssertEqual(shown.positionText, "Question 2 of 2")
        XCTAssertEqual(shown.prompt, "Which languages do you use most?")
        XCTAssertTrue(shown.isMultiSelect)
        XCTAssertTrue(pressable.isEmpty, "the settle starts over on the new step")
        XCTAssertEqual(view.optionButtons.map(\.isCheckable), [true, true, true, true])
        XCTAssertEqual(view.submitButton?.title, "Submit All Answers")
        XCTAssertNotNil(view.submitsAllLabel)
        XCTAssertNil(view.writeInField, "no Write-in on a multi-select step")
        try await waitFor("question 2's settle") { settle.canDecide(requestID: TriagePopoverController.answerGuardID(shown) ?? "", at: Date()) }
        try draw()
        XCTAssertEqual(view.submitButton?.isEnabled, false, "nothing ticked yet")
        view.optionButtons[1].performClick(nil)
        view.optionButtons[2].performClick(nil)
        XCTAssertEqual(view.ticked, [2, 3])
        XCTAssertFalse(app.agentAnswers.isSending(for: key), "a tick sends nothing")
        XCTAssertEqual(view.submitButton?.isEnabled, true)
        try await press("Submit All Answers") { view.submitButton?.performClick(nil) }

        // What agy got, and what it reports.
        let result = standInDir + "/agy.result"
        try await waitFor("the picker's result") { FileManager.default.fileExists(atPath: result) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(try String(contentsOfFile: result, encoding: .utf8).trimmingCharacters(in: .newlines), "A1: 1\nA2: 2, 3")
        XCTAssertEqual(String(decoding: pickerKeys(), as: UTF8.self), "1" + "23\r", "a digit for question 1, then the boxes and Enter")
        backend.sendInput(pane, Data([0x04]))
    }
}
