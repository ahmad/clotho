@testable import ClothoKit
import XCTest

/// Runs against a real clothod in a private runtime directory. Skipped when the binary isn't built
/// (CLOTHOD_BIN, or ../clothod/target/debug/clothod next to this package).
final class ClothodBackendTests: XCTestCase {
    var clothod: String!
    var runtimeDir: String!
    /// More environment for the daemon a test starts (a fake `CLOTHOD_SUMMARIZER`).
    /// `CLOTHOD_TEST_SETTLE_MS` is the settle window before a done turn raises attention (30 s for
    /// real, clothod 0.1.31): 300 ms here unless a test sets its own before it starts the daemon.
    var daemonEnvironment: [String: String] = [:]

    override func setUpWithError() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        clothod = ProcessInfo.processInfo.environment["CLOTHOD_BIN"]
            ?? package.deletingLastPathComponent().appendingPathComponent("clothod/target/debug/clothod").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: clothod), "clothod isn't built")
        // Short, so the socket path fits in sun_path.
        // One daemon per test: a shared directory let one test's shutdown race the next test's start.
        // CLOTHOKIT_RUNTIME_PREFIX lets a role run them in its own dirs (the mac agent's /tmp/cmac-).
        let prefix = ProcessInfo.processInfo.environment["CLOTHOKIT_RUNTIME_PREFIX"] ?? "/tmp/ckt-"
        runtimeDir = "\(prefix)\(getpid())-\(UUID().uuidString.prefix(6))"
        if daemonEnvironment["CLOTHOD_TEST_SETTLE_MS"] == nil { daemonEnvironment["CLOTHOD_TEST_SETTLE_MS"] = "300" }
        if daemonEnvironment["CLOTHOD_TEST_MIN_TURN_MS"] == nil { daemonEnvironment["CLOTHOD_TEST_MIN_TURN_MS"] = "0" }
    }

    override func tearDown() {
        if let clothod, let runtimeDir {
            TestClothod.shutdown(clothod, runtimeDir: runtimeDir)
            try? FileManager.default.removeItem(atPath: runtimeDir)
        }
    }

    /// The CLI: clothod itself through TestClothod (its runtime dir named explicitly, and bounded).
    @discardableResult
    func run(_ executable: String, _ args: [String]) throws -> String {
        if executable == clothod {
            // A private runtime dir needs an ephemeral instance; it also cleans itself up if a test dies.
            // Its own config too, so settings.set never writes the user's.
            return try TestClothod.run(executable, args, runtimeDir: runtimeDir,
                                       environment: daemonEnvironment.merging(["CLOTHOD_EPHEMERAL": "60", "CLOTHOD_CONFIG": runtimeDir + "/config.toml"]) { $1 })
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        // A private runtime dir needs an ephemeral instance; it also cleans itself up if a test dies.
        // Its own config too, so settings.set never writes the user's.
        process.environment = ProcessInfo.processInfo.environment.merging([
            "CLOTHOD_RUNTIME_DIR": runtimeDir, "CLOTHOD_EPHEMERAL": "60", "CLOTHOD_CONFIG": runtimeDir + "/config.toml",
        ]) { $1 }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        try process.run()
        process.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    func makeBackend() -> ClothodBackend {
        let clothod = clothod!, dir = runtimeDir!
        return ClothodBackend(configuration: .init(
            socketPath: ClothodBackend.defaultSocketPath(runtimeDir: dir), clientName: "clothokit-tests",
            startDaemon: { [self] in
                _ = try self.run(clothod, ["start"])
                _ = dir
            }))
    }

    func testRoundTripAndReconnect() async throws {
        let backend = makeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }

        // Starts the daemon on demand.
        try await backend.start()
        let hellos = { collector.all.compactMap { e -> Hello? in if case .connected(let h) = e { return h }; return nil } }
        try await waitFor("hello") { !hellos().isEmpty }
        let hello = try XCTUnwrap(hellos().first)
        XCTAssertEqual(hello.protocol, 1)

        let created = try await backend.createWorkspace(name: "kit", spawn: SpawnOptions(command: ["/bin/sh"], cwd: "/tmp"))
        let first = try await backend.subscribe(created.pane, haveSeq: nil, scrollback: 100, viewport: Size(cols: 90, rows: 20))
        XCTAssertEqual(first.mode, .snapshot)
        XCTAssertEqual(first.cols, 90)
        try await waitFor("state with the workspace") { collector.lastState?.workspaces.contains { $0.id == created.workspace } == true }

        backend.sendInput(created.pane, Data("echo one-''-clotho\n".utf8))
        try await waitFor("first output") { collector.output(of: created.pane).contains("one--clotho") }

        // Kill the logic process; the holder keeps the shell, and the backend reconnects by itself.
        let pid = try XCTUnwrap(hello.pid)
        kill(pid, SIGKILL)
        try await waitFor("reconnect", timeout: 15) { hellos().count >= 2 }
        XCTAssertEqual(hellos().last?.instance, hello.instance, "the holder survived, so the instance is the same")
        XCTAssertNotEqual(hellos().last?.pid, hello.pid)
        // The pane was resubscribed from where it left off.
        try await waitFor("resubscribe") {
            collector.all.filter { if case .subscribed(let p, _) = $0 { return p == created.pane }; return false }.count >= 2
        }
        backend.sendInput(created.pane, Data("echo two-''-clotho\n".utf8))
        try await waitFor("output after reconnect") { collector.output(of: created.pane).contains("two--clotho") }
        let state = try await backend.getState()
        XCTAssertNotNil(state.pane(created.pane))
    }

    /// pane.keys: detected after hello, then text and a named key typed into a shell.
    func testSendKeys() async throws {
        let backend = makeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        let hello = { collector.all.compactMap { e -> Hello? in if case .connected(let h) = e { return h }; return nil }.first }
        try await waitFor("hello") { hello() != nil }
        try XCTSkipUnless(hello()?.features.contains(.paneKeys) == true, "this clothod predates pane.keys")
        let created = try await backend.createWorkspace(name: "keys", spawn: SpawnOptions(command: ["/bin/sh"]))
        _ = try await backend.subscribe(created.pane, haveSeq: nil, scrollback: 100, viewport: Size(cols: 80, rows: 20))
        try await backend.sendKeys(created.pane, text: "echo typed-''-by-keys", keys: ["enter"])
        try await waitFor("keys output") { collector.output(of: created.pane).contains("typed--by-keys") }
    }

    /// pane.clipboard: an OSC 52 copy in a subscribed pane arrives as a clipboard event.
    func testClipboardEvent() async throws {
        let backend = makeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        let hello = { collector.all.compactMap { e -> Hello? in if case .connected(let h) = e { return h }; return nil }.first }
        try await waitFor("hello") { hello() != nil }
        try XCTSkipUnless(hello()?.features.contains(.paneClipboard) == true, "this clothod predates pane.clipboard")
        let created = try await backend.createWorkspace(name: "clip", spawn: SpawnOptions(command: ["/bin/sh"]))
        _ = try await backend.subscribe(created.pane, haveSeq: nil, scrollback: 100, viewport: Size(cols: 80, rows: 20))
        // "hello clip"; a read (?) must produce nothing.
        backend.sendInput(created.pane, Data("printf '\\033]52;c;?\\007\\033]52;c;aGVsbG8gY2xpcA==\\007'\n".utf8))
        let clips = { collector.all.compactMap { e -> String? in
            if case let .clipboard(p, text, false) = e, p == created.pane { return text }
            return nil
        } }
        try await waitFor("clipboard event") { !clips().isEmpty }
        XCTAssertEqual(clips(), ["hello clip"])
    }

    /// settings.get / settings.set against the test daemon's own config file, and the settings event.
    func testSettings() async throws {
        let backend = makeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        let hello = { collector.all.compactMap { e -> Hello? in if case .connected(let h) = e { return h }; return nil }.first }
        try await waitFor("hello") { hello() != nil }
        try XCTSkipUnless(hello()?.features.contains(.settings) == true, "this clothod predates settings")
        let before = try await backend.getSettings()
        // Never write anything but this test's config.
        XCTAssertEqual(before.config, runtimeDir + "/config.toml")
        guard before.config == runtimeDir + "/config.toml" else { return }
        let limits = before.limits.scrollbackLines
        XCTAssertLessThanOrEqual(limits.min, limits.default)
        XCTAssertLessThanOrEqual(limits.default, limits.max)

        let created = try await backend.createWorkspace(name: "settings", spawn: SpawnOptions(command: ["/bin/sh"]))
        let target = limits.default == 1000 ? 1200 : 1000
        let after = try await backend.setSettings(.init(scrollbackLines: target))
        XCTAssertEqual(after.scrollbackLines, target)
        XCTAssertEqual(after.appliedPanes, [created.pane])
        try await waitFor("settings event") {
            collector.all.contains { if case .settings(let s) = $0 { return s.scrollbackLines == target }; return false }
        }
        let config = try String(contentsOfFile: runtimeDir + "/config.toml", encoding: .utf8)
        XCTAssertTrue(config.contains("\(target)"), config)

        // Out of range: refused, nothing changes.
        do {
            _ = try await backend.setSettings(.init(scrollbackLines: limits.max + 1))
            XCTFail("an out-of-range value was accepted")
        } catch let error as BackendError {
            XCTAssertEqual(error.code, "bad_request")
        }
        let again = try await backend.getSettings()
        XCTAssertEqual(again.scrollbackLines, target)
    }

    /// Fewer, clearer alerts (clothod 0.1.31, feature `alerts`): `client.active`, the rewrite's health in
    /// `settings.get`, `settings.set` and the `settings` event, and a done turn that settles before it rises.
    func testAlerts() async throws {
        let backend = makeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        try XCTSkipUnless(backend.lastHello?.features.contains(.alerts) == true, "this clothod predates alerts")

        // Accepted from any client; only a Mac app's counts as the user being there.
        try await backend.clientActive()

        // An ephemeral daemon runs no `claude` (only a CLOTHOD_SUMMARIZER, and this test names none).
        let before = try await backend.getSettings()
        XCTAssertEqual(before.config, runtimeDir + "/config.toml")
        guard before.config == runtimeDir + "/config.toml" else { return }
        XCTAssertEqual(before.notificationRewrite, true)
        XCTAssertEqual(before.notificationRewriteHealth, RewriteHealth(state: .unavailable))

        // The result of a set carries it too, and `off` is checked before `unavailable`.
        let target = before.limits.scrollbackLines.default == 1000 ? 1200 : 1000
        let lines = try await backend.setSettings(.init(scrollbackLines: target))
        XCTAssertEqual(lines.notificationRewriteHealth?.state, .unavailable)
        let off = try await backend.setSettings(.init(notificationRewrite: false))
        XCTAssertEqual(off.notificationRewriteHealth, RewriteHealth(state: .off))
        try await waitFor("the settings event with the health") {
            collector.all.contains { if case .settings(let s) = $0 { return s.notificationRewriteHealth?.state == .off }; return false }
        }
        let again = try await backend.getSettings()
        XCTAssertEqual(again.notificationRewriteHealth?.state, .off)

        // A done turn settles first (300 ms here), with no attention, then rises with `needs_user` decided.
        let created = try await backend.createWorkspace(name: "alerts", spawn: SpawnOptions(command: ["/bin/sh"], cwd: "/tmp"))
        func agents() -> [AgentInfo] {
            collector.all.compactMap { event -> AgentInfo? in
                switch event {
                case let .agent(p, info) where p == created.pane: return info
                case let .pane(pane, _) where pane.id == created.pane: return pane.agent
                default: return nil
                }
            }
        }
        _ = try await backend.request("agent.report", ["pane": created.pane, "state": "running", "kind": "claude", "prompt": "run the tests"])
        _ = try await backend.request("agent.report", ["pane": created.pane, "state": "done", "kind": "claude", "message": "All tests pass."])
        try await waitFor("the settling done") { agents().contains { $0.state == .done && $0.isSettling } }
        let settling = try XCTUnwrap(agents().first { $0.state == .done && $0.isSettling })
        XCTAssertFalse(settling.needsAttention, "no badge or notification while it settles")
        XCTAssertNotEqual(settling.attention, true)
        try await waitFor("the rise") { agents().contains { $0.state == .done && $0.needsAttention } }
        let rise = try XCTUnwrap(agents().first { $0.state == .done && $0.needsAttention })
        XCTAssertFalse(rise.isSettling)
        XCTAssertEqual(rise.needsUser, false, "a plain finished turn")
        XCTAssertFalse(rise.playsSound)
        XCTAssertTrue(AgentNotice(info: rise, machine: "m").title.hasPrefix("Claude is done"), AgentNotice(info: rise, machine: "m").title)
    }

    /// Live-daemon check for `clothod 0.1.34` features (`presence`, `alerts.v2`, `hooks`): presence,
    /// notify policy, push decision log, hooks status, and `agent.resolved` wire compatibility.
    func testProtocolV2LiveDaemonRPCsAndEvents() async throws {
        let backend = makeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        try await waitFor("hello") { backend.lastHello != nil }
        let features = backend.lastHello?.features ?? []
        try XCTSkipUnless(features.contains(.presence) && features.contains(.alertsV2) && features.contains(.hooks),
                          "this clothod predates 0.1.34 v2 features")

        let created = try await backend.createWorkspace(name: "v2", spawn: SpawnOptions(command: ["/bin/sh"], cwd: "/tmp"))
        try await backend.sendPresence(state: .focused, focusedPanes: [created.pane], deviceID: "kit-test-device")
        try await backend.sendPresence(state: .away, focusedPanes: [], deviceID: "kit-test-device")

        let setPolicy = try await backend.setNotifyPolicy(scope: .pane, id: created.pane, mode: .some(.actionOnly),
                                                          watchOnce: true, snoozeUntil: .some(nil))
        XCTAssertEqual(setPolicy.scope, .pane)
        XCTAssertEqual(setPolicy.id, created.pane)
        XCTAssertEqual(setPolicy.notifyMode, .actionOnly)
        XCTAssertTrue(setPolicy.watchOnce)

        let clearedPolicy = try await backend.setNotifyPolicy(scope: .pane, id: created.pane, mode: .some(nil),
                                                              watchOnce: false, snoozeUntil: .some(nil))
        XCTAssertNil(clearedPolicy.notifyMode)
        XCTAssertFalse(clearedPolicy.watchOnce)

        let log = try await backend.pushLog(limit: 20)
        XCTAssertGreaterThan(log.max, 0)

        let hooks = try await backend.hooksStatus()
        XCTAssertEqual(hooks.map(\.agent), AgentKind.hookable, "clothod 0.1.38's list, in its order")

        // Raise attention and ack -> verifies `agent.resolved` event arrives on the wire.
        _ = try await backend.request("agent.report", ["pane": created.pane, "state": "waiting", "kind": "claude", "message": "Need input"])
        try await waitFor("waiting attention") {
            collector.all.contains { event in
                if case .agent(created.pane, let info) = event { return info?.needsAttention == true }
                return false
            }
        }
        try await backend.ackAgent(created.pane)
        try await waitFor("agent.resolved") {
            collector.all.contains { event in
                if case .agentResolved(created.pane, _) = event { return true }
                return false
            }
        }
    }

    /// Antigravity's hook against a real clothod (0.1.38), in a home of the test's own: the status names
    /// its file, install writes it and uninstall takes it away. Nothing of the user's is read or written.
    func testAntigravityHookInstallsAndUninstalls() async throws {
        let home = runtimeDir + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        daemonEnvironment["HOME"] = home
        daemonEnvironment["CLOTHOD_HOOKS_HOME"] = home
        let backend = makeBackend()
        defer { backend.stop() }
        try await backend.start()

        let before = try await backend.hooksStatus()
        guard let antigravity = before.first(where: { $0.agent == "antigravity" }) else {
            throw XCTSkip("this clothod predates the antigravity hook (0.1.38)")
        }
        XCTAssertEqual(before.map(\.agent), ["claude", "codex", "antigravity", "copilot"])
        let file = antigravity.file
        XCTAssertTrue(file.hasSuffix("/.gemini/config/hooks.json"), file)
        // The daemon may name the home by its real path (/tmp is /private/tmp on macOS).
        let realHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        XCTAssertTrue(file.hasPrefix(home + "/") || file.hasPrefix(realHome + "/"), "\(file) is outside \(home)")
        XCTAssertEqual(antigravity.status, .notInstalled)
        XCTAssertTrue(antigravity.offersInstall)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))

        let installed = try await backend.hooksInstall(agents: ["antigravity"])
        XCTAssertEqual(installed.results.map(\.agent), ["antigravity"])
        let afterInstall = try XCTUnwrap(installed.agents.first { $0.agent == "antigravity" })
        XCTAssertEqual(afterInstall.status, .installed)
        XCTAssertTrue(afterInstall.isThere)
        XCTAssertFalse(afterInstall.offersInstall)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
        // Only antigravity was asked for: the other agents stay as they were.
        XCTAssertEqual(installed.agents.filter { $0.agent != "antigravity" }.map(\.status),
                       before.filter { $0.agent != "antigravity" }.map(\.status))

        let removed = try await backend.hooksUninstall(agents: ["antigravity"])
        let afterRemove = try XCTUnwrap(removed.agents.first { $0.agent == "antigravity" })
        XCTAssertEqual(afterRemove.status, .notInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
    }

    /// service.status on a test instance: it reports, but this test never installs (on macOS that loads a
    /// launchd agent into the GUI session). A test instance without its own label is refused outright.
    func testServiceStatus() async throws {
        let backend = makeBackend()
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }
        try await backend.start()
        let hello = { collector.all.compactMap { e -> Hello? in if case .connected(let h) = e { return h }; return nil }.first }
        try await waitFor("hello") { hello() != nil }
        try XCTSkipUnless(hello()?.features.contains(.service) == true, "this clothod predates service")
        do {
            _ = try await backend.serviceStatus()
            XCTFail("a test instance without its own label must be refused")
        } catch let error as BackendError {
            XCTAssertEqual(error.code, "bad_request", error.message)
        }
    }

    func testDecodesService() throws {
        let json: [String: Any] = [
            "supported": true, "manager": "systemd", "label": "nyc.amin.clotho.clothod", "file": "/home/a/.config/systemd/user/x.service",
            "installed": false, "loaded": false, "up_to_date": false, "command": ["/x/clothod", "start"], "linger": false,
            "needs": ["linger"], "message": "Run sudo loginctl enable-linger a",
        ]
        let service = try ClothodBackend.decode(DaemonService.self, from: json)
        XCTAssertEqual(service.linger, false)
        XCTAssertEqual(service.needs, ["linger"])
        XCTAssertFalse(service.installed)
        let mac = try ClothodBackend.decode(DaemonService.self, from: ["supported": true, "installed": true, "loaded": true,
                                                                      "up_to_date": true, "linger": NSNull(), "needs": [String]()])
        XCTAssertNil(mac.linger)
        XCTAssertTrue(mac.upToDate)
    }

    /// The process transport, with a stand-in "ssh" that pipes stdio to the local daemon's socket (what
    /// `clothod bridge` will do on a remote machine), through a full session and a logic-process restart.
    func testProcessTransport() async throws {
        _ = try run(clothod, ["start"])
        let socket = ClothodBackend.defaultSocketPath(runtimeDir: runtimeDir)
        let fakeSSH = runtimeDir + "/fake-ssh"
        try "#!/bin/sh\nexec /usr/bin/nc -U '\(socket)'\n".write(toFile: fakeSSH, atomically: true, encoding: .utf8)
        chmod(fakeSSH, 0o755)
        let clothod = clothod!, dir = runtimeDir!
        var transport = SSHProcessTransport(target: "test-host", remoteCommand: { "clothod bridge" }, prepare: { _ in
            // Like an installer: make sure the daemon is up before connecting.
            _ = try self.run(clothod, ["start"])
            _ = dir
        })
        transport.sshPath = fakeSSH
        let backend = ClothodBackend(configuration: .init(transport: transport, clientName: "clothokit-tests"))
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }

        try await backend.start()
        let hellos = { collector.all.compactMap { e -> Hello? in if case .connected(let h) = e { return h }; return nil } }
        try await waitFor("hello") { !hellos().isEmpty }
        XCTAssertTrue(collector.all.contains { if case .progress("Connecting") = $0 { return true }; return false })
        let created = try await backend.createWorkspace(name: "remote", spawn: SpawnOptions(command: ["/bin/sh"]))
        _ = try await backend.subscribe(created.pane, haveSeq: nil, scrollback: 100, viewport: Size(cols: 80, rows: 20))
        backend.sendInput(created.pane, Data("echo via-''-process\n".utf8))
        try await waitFor("output over the process transport") { collector.output(of: created.pane).contains("via--process") }

        kill(try XCTUnwrap(hellos().first?.pid), SIGKILL)
        try await waitFor("reconnect over the process transport", timeout: 15) { hellos().count >= 2 }
        backend.sendInput(created.pane, Data("echo again-''-process\n".utf8))
        try await waitFor("output after reconnect") { collector.output(of: created.pane).contains("again--process") }
    }

    /// An ssh that fails reports its exit status and stderr as the reason.
    func testProcessTransportReportsSSHErrors() async throws {
        let fakeSSH = runtimeDir + "/failing-ssh"
        try FileManager.default.createDirectory(atPath: runtimeDir, withIntermediateDirectories: true)
        try "#!/bin/sh\necho 'Permission denied (publickey).' >&2\nexit 255\n".write(toFile: fakeSSH, atomically: true, encoding: .utf8)
        chmod(fakeSSH, 0o755)
        var transport = SSHProcessTransport(target: "nowhere", remoteCommand: { "clothod bridge" })
        transport.sshPath = fakeSSH
        let backend = ClothodBackend(configuration: .init(transport: transport))
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }
        do {
            try await backend.start()
            XCTFail("connecting should fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Permission denied"), error.localizedDescription)
        }
    }

    func waitFor(_ what: String, timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
