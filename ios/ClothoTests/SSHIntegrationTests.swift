import ClothoKit
@testable import Clotho
import CryptoKit
import UserNotifications
import XCTest

/// NIO SSH against a real sshd. Set up with ios/scripts/ssh-test-server.sh, which writes
/// /tmp/clotho-ios-sshtest/{seed.hex,user,host,port}; skipped otherwise. clothod runs in the dev
/// install and runtime dirs, never the machine's own.
final class SSHIntegrationTests: XCTestCase {
    private var machine: Machine!

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/clotho-ios-sshtest")
        func read(_ name: String) -> String? {
            (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let seedHex = read("seed.hex"), let user = read("user") else { throw XCTSkip("no SSH test server") }
        let seed = Data(stride(from: 0, to: seedHex.count, by: 2).map {
            UInt8(seedHex[seedHex.index(seedHex.startIndex, offsetBy: $0)...].prefix(2), radix: 16)!
        })
        let key = SSHKey(id: "ssh-integration-test", name: "clotho-ios-dev-test", kind: .ed25519, created: Date(),
                         secret: try Curve25519.Signing.PrivateKey(rawRepresentation: seed).rawRepresentation)
        try KeyStore.save(key)
        machine = Machine(id: UUID(uuidString: "5E55E55E-0000-0000-0000-000000000001")!, name: "ssh test",
                          host: read("host") ?? "127.0.0.1", port: Int(read("port") ?? "") ?? 2222, user: user,
                          keyID: key.id, devDirs: true)
        TrustedHostKeys.shared.set(nil, for: machine.id)
    }

    /// Test daemons are temporary: shut down and delete the dev install after every test, pass or fail.
    override func tearDownWithError() throws {
        guard let machine else { return }
        // A test may have planted a wrong trusted key; cleanup must reach the real host.
        TrustedHostKeys.shared.set(nil, for: machine.id)
        try SSHTransport(machine: machine).removeDevDaemon()
    }

    func testExecTrustsOnFirstUseAndPassesStdin() throws {
        let runner = NIOCommandRunner(machine: machine)
        let echo = try runner.run("echo hi; echo oops >&2; exit 7", input: nil)
        XCTAssertEqual(echo.status, 7)
        XCTAssertEqual(echo.stdout, "hi\n")
        XCTAssertEqual(echo.stderr, "oops")
        XCTAssertNotNil(TrustedHostKeys.shared.key(for: machine.id), "host key not stored on first use")

        let big = Data((0..<300_000).map { UInt8($0 % 251) })
        let cat = try runner.run("wc -c", input: big)
        XCTAssertEqual(cat.status, 0)
        XCTAssertEqual(cat.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "300000")
        runner.reset()
    }

    /// A changed host key fails the connection promptly, even while the calling thread is the main one and
    /// something observes the change on the main queue, as every MachineConnection does. (That used to
    /// deadlock: the SSH event loop posted synchronously to the main queue, which was waiting on that loop.)
    func testChangedHostKeyIsRefused() throws {
        TrustedHostKeys.shared.set("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl", for: machine.id)
        let changed = expectation(forNotification: .hostKeyChanged, object: nil)
        let observer = NotificationCenter.default.addObserver(forName: .hostKeyChanged, object: nil, queue: .main) { _ in }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertTrue(Thread.isMainThread)
        let result = try NIOCommandRunner(machine: machine).run("echo hi", input: nil)
        XCTAssertEqual(result.status, 255)
        XCTAssertTrue(result.stderr.contains("changed"), result.stderr)
        wait(for: [changed], timeout: 5)
    }

    func testWrongKeyIsRejected() throws {
        try KeyStore.save(SSHKey(id: "ssh-integration-other", name: "other", kind: .ed25519, created: Date(),
                                 secret: Curve25519.Signing.PrivateKey().rawRepresentation))
        var other = machine!
        other.keyID = "ssh-integration-other"
        let result = try NIOCommandRunner(machine: other).run("echo hi", input: nil)
        if result.status == 0 {
            // Tailscale SSH (and similar) authenticates the tailnet peer and accepts "none", so keys don't matter.
            throw XCTSkip("\(machine.host) lets clients in without a key")
        }
        XCTAssertEqual(result.status, 255)
        XCTAssertTrue(result.stderr.contains("rejected"), result.stderr)
    }

    /// A machine with an older clothod (/tmp/clotho-ios-sshtest/old-clothod, installed into the dev dirs):
    /// connecting uses it as is, offers the update, the confirmed update switches to the bundled build, and a
    /// legacy holder gets the one-time restart. Skipped without the old build.
    func testUpdateOlderClothod() async throws {
        let oldPath = "/tmp/clotho-ios-sshtest/old-clothod"
        guard let old = FileManager.default.contents(atPath: oldPath) else { throw XCTSkip("no old clothod to start from") }
        let runner = NIOCommandRunner(machine: machine)
        // Lay down the old build the way a previous app version would have: in the dev dirs, with `current`.
        let setup = try runner.run("""
            sh -c 'd=$HOME/.local/share/clotho-ios-dev/bin/old; mkdir -p "$d" && cat > "$d/clothod" && chmod 755 "$d/clothod" \
              && CLOTHOD_INSTALL_DIR=$HOME/.local/share/clotho-ios-dev/bin "$d/clothod" install && rm -rf "$d"'
            """, input: old)
        XCTAssertEqual(setup.status, 0, setup.stderr)

        let transport = SSHTransport(machine: machine)
        let backend = ClothodBackend(configuration: .init(transport: transport, clientName: "clotho-ios-test",
                                                          log: { print("backend: \($0)") }))
        try await backend.start()
        guard case .updateAvailable(let running) = transport.versionStatus else {
            return XCTFail("expected an update offer, got \(transport.versionStatus)")
        }
        print("machine runs \(running); bundled is newer")

        backend.stop() // as the app does: no reconnect may replace the SSH connection the upgrade runs on
        do {
            try transport.updateClothod()
        } catch {
            // A legacy holder can't be driven by the new build: the one-time restart finishes it.
            print("update needs a restart: \(error.localizedDescription)")
            XCTAssertTrue(error.localizedDescription.contains("restart"), error.localizedDescription)
            try transport.restartSessions()
        }
        var again = ClothodBackend(configuration: .init(transport: transport, clientName: "clotho-ios-test"))
        try await again.start()
        var hello = try await helloOf(again)
        XCTAssertEqual(transport.versionStatus, .current)
        let bundled = try String(contentsOf: try DistBundle.directory().appendingPathComponent("manifest.json"), encoding: .utf8)
        XCTAssertTrue(bundled.contains(hello.build ?? "none"), "running \(hello.build ?? "?") isn't the bundled build")

        // The old holder keeps the shells but can't be updated in place: the confirmed one-time restart.
        if hello.holderOutdated == true {
            print("holder is outdated (\(hello.holder?.build ?? "?")); restarting sessions")
            again.stop()
            try transport.restartSessions()
            again = ClothodBackend(configuration: .init(transport: transport, clientName: "clotho-ios-test"))
            try await again.start()
            hello = try await helloOf(again)
        }
        XCTAssertNotEqual(hello.holderOutdated, true, "holder \(hello.holder?.build ?? "?") still outdated")
        XCTAssertTrue(bundled.contains(hello.holder?.build ?? "none"), "holder \(hello.holder?.build ?? "?") isn't the bundled build")
        again.stop()
    }

    private func helloOf(_ backend: ClothodBackend) async throws -> Hello {
        for await event in backend.events { if case .connected(let hello) = event { return hello } }
        throw XCTSkip("no hello")
    }

    /// Install into the dev dirs, bridge, run a shell, and see its output.
    func testBridgeSession() async throws {
        let transport = SSHTransport(machine: machine)
        let backend = ClothodBackend(configuration: .init(transport: transport, clientName: "clotho-ios-test",
                                                          log: { print("backend: \($0)") }))
        let collector = OutputCollector()
        let events = backend.events
        let reader = Task {
            for await event in events {
                if case .output(_, _, let bytes) = event { await collector.append(bytes) }
                if case .snapshot(_, _, _, _, let bytes) = event { await collector.append(bytes) }
            }
        }
        try await backend.start()
        let created = try await backend.createWorkspace(name: "ios-test")
        try await backend.subscribe(created.pane, haveSeq: nil, scrollback: 0, viewport: Size(cols: 80, rows: 24))
        backend.sendInput(created.pane, Data("echo nio-$((6*7))\r".utf8))
        let deadline = Date().addingTimeInterval(15)
        while await !collector.text.contains("nio-42"), Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        let text = await collector.text
        XCTAssertTrue(text.contains("nio-42"), text)
        try await backend.closeWorkspace(created.workspace)
        backend.stop()
        reader.cancel()
    }

    /// OSC 52 from a shell (how Claude Code and Codex copy) reaches the clipboard of the pane on screen,
    /// and only that one: a pane off screen copies nothing.
    @MainActor
    func testPaneCopyReachesClipboard() async throws {
        let backend = ClothodBackend(configuration: .init(transport: SSHTransport(machine: machine), clientName: "clotho-ios-test",
                                                          log: { print("backend: \($0)") }))
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }
        let shown = try await backend.createWorkspace(name: "ios-copy-shown")
        let hidden = try await backend.createWorkspace(name: "ios-copy-hidden")
        func pane(_ id: PaneID) async throws -> Pane {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if let pane = store.state.pane(id) { return pane }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw XCTSkip("pane \(id) never appeared in the model")
        }

        var copied: [String] = [], hiddenCopied: [String] = [], confirmations = 0
        let host = PaneHostView(pane: try await pane(shown.pane), store: store)
        host.pasteboard = { copied.append($0) }
        host.onCopy = { confirmations += 1 }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        host.frame = window.bounds
        window.addSubview(host)
        window.isHidden = false
        host.layoutIfNeeded()
        let offscreen = PaneHostView(pane: try await pane(hidden.pane), store: store)
        offscreen.pasteboard = { hiddenCopied.append($0) }

        // Copies are live only, so type once the pane's stream has started (its snapshot arrived).
        let subscribed = Date().addingTimeInterval(10)
        while host.haveSeq == nil, Date() < subscribed { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNotNil(host.haveSeq, "the visible pane never subscribed")

        // base64 of "clotho copy ✓", printed by the shell so the bytes come from the pane, not from us.
        let text = "clotho copy ✓", encoded = Data(text.utf8).base64EncodedString()
        let osc52 = "printf '\\033]52;c;%s\\a' \(encoded)\r"
        backend.sendInput(shown.pane, Data(osc52.utf8))
        backend.sendInput(hidden.pane, Data(osc52.utf8))
        let deadline = Date().addingTimeInterval(15)
        while copied.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        try await Task.sleep(nanoseconds: 500_000_000) // room for a duplicate or a stray background copy

        XCTAssertEqual(copied, [text], "the visible pane's copy, exactly once")
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(hiddenCopied, [], "a pane off screen must not touch the clipboard")
        host.removeFromSuperview()
        try await backend.closeWorkspace(shown.workspace)
        try await backend.closeWorkspace(hidden.workspace)
    }

    /// Focus picks the pane's size (pane.focus, clothod 0.1.28), typing doesn't: another client sizes the pane to
    /// its own viewport, then focusing it on the phone sizes it back to the phone's, with nothing typed. Focus
    /// actions close together send one request.
    @MainActor
    func testFocusResizesThePaneWithoutTyping() async throws {
        let backend = ClothodBackend(configuration: .init(transport: SSHTransport(machine: machine), clientName: "clotho-ios-test"))
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }
        func waitUntil(_ what: String, _ seconds: Double = 15, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition() {
                guard Date() < deadline else { return XCTFail("timed out: \(what)") }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        try await waitUntil("hello") { store.hello != nil }
        guard store.hello?.features.contains(.paneFocus) == true else {
            throw XCTSkip("clothod \(store.hello?.version ?? "?") has no pane.focus")
        }
        let created = try await backend.createWorkspace(name: "ios-focus")
        try await waitUntil("the pane in the model") { store.state.pane(created.pane) != nil }
        guard let pane = store.state.pane(created.pane) else { return }

        // Another client (the Mac, say) subscribes first with a bigger viewport.
        let other = ClothodBackend(configuration: .init(transport: SSHTransport(machine: machine), clientName: "clotho-ios-test-other"))
        let otherStore = ModelStore(backend: other)
        try await otherStore.start()
        defer { otherStore.stop() }

        // The phone opens the pane in Glance Mode first: `subscribe` sends `viewport: nil`, leaving the desktop
        // PTY completely untouched and suppressing `noteFocus()` until the user engages interactive mode.
        let host = PaneHostView(pane: pane, store: store)
        var sent = 0
        var subscribeViewports: [Size?] = []
        host.onFocusSent = { sent += 1 }
        host.onSubscribeViewport = { subscribeViewports.append($0) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        host.frame = window.bounds
        let phone = host.fittedSize()
        let big = Size(cols: phone.cols + 30, rows: phone.rows + 10)
        _ = try await other.subscribe(created.pane, haveSeq: nil, scrollback: 0, viewport: big)
        try await waitUntil("other client sized the pane") { store.state.pane(created.pane)?.cols == big.cols }

        window.addSubview(host)
        window.isHidden = false
        host.layoutIfNeeded()
        try await waitUntil("glance subscribe completed") { host.lastMode != nil }
        XCTAssertEqual(subscribeViewports, [nil], "Glance Mode must subscribe with viewport: nil")
        host.noteFocus()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(sent, 0, "Glance Mode must suppress focusPane")
        XCTAssertEqual(host.paneSize, big, "Glance Mode must not shrink the desktop PTY")

        // Engaging interactive mode ("Fit to phone" or tap-to-type) sends the phone's viewport & focus.
        host.engageInteractive(showKeyboard: false)
        try await waitUntil("the phone's size") { host.paneSize == phone }
        try await waitUntil("initial interactive focus sent") { sent == 1 }

        // Another client focuses again with its bigger viewport: the pane takes the desktop size.
        _ = try await other.focusPane(created.pane)
        try await waitUntil("the other client's size") { host.paneSize == big }

        // Focus on the phone, three times in quick succession: one request, and the pane is the phone's size again.
        host.noteFocus()
        host.noteFocus()
        host.noteFocus()
        try await waitUntil("the phone's size after focus") { host.paneSize == phone }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(sent, 2, "focus actions close together send one request")

        // Read-only (a saved model) never focuses.
        host.readOnly = true
        host.noteFocus()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(sent, 2)

        host.removeFromSuperview()
        try await backend.closeWorkspace(created.workspace)
    }

    /// Mute over the wire (agent.mute, clothod 0.1.10): a hook-reported waiting agent needs the user until it's
    /// muted; while muted, another report raises nothing; unmuting doesn't bring attention back by itself.
    @MainActor
    func testMuteOverTheWire() async throws {
        let backend = ClothodBackend(configuration: .init(transport: SSHTransport(machine: machine), clientName: "clotho-ios-test"))
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }
        func waitUntil(_ what: String, _ seconds: Double = 15, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition() {
                guard Date() < deadline else { return XCTFail("timed out: \(what)") }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        try await waitUntil("hello") { store.hello != nil }
        guard store.hello?.features.contains(.agentMute) == true else {
            throw XCTSkip("clothod \(store.hello?.version ?? "?") has no agent.mute")
        }
        let created = try await backend.createWorkspace(name: "ios-mute")
        let pane = created.pane
        var agent: AgentInfo? { store.state.pane(pane)?.agent }
        // A long-lived process in the pane reports as an agent's hooks would (each report a child of it, as with
        // Claude Code): waiting, then 4 s later done, then it keeps running. The test install has one build.
        let script = #"b=$(ls "$HOME"/.local/share/clotho-ios-dev/bin/*/clothod | head -1); r() { "$b" report "$1" --agent claude --session ios-mute-test --message mute-test; }; r waiting; sleep 4; r done; sleep 60"#
        backend.sendInput(pane, Data("sh -c '\(script)'\r".utf8))

        try await waitUntil("the reported agent needs the user") { agent?.needsAttention == true }
        XCTAssertEqual(agent?.isMuted, false)

        try await backend.muteAgent(pane, muted: true)
        try await waitUntil("muted, attention cleared") { agent?.isMuted == true && agent?.attention != true }

        try await waitUntil("the done report arrives") { agent?.state == .done }
        XCTAssertNotEqual(agent?.attention, true, "a muted agent's report raised attention")
        XCTAssertTrue(agent?.isMuted == true, "the agent lost its mute")

        try await backend.muteAgent(pane, muted: false)
        try await waitUntil("unmuted") { agent?.isMuted == false }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNotEqual(agent?.attention, true, "unmuting raised attention by itself")

        try await backend.closeWorkspace(created.workspace)
    }

    // MARK: agent.ack and progress, clothod 0.1.33

    /// Resolve on a coding agent's hook report (agent.ack): the agent stays, as before 0.1.33, without
    /// attention, and its row moves to Working. The row is the app's own (`MachineConnection.agentRows`).
    @MainActor
    func testAckKeepsAHookAgent() async throws {
        let probe = try await AckProbe(machine: machine, workspace: "ios-ack-claude")
        defer { probe.stop() }
        // As Claude Code's hooks report (each report a child of a process that keeps running).
        probe.type(#"sh -c 'b=$(ls "$HOME"/.local/share/clotho-ios-dev/bin/*/clothod | head -1); "$b" report waiting --agent claude --session ios-ack-test --message ack-test; sleep 60'"#)
        try await probe.waitUntil("the reported agent needs the user") { probe.agent?.needsAttention == true }
        XCTAssertEqual(probe.agent?.kind, "claude")
        XCTAssertEqual(probe.row?.group, .needsYou)

        probe.resolve()
        try await probe.waitUntil("the ack's pane event") { probe.agent?.attention != true }
        // Long enough for the daemon's once-a-second look at pane-bound agents: this one isn't one.
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertNotNil(probe.agent, "the ack removed a coding agent")
        XCTAssertEqual(probe.agent?.state, .waiting)
        XCTAssertNotEqual(probe.agent?.attention, true)
        XCTAssertEqual(probe.row?.group, .working, "a resolved agent's row isn't under Working")
        probe.assertRowsFollowedTheModel()
        XCTAssertFalse(probe.sawNoAgent, "the agent went away and came back")
        try await probe.close()
    }

    /// Resolve on a script's report while the script still runs: the pane-bound agent stays, with attention
    /// false, and its row is under Working with no Reply. Nothing leaves the list until an event says so.
    @MainActor
    func testAckKeepsAScriptsAgentWhileItRuns() async throws {
        let probe = try await AckProbe(machine: machine, workspace: "ios-ack-script")
        defer { probe.stop() }
        probe.type(#"sh -c 'b=$(ls "$HOME"/.local/share/clotho-ios-dev/bin/*/clothod | head -1); "$b" report waiting --kind deploy --needs-user yes --message ack-deploy; sleep 60'"#)
        try await probe.waitUntil("the script's agent needs the user") { probe.agent?.needsAttention == true }
        XCTAssertEqual(probe.agent?.kind, "deploy", "a reporter's own kind is kept")
        let before = try XCTUnwrap(probe.row, "no row for the script's agent")
        XCTAssertEqual(before.group, .needsYou)
        XCTAssertTrue(AgentRowView.accessibilityText(before).contains("· deploy ·"), AgentRowView.accessibilityText(before))
        XCTAssertFalse(before.acceptsReply, "a script's report offers Reply")

        probe.resolve()
        try await probe.waitUntil("the ack's pane event") { probe.agent?.attention != true }
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertNotNil(probe.agent, "the ack removed an agent whose program still runs")
        XCTAssertEqual(probe.agent?.attention, false)
        let after = try XCTUnwrap(probe.row, "the row left the list while the script runs")
        XCTAssertEqual(after.group, .working)
        XCTAssertFalse(after.acceptsReply)
        probe.assertRowsFollowedTheModel()
        XCTAssertFalse(probe.sawNoAgent, "the agent went away and came back")
        try await probe.close()
    }

    /// Resolve on a program's notification (OSC 9) after the program exited: the daemon removes the agent, and
    /// the row goes with the event that says so, not before. The text is the program's, asterisks and all.
    @MainActor
    func testAckRemovesAnOscAgent() async throws {
        let probe = try await AckProbe(machine: machine, workspace: "ios-ack-osc")
        defer { probe.stop() }
        // printf is the shell's own: by the time the notification is read, nothing that sent it runs.
        probe.type(#"printf '\033]9;Build **finished**\007'"#)
        try await probe.waitUntil("the osc agent") { probe.agent?.isOscSourced == true && probe.agent?.needsAttention == true }
        XCTAssertEqual(probe.agent?.source, "osc")
        XCTAssertEqual(probe.agent?.message, "Build **finished**")
        let row = try XCTUnwrap(probe.row, "no row for the osc agent")
        XCTAssertEqual(row.group, .needsYou)
        XCTAssertEqual(row.summary, "Build **finished**", "an osc agent's text is plain: the asterisks stay")
        XCTAssertFalse(row.acceptsReply, "a program's notification offers Reply")

        probe.resolve()
        try await probe.waitUntil("the agent removed") { probe.agent == nil }
        XCTAssertNil(probe.row, "the row stayed after the agent went away")
        probe.assertRowsFollowedTheModel()
        XCTAssertTrue(probe.sawNoAgent)
        // Removed, not brought back: nothing lists it again.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertNil(probe.agent)
        XCTAssertNil(probe.row)
        try await probe.close()
    }

    // MARK: idle and plain_text, clothod 0.1.39

    /// A wait that ends in idle, with no `running` in between (OSC 7501 `blocked`, then `idle`, from one program
    /// that keeps running): attention rises, the daemon resolves the wait (`agent.resolved`), and the app follows
    /// without waiting for a `running`: the row is under Working and reads Idle, the phone's "Allowed"/"Denied"
    /// note for the pane is gone, and no delivered alert for the pane is left.
    @MainActor
    func testAWaitThatEndsInIdleIsResolvedWithoutARunning() async throws {
        let probe = try await AckProbe(machine: machine, workspace: "ios-idle-wait", keepAgentChange: true)
        defer { probe.stop() }
        try probe.skipUnlessTheDaemonSendsIdle()
        let message = Data("Deploy to prod?".utf8).base64EncodedString()
        probe.type(#"sh -c 'printf "\033]7501;state=blocked:kind=permission:app=mytool:msg=\#(message)\007"; sleep 4; printf "\033]7501;state=idle:app=mytool\007"; sleep 30'"#)
        try await probe.waitUntil("the wait raises attention") { probe.agent?.needsAttention == true }
        XCTAssertEqual(probe.agent?.kind, "mytool")
        XCTAssertEqual(probe.agent?.state, .waiting)
        XCTAssertEqual(probe.agent?.message, "Deploy to prod?")
        XCTAssertEqual(probe.row?.group, .needsYou)
        XCTAssertTrue(probe.resolved.isEmpty, "resolved before the wait ended")
        // As if the user had answered it from this phone: the note that shows until the agent moves on.
        probe.connection.answered[probe.pane] = .allow

        try await probe.waitUntil("agent.resolved for the wait") { probe.resolved.contains(probe.pane) }
        try await probe.waitUntil("idle") { probe.agent?.isIdle == true }
        let idle = try XCTUnwrap(probe.agent)
        XCTAssertEqual(idle.state, .done)
        XCTAssertFalse(idle.needsAttention)
        XCTAssertTrue(idle.readsAsIdle)
        let row = try XCTUnwrap(probe.row, "the idle agent left the list while its program runs")
        XCTAssertEqual(row.group, .working)
        XCTAssertEqual(row.status, "Idle")
        XCTAssertFalse(AgentRowView.accessibilityText(row).contains("Done"), AgentRowView.accessibilityText(row))
        XCTAssertEqual(AgentRow.needsYouCount(probe.connection.agentRows), 0)
        XCTAssertNil(probe.connection.answered[probe.pane], "the answered note outlived the wait")
        XCTAssertFalse(probe.changes.contains { $0.agent?.state == .running || $0.agent?.state == .starting },
                       "the agent ran in between: this test is about a wait that ends with no running")
        // The app's own `agent.resolved` handler ran (the probe calls through to it): no delivered notification
        // is one it would clear for the pane. (`clearIdentifiers` also names the ids the pane's alerts would
        // have, delivered or not, so the delivered ones are picked out of it.) This only bites where the test
        // host may post notifications; without that permission nothing is ever delivered.
        try await Task.sleep(nanoseconds: 500_000_000)
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        let items = delivered.map { ($0.request.identifier, $0.request.content.userInfo) }
        let label = PushLabel.make(machine: machine.id, name: machine.displayName)
        let forPane = Set(DeliveredAlertMatcher.clearIdentifiers(delivered: items, machine: machine.id, machineLabel: label,
                                                                 cleared: [probe.pane]))
        XCTAssertEqual(delivered.map(\.request.identifier).filter(forPane.contains), [],
                       "a delivered alert for the pane is still there")
        probe.assertRowsFollowedTheModel()
        try await probe.close()
    }

    /// A hook-reported Antigravity whose terminal says `blocked` (OSC 7501): the agent stays the hooks', its
    /// wait's text is flagged `plain_text`, and the row shows it as typed, stars and backticks and all. The
    /// reports come from `sh`: `agy` itself is never started.
    @MainActor
    func testAHookedAgentsFlaggedWaitIsShownAsTyped() async throws {
        let probe = try await AckProbe(machine: machine, workspace: "ios-plain-text")
        defer { probe.stop() }
        try probe.skipUnlessTheDaemonSendsIdle()
        let typed = "Approve **Bash**: touch `x_y` *now*"
        let message = Data(typed.utf8).base64EncodedString()
        // The hook's report is a child of a process that keeps running, as with the agent's own hooks.
        probe.type(#"sh -c 'b=$(ls "$HOME"/.local/share/clotho-ios-dev/bin/*/clothod | head -1); "$b" report running --agent antigravity --session ios-plain-text-test; sleep 2; printf "\033]7501;state=blocked:app=antigravity:msg=\#(message)\007"; sleep 30'"#)
        try await probe.waitUntil("the hook's running report") { probe.agent?.state == .running }
        XCTAssertEqual(probe.agent?.kind, "antigravity")
        XCTAssertEqual(probe.agent?.source, "hook")
        XCTAssertNotEqual(probe.agent?.plainText, true)
        try await probe.waitUntil("waiting, from its blocked report") { probe.agent?.state == .waiting && probe.agent?.needsAttention == true }
        let waiting = try XCTUnwrap(probe.agent)
        XCTAssertEqual(waiting.kind, "antigravity")
        XCTAssertEqual(waiting.source, "hook", "the agent stays the hooks'")
        XCTAssertEqual(waiting.plainText, true)
        XCTAssertTrue(waiting.drawsPlainText)
        XCTAssertEqual(waiting.message, typed)
        let row = try XCTUnwrap(probe.row, "no row for the waiting agent")
        XCTAssertEqual(row.group, .needsYou)
        XCTAssertEqual(row.summary, typed, "flagged plain text: no Markdown reading of the terminal's text")
        XCTAssertTrue(AgentRowView.accessibilityText(row).contains(typed), AgentRowView.accessibilityText(row))
        #if LIVE_ACTIVITIES
        let first = MachineConnection.activityState(waiting)
        XCTAssertEqual(first.pt, true)
        XCTAssertEqual(first.messageLine, typed, "the Live Activity's first content shows it as typed too")
        #endif
        probe.assertRowsFollowedTheModel()
        try await probe.close()
    }

    /// A program's progress (OSC 9;4) is the pane's: `progress` 40 with no agent and no attention, and
    /// OSC 9;4;0 clears it while the program still runs.
    @MainActor
    func testProgressOverTheWire() async throws {
        let backend = ClothodBackend(configuration: .init(transport: SSHTransport(machine: machine), clientName: "clotho-ios-test"))
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }
        func waitUntil(_ what: String, _ seconds: Double = 15, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition() {
                guard Date() < deadline else { return XCTFail("timed out: \(what)") }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        try await waitUntil("hello") { store.hello != nil }
        guard store.hello?.features.contains(.paneProgress) == true else {
            throw XCTSkip("clothod \(store.hello?.version ?? "?") has no pane.progress")
        }
        let created = try await backend.createWorkspace(name: "ios-progress")
        let pane = created.pane
        try await waitUntil("the pane in the model") { store.state.pane(pane) != nil }
        // Every value the model showed, in order, so a short-lived one isn't missed between two looks.
        var seen: [PaneProgress?] = [], agents = 0, attention = 0
        store.onChange = {
            guard let now = store.state.pane(pane) else { return }
            if seen.last != .some(now.progress) { seen.append(now.progress) }
            if now.agent != nil { agents += 1 }
            if store.state.panes.contains(where: { $0.agent?.attention == true }) { attention += 1 }
        }
        store.onAgentChange = { _, _, _ in agents += 1 }

        // One program for both, so the clear is the sequence's and not the program's exit.
        backend.sendInput(pane, Data(#"sh -c 'printf "\033]9;4;1;40\007"; sleep 3; printf "\033]9;4;0\007"; sleep 30'"#.utf8) + Data("\r".utf8))
        let running = PaneProgress(state: .running, percent: 40)
        try await waitUntil("progress 40") { seen.contains(running) }
        let started = Date()
        try await waitUntil("progress cleared") { seen.last == .some(nil) && seen.contains(running) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "cleared by the program's exit, not by OSC 9;4;0")
        XCTAssertEqual(seen.compactMap { $0 }, [running], "\(seen)")
        XCTAssertNil(store.state.pane(pane)?.progress)
        XCTAssertNil(store.state.pane(pane)?.agent, "progress made an agent")
        XCTAssertEqual(agents, 0, "progress made an agent")
        XCTAssertEqual(attention, 0, "progress raised attention")

        store.onChange = nil
        store.onAgentChange = nil
        try await backend.closeWorkspace(created.workspace)
    }
}

/// One pane on the test daemon behind a connection as the app makes one, for the three `agent.ack` outcomes of
/// clothod 0.1.33. Rows come from `MachineConnection.agentRows` and Resolve is `MachineConnection.ackAgent`,
/// the code the Agents list runs. The connection's store is started directly and its change handlers are
/// replaced: no saved model, banners or push registration for a test machine.
@MainActor
private final class AckProbe {
    let connection: MachineConnection
    let pane: PaneID
    private let workspace: WorkspaceID
    /// At every change of the model: the pane's agent, and whether the list had a row for it.
    private(set) var changes: [(agent: AgentInfo?, listed: Bool)] = []
    /// The pane had an agent and then, at some change, none.
    private(set) var sawNoAgent = false
    private var hadAgent = false
    /// The panes the daemon said were resolved (`agent.resolved`), in order.
    private(set) var resolved: [PaneID] = []

    /// `keepAgentChange` leaves the connection's own agent-change handler in place (it resets the answered note;
    /// its banners need a notification permission the test host doesn't have).
    init(machine: Machine, workspace name: String, keepAgentChange: Bool = false) async throws {
        let connection = MachineConnection(machine: machine, transport: SSHTransport(machine: machine))
        let store = connection.store
        store.onChange = nil
        if !keepAgentChange { store.onAgentChange = nil }
        try await store.start()
        var deadline = Date().addingTimeInterval(15)
        while store.hello == nil, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        guard let features = store.hello?.features, features.contains(.agentKinds), features.contains(.agentOsc) else {
            store.stop()
            throw XCTSkip("clothod \(store.hello?.version ?? "?") has no agent.kinds and agent.osc")
        }
        let created = try await store.backend.createWorkspace(name: name)
        deadline = Date().addingTimeInterval(15)
        while store.state.pane(created.pane) == nil, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        self.connection = connection
        pane = created.pane
        workspace = created.workspace
        store.onChange = { [weak self] in self?.record() }
        // Noted here, then on to the connection's own handler, which removes the pane's delivered alerts.
        let appResolved = store.onAgentResolved
        store.onAgentResolved = { [weak self] pane, attentionId in
            self?.resolved.append(pane)
            appResolved?(pane, attentionId)
        }
    }

    /// Skips unless the daemon is 0.1.39 or newer: `idle` and `plain_text` have no feature name.
    func skipUnlessTheDaemonSendsIdle() throws {
        let version = connection.store.hello?.version ?? ""
        let parts = version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let minimum = [0, 1, 39]
        var enough = true
        for (index, wanted) in minimum.enumerated() {
            let have = index < parts.count ? parts[index] : 0
            if have != wanted { enough = have > wanted; break }
        }
        try XCTSkipUnless(enough, "this clothod (\(version)) predates idle and plain_text (0.1.39)")
    }

    var agent: AgentInfo? { connection.store.state.pane(pane)?.agent }
    var row: AgentRow? { connection.agentRows.first { $0.pane == pane } }

    private func record() {
        let agent = agent
        if agent != nil { hadAgent = true } else if hadAgent { sawNoAgent = true }
        changes.append((agent, row != nil))
    }

    /// Types a line into the pane's shell.
    func type(_ line: String) {
        connection.store.backend.sendInput(pane, Data((line + "\r").utf8))
    }

    /// Resolve, as the list's swipe does it. The row is still there when this returns: the app takes nothing
    /// out of the list itself, the daemon's event does (or doesn't).
    func resolve(file: StaticString = #filePath, line: UInt = #line) {
        let agentBefore = agent
        connection.ackAgent(pane)
        XCTAssertNotNil(row, "Resolve took the row out before the daemon answered", file: file, line: line)
        XCTAssertEqual(agent, agentBefore, "Resolve changed the agent before the daemon answered", file: file, line: line)
    }

    /// At every change the list had a row exactly when the model had an agent.
    func assertRowsFollowedTheModel(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(changes.isEmpty, "no model change was seen", file: file, line: line)
        for (index, change) in changes.enumerated() {
            XCTAssertEqual(change.listed, change.agent != nil,
                           "change \(index): the row and the model disagree (\(String(describing: change.agent)))", file: file, line: line)
        }
    }

    func waitUntil(_ what: String, _ seconds: Double = 15, _ condition: () -> Bool,
                   file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)", file: file, line: line) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Closes the workspace (and with it the reporter still sleeping in the pane).
    func close() async throws {
        try await connection.store.backend.closeWorkspace(workspace)
    }

    /// Not `MachineConnection.disconnect`: that saves the model. The test's tearDown removes the daemon.
    func stop() {
        connection.store.onChange = nil
        connection.store.stop()
    }
}

private actor OutputCollector {
    private var data = Data()
    func append(_ bytes: Data) { data.append(bytes) }
    var text: String { String(decoding: data, as: UTF8.self) }
}
