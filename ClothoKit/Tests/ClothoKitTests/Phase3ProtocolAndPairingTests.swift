import Darwin
import Foundation
import XCTest
@testable import ClothoKit
import ClothoFake

final class Phase3ProtocolAndPairingTests: XCTestCase {

    // MARK: 1. Hello.Feature & snapshot.zstd honest check

    func testPhase3HelloFeaturesAndSnapshotZstdConstant() throws {
        let json = """
        {
          "protocol": 1,
          "daemon": "clothod",
          "version": "0.1.36",
          "instance": "inst-36",
          "features": ["sync.delta", "daemon.health", "snapshot.zstd", "future.unknown"]
        }
        """
        let hello = try JSONDecoder().decode(Hello.self, from: Data(json.utf8))
        XCTAssertTrue(hello.features.contains(.syncDelta))
        XCTAssertTrue(hello.features.contains(.daemonHealth))
        XCTAssertTrue(hello.features.contains(.snapshotZstd))
        XCTAssertEqual(ClothodBackend.snapshotZstdFrameType, 6)
        // Client advertises sync.delta, and honestly does NOT advertise snapshot.zstd without a linked zstd decoder.
        XCTAssertTrue(ClothodBackend.clientHelloFeatures.contains(Hello.Feature.syncDelta.rawValue))
        XCTAssertFalse(ClothodBackend.clientHelloFeatures.contains(Hello.Feature.snapshotZstd.rawValue))
    }

    // MARK: 2. daemon.health Decoding & Privacy

    func testDaemonHealthDecodingOmitsRawReasonAndPreservesTelemetry() throws {
        let json = """
        {
          "version": "0.1.36",
          "build_id": "0.1.36-abc123",
          "uptime_secs": 3725,
          "panes": 4,
          "clients": 2,
          "serve_rss_bytes": 18874368,
          "holder_rss_bytes": 9437184,
          "push_devices": 1,
          "rewrite_health": {
            "state": "failing",
            "at": 1700001234.5
          }
        }
        """
        let health = try JSONDecoder().decode(DaemonHealth.self, from: Data(json.utf8))
        XCTAssertEqual(health.version, "0.1.36")
        XCTAssertEqual(health.buildId, "0.1.36-abc123")
        XCTAssertEqual(health.uptimeSecs, 3725)
        XCTAssertEqual(health.panes, 4)
        XCTAssertEqual(health.clients, 2)
        XCTAssertEqual(health.serveRssBytes, 18_874_368)
        XCTAssertEqual(health.holderRssBytes, 9_437_184)
        XCTAssertEqual(health.pushDevices, 1)
        XCTAssertEqual(health.rewriteHealth?.state, .failing)
        XCTAssertEqual(health.rewriteHealth?.at, 1_700_001_234.5)
    }

    // MARK: 3. sync.delta (`focus.changed`, `layout.delta`, monotonic rev, decoupled `clientOnly`)

    @MainActor
    func testModelStoreAppliesFocusChangedAndLayoutDeltaMonotonically() async throws {
        let fake = FakeBackend(extraFeatures: ["sync.delta", "daemon.health", "split.set_ratio"])
        let store = ModelStore(backend: fake)

        // Build an initial state with 2 workspaces and a split tab.
        let p1 = Pane(id: 1, cols: 80, rows: 24, title: "one", cwd: "/tmp")
        let p2 = Pane(id: 2, cols: 80, rows: 24, title: "two", cwd: "/tmp")
        let p3 = Pane(id: 3, cols: 80, rows: 24, title: "three", cwd: "/tmp")
        let ws1 = Workspace(id: 10, name: "Main", tabs: [
            Tab(id: 100, activePane: 1, layout: .split(id: 500, axis: .horizontal, ratio: 0.5, a: .pane(1), b: .pane(2)))
        ], activeTab: 100)
        let ws2 = Workspace(id: 20, name: "Docs", tabs: [
            Tab(id: 200, activePane: 3, layout: .pane(3))
        ], activeTab: 200)
        let initial = ModelState(
            rev: 10,
            focus: Focus(workspace: 10, tab: 100, pane: 1),
            workspaces: [ws1, ws2],
            panes: [p1, p2, p3]
        )
        store.apply(.state(initial))
        XCTAssertEqual(store.state.rev, 10)
        XCTAssertEqual(store.state.focus.pane, 1)

        // Apply focus.changed with higher rev -> updates focus, activeTab, activePane in place.
        store.apply(.focusChanged(rev: 11, focus: Focus(workspace: 20, tab: 200, pane: 3)))
        XCTAssertEqual(store.state.rev, 11)
        XCTAssertEqual(store.state.focus, Focus(workspace: 20, tab: 200, pane: 3))
        XCTAssertEqual(store.state.workspace(20)?.activeTab, 200)
        XCTAssertEqual(store.state.workspace(20)?.tabs.first?.activePane, 3)

        // Stale focus.changed with rev < state.rev MUST be ignored.
        store.apply(.focusChanged(rev: 9, focus: Focus(workspace: 10, tab: 100, pane: 1)))
        XCTAssertEqual(store.state.rev, 11)
        XCTAssertEqual(store.state.focus.pane, 3, "stale focus.changed must not roll back focus")

        // Apply layout.delta with higher rev -> replaces tab layout in place without dropping other state.
        let updatedLayout: Layout = .split(id: 500, axis: .horizontal, ratio: 0.72, a: .pane(1), b: .pane(2))
        store.apply(.layoutDelta(rev: 12, workspace: 10, tab: 100, layout: updatedLayout))
        XCTAssertEqual(store.state.rev, 12)
        XCTAssertEqual(store.state.workspace(10)?.tabs.first?.layout, updatedLayout)
        XCTAssertEqual(store.state.focus.pane, 3, "layout.delta preserves focus")

        // Stale layout.delta with rev < state.rev MUST be ignored.
        let staleLayout: Layout = .split(id: 500, axis: .horizontal, ratio: 0.25, a: .pane(1), b: .pane(2))
        store.apply(.layoutDelta(rev: 11, workspace: 10, tab: 100, layout: staleLayout))
        XCTAssertEqual(store.state.workspace(10)?.tabs.first?.layout, updatedLayout)
    }

    @MainActor
    func testFakeBackendSyncDeltaAndClientOnlyFocusAndDaemonHealth() async throws {
        let fake = FakeBackend(extraFeatures: ["sync.delta", "daemon.health", "split.set_ratio"])
        let store = ModelStore(backend: fake)
        try await store.start()
        defer { store.stop() }

        let ws1 = try await fake.createWorkspace(name: "Alpha")
        let ws2 = try await fake.createWorkspace(name: "Beta")
        let split = try await fake.split(ws1.pane, direction: .right)
        try await Task.sleep(nanoseconds: 50_000_000)

        // Focus ws1 via shared focus (emits focus.changed on sync.delta fake).
        try await store.focus(.workspace(ws1.workspace))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.state.focus.workspace, ws1.workspace)

        // Decoupled client_only focus on ws2 MUST NOT mutate shared store.state.focus!
        let resolved = try await store.focus(.workspace(ws2.workspace), clientOnly: true)
        XCTAssertEqual(resolved?.workspace, ws2.workspace)
        XCTAssertEqual(resolved?.pane, ws2.pane)
        XCTAssertEqual(fake.clientOnlyFocusCalls, [.workspace(ws2.workspace)])
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(store.state.focus.workspace, ws1.workspace, "client_only focus must not hijack shared focus")

        // setRatio emits layout.delta and updates split ratio in place.
        try await fake.setRatio(split.split, ratio: 0.65)
        try await Task.sleep(nanoseconds: 50_000_000)
        if case let .split(id, _, ratio, _, _) = store.state.workspace(ws1.workspace)?.tabs.first?.layout {
            XCTAssertEqual(id, split.split)
            XCTAssertEqual(ratio, 0.65, accuracy: 0.001)
        } else {
            XCTFail("expected split layout")
        }

        // daemon.health RPC populates store.health.
        let customHealth = DaemonHealth(
            version: "0.1.36",
            buildId: "0.1.36-test",
            uptimeSecs: 900,
            panes: 3,
            clients: 2,
            serveRssBytes: 15_000_000,
            holderRssBytes: 7_000_000,
            pushDevices: 1,
            rewriteHealth: .init(state: .ok, at: 1_700_000_000)
        )
        fake.setDaemonHealth(customHealth)
        let fetched = try await store.loadHealth()
        XCTAssertEqual(fetched, customHealth)
        XCTAssertEqual(store.health, customHealth)
    }

    @MainActor
    func testModelStoreMultiSinkFanoutForMultiWindowPanes() {
        final class RecordingSink: PaneDataSink {
            var outputs: [Data] = []
            func paneSubscribed(_ subscription: Subscription) {}
            func paneOutput(seq: UInt64, bytes: Data) { outputs.append(bytes) }
            func paneSnapshot(seq: UInt64, cols: Int, rows: Int, bytes: Data) {}
            func paneResized(cols: Int, rows: Int, seq: UInt64) {}
            func paneResync() {}
            func paneReset() {}
        }

        let store = ModelStore(backend: FakeBackend())
        let s1 = RecordingSink()
        let s2 = RecordingSink()
        store.register(s1, for: 42)
        store.register(s2, for: 42)

        store.apply(.output(42, seq: 0, bytes: Data("hello".utf8)))
        XCTAssertEqual(s1.outputs, [Data("hello".utf8)])
        XCTAssertEqual(s2.outputs, [Data("hello".utf8)])

        // Unregistering one window's sink keeps the other window receiving output.
        store.unregister(s1, for: 42)
        store.apply(.output(42, seq: 5, bytes: Data(" world".utf8)))
        XCTAssertEqual(s1.outputs.count, 1)
        XCTAssertEqual(s2.outputs.count, 2)
    }

    @MainActor
    func testModelStoreSubscriptionRefCountAcrossMultipleSinks() {
        final class DummySink: PaneDataSink {
            func paneSubscribed(_ subscription: Subscription) {}
            func paneOutput(seq: UInt64, bytes: Data) {}
            func paneSnapshot(seq: UInt64, cols: Int, rows: Int, bytes: Data) {}
            func paneResized(cols: Int, rows: Int, seq: UInt64) {}
            func paneResync() {}
            func paneReset() {}
        }

        let store = ModelStore(backend: FakeBackend())
        let a = DummySink()
        let b = DummySink()

        XCTAssertEqual(store.activeSubscriberCount(for: 7), 0)
        store.beginSubscription(for: 7, by: a)
        store.beginSubscription(for: 7, by: b)
        XCTAssertEqual(store.activeSubscriberCount(for: 7), 2)

        // First window leaving MUST NOT trigger backend.unsubscribe while another window still views pane 7.
        XCTAssertFalse(store.endSubscription(for: 7, by: a))
        XCTAssertEqual(store.activeSubscriberCount(for: 7), 1)

        // Second (last) window leaving MUST signal backend.unsubscribe.
        XCTAssertTrue(store.endSubscription(for: 7, by: b))
        XCTAssertEqual(store.activeSubscriberCount(for: 7), 0)
    }

    // MARK: 4. PairingInvite & MachineProfile Codec + Security Validation

    func testPairingInviteURLAndJSONRoundTrip() throws {
        let fp = "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU"
        let profile = MachineProfile(host: "devbox.example.net", port: 2222, user: "dev", label: "Dev Box", hostKeyFingerprint: fp)
        let invite = try PairingInvite(profile: profile)

        let url = try invite.url()
        XCTAssertEqual(url.scheme, "clotho")
        XCTAssertEqual(url.host, "pair")
        let fromURL = try PairingInvite(url: url)
        XCTAssertEqual(fromURL, invite)
        XCTAssertEqual(try PairingInvite(string: url.absoluteString), invite)

        let json = try invite.jsonString()
        let fromJSON = try PairingInvite(jsonString: json)
        XCTAssertEqual(fromJSON, invite)
        XCTAssertEqual(try PairingInvite(string: json), invite)

        XCTAssertEqual(profile.sshTarget, "dev@devbox.example.net:2222")
        XCTAssertEqual(invite.summaryItems.count, 5)
    }

    func testPairingInviteDefaultPortOmittedAndParsed() throws {
        let profile = MachineProfile(host: "build-01.lan", user: "builder", label: "Build Mac")
        let invite = try PairingInvite(profile: profile)
        let url = try invite.url()
        XCTAssertFalse(url.absoluteString.contains("port="))
        let parsed = try PairingInvite(url: url)
        XCTAssertEqual(parsed.profile.port, 22)
        XCTAssertEqual(profile.sshTarget, "builder@build-01.lan")
    }

    func testPairingInviteRejectsSecretsInjectionAndInvalidFields() {
        // Forbidden secret parameters in URL or JSON must always be rejected.
        let secretURL = URL(string: "clotho://pair?v=1&host=devbox.lan&user=dev&label=Dev&private_key=abc")!
        XCTAssertThrowsError(try PairingInvite(url: secretURL)) { error in
            XCTAssertEqual(error as? PairingError, .forbiddenSecretField("private_key"))
        }
        let secretJSON = #"{"v":1,"host":"devbox.lan","user":"dev","label":"Dev","token":"secret-123"}"#
        XCTAssertThrowsError(try PairingInvite(jsonString: secretJSON)) { error in
            XCTAssertEqual(error as? PairingError, .forbiddenSecretField("token"))
        }

        // Wrong scheme / host / version.
        XCTAssertThrowsError(try PairingInvite(url: URL(string: "https://pair?host=devbox.lan&user=dev")!))
        XCTAssertThrowsError(try PairingInvite(url: URL(string: "clotho://exec?host=devbox.lan&user=dev")!))
        XCTAssertThrowsError(try PairingInvite(url: URL(string: "clotho://pair?v=99&host=devbox.lan&user=dev")!))

        // Host starting with '-' (SSH option injection) or containing spaces/shell metachars or bidi override.
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "-oProxyCommand=evil", user: "dev", label: "Bad")))
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "host;rm -rf /", user: "dev", label: "Bad")))
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "devbox\u{202E}.lan", user: "dev", label: "Bad")))

        // Bad port / bad user / bad fingerprint.
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "devbox.lan", port: 0, user: "dev", label: "Bad")))
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "devbox.lan", port: 70000, user: "dev", label: "Bad")))
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "devbox.lan", user: "-bad", label: "Bad")))
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "devbox.lan", user: "dev", label: "Bad", hostKeyFingerprint: "MD5:not-sha256")))
        XCTAssertThrowsError(try PairingInvite(profile: MachineProfile(host: "devbox.lan", user: "dev", label: "Bad", hostKeyFingerprint: "SHA256:tooshort")))
    }

    func testParseSSHTarget() {
        let a = PairingInvite.parseSSHTarget("dev@box.example.net:2222", defaultUser: "me")
        XCTAssertEqual(a.user, "dev")
        XCTAssertEqual(a.host, "box.example.net")
        XCTAssertEqual(a.port, 2222)

        let b = PairingInvite.parseSSHTarget("devbox", defaultUser: "me")
        XCTAssertEqual(b.user, "me")
        XCTAssertEqual(b.host, "devbox")
        XCTAssertEqual(b.port, 22)

        let c = PairingInvite.parseSSHTarget("ops@[::1]:2200", defaultUser: "me")
        XCTAssertEqual(c.user, "ops")
        XCTAssertEqual(c.host, "::1")
        XCTAssertEqual(c.port, 2200)
    }
}

/// Live integration tests against a real `clothod` 0.1.36+ binary (`sync.delta`, `daemon.health`, `snapshot.zstd`).
/// Skipped when `CLOTHOD_BIN` (or `clothod/target/debug/clothod`) isn't built or lacks Phase 3 features.
final class Phase3DaemonTests: XCTestCase {
    var clothod: String!
    var runtimeDir: String!

    override func setUpWithError() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let binary = ProcessInfo.processInfo.environment["CLOTHOD_BIN"]
            ?? package.deletingLastPathComponent().appendingPathComponent("clothod/target/debug/clothod").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "clothod isn't built")
        clothod = binary
        let prefix = ProcessInfo.processInfo.environment["CLOTHOKIT_RUNTIME_PREFIX"] ?? "/tmp/ckt-"
        runtimeDir = "\(prefix)p3-\(getpid())-\(UUID().uuidString.prefix(6))"
    }

    override func tearDown() {
        if let clothod, let runtimeDir {
            TestClothod.shutdown(clothod, runtimeDir: runtimeDir)
            try? FileManager.default.removeItem(atPath: runtimeDir)
        }
    }

    private func makeBackend(name: String, startDaemon: Bool) -> ClothodBackend {
        let bin = clothod!
        let dir = runtimeDir!
        var starter: (@Sendable () throws -> Void)? = nil
        if startDaemon {
            starter = {
                _ = try TestClothod.run(
                    bin, ["start"], runtimeDir: dir,
                    environment: ["CLOTHOD_EPHEMERAL": "60", "CLOTHOD_CONFIG": dir + "/config.toml"]
                )
            }
        }
        return ClothodBackend(configuration: .init(
            socketPath: ClothodBackend.defaultSocketPath(runtimeDir: dir),
            clientName: name,
            startDaemon: starter
        ))
    }

    @MainActor
    private func waitFor(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    func testLiveDaemonHealthAndSyncDeltaEvents() async throws {
        let backendA = makeBackend(name: "clothokit-p3-store", startDaemon: true)
        let store = ModelStore(backend: backendA)
        try await store.start()
        defer { store.stop() }

        try await waitFor("hello from clothod") { store.hello != nil }
        let hello = try XCTUnwrap(store.hello)
        try XCTSkipUnless(
            hello.features.contains(.syncDelta) && hello.features.contains(.daemonHealth),
            "this clothod predates Phase 3 (sync.delta / daemon.health)"
        )
        XCTAssertTrue(hello.features.contains(.snapshotZstd))

        // Second client observing raw events to prove `focus.changed` and `layout.delta` wire events.
        let backendB = makeBackend(name: "clothokit-p3-observer", startDaemon: false)
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backendB.events { collector.add(event) } }
        defer { backendB.stop(); reader.cancel() }
        try await backendB.start()

        let spawn = SpawnOptions(command: ["/bin/sh"], cwd: "/tmp", cols: 80, rows: 24)
        let ws1 = try await backendA.createWorkspace(name: "Alpha", spawn: spawn)
        let ws2 = try await backendA.createWorkspace(name: "Beta", spawn: spawn)
        let split = try await backendA.split(ws1.pane, direction: .right, spawn: spawn)
        try await waitFor("workspaces in ModelStore") {
            store.state.workspace(ws1.workspace) != nil && store.state.workspace(ws2.workspace) != nil
        }

        // 1. daemon.health telemetry returns live counts and memory stats.
        let health = try await store.loadHealth()
        XCTAssertEqual(health.version, hello.version)
        XCTAssertGreaterThanOrEqual(health.panes, 3)
        XCTAssertGreaterThanOrEqual(health.clients, 2)
        XCTAssertNotNil(health.serveRssBytes)
        XCTAssertEqual(store.health, health)

        // 2. Shared focus emits `focus.changed` to sync.delta observer and updates ModelStore.
        try await store.focus(.workspace(ws1.workspace))
        try await waitFor("focus.changed event for ws1") {
            collector.all.contains { event in
                if case let .focusChanged(_, focus) = event { return focus.workspace == ws1.workspace }
                return false
            }
        }
        try await waitFor("store shared focus on ws1") {
            store.state.focus.workspace == ws1.workspace
        }

        // 3. Decoupled `focus {client_only: true}` returns ws2's Focus WITHOUT changing shared focus or emitting focus.changed for ws2.
        let beforeFocusEvents = collector.all.filter {
            if case .focusChanged = $0 { return true }
            return false
        }.count
        let decoupled = try await store.focus(.workspace(ws2.workspace), clientOnly: true)
        XCTAssertEqual(decoupled?.workspace, ws2.workspace)
        XCTAssertEqual(decoupled?.pane, ws2.pane)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(store.state.focus.workspace, ws1.workspace, "client_only focus must not mutate shared focus")
        let afterFocusEvents = collector.all.filter {
            if case .focusChanged = $0 { return true }
            return false
        }.count
        XCTAssertEqual(afterFocusEvents, beforeFocusEvents, "client_only focus must not broadcast focus.changed")

        // 4. `split.set_ratio` emits `layout.delta` and updates ModelStore layout in place.
        try await backendA.setRatio(split.split, ratio: 0.68)
        try await waitFor("layout.delta event for split") {
            collector.all.contains { event in
                if case let .layoutDelta(_, ws, tab, layout) = event,
                   ws == ws1.workspace, tab == ws1.tab,
                   case let .split(id, _, ratio, _, _) = layout {
                    return id == split.split && abs(ratio - 0.68) < 0.01
                }
                return false
            }
        }
        try await waitFor("store layout updated in place") {
            if case let .split(id, _, ratio, _, _) = store.state.workspace(ws1.workspace)?.tabs.first?.layout {
                return id == split.split && abs(ratio - 0.68) < 0.01
            }
            return false
        }
    }
}
