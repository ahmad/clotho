import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

/// Phase 3 Mac tests:
/// - Multi-window workspaces & dedicated Overview window (`MainWindowController`, `⇧⌘N`, native full screen)
/// - Semantic terminal links (`TerminalLinkDetector`, strict `http`/`https` allowlist, `file:line:col`, live `PaneTerminalView`)
/// - Live `daemon.health` telemetry in Settings › Machines + CoreImage QR Pairing sheet (`PairingSheet`)
@MainActor
final class Phase3MacTests: XCTestCase {
    private var savedFullScreenStyle: Any?

    override func setUp() {
        _ = NSApplication.shared
        savedFullScreenStyle = UserDefaults.standard.object(forKey: FullScreenStyle.defaultsKey)
    }

    override func tearDown() {
        if let savedFullScreenStyle {
            UserDefaults.standard.set(savedFullScreenStyle, forKey: FullScreenStyle.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: FullScreenStyle.defaultsKey)
        }
    }

    // MARK: 1. Multi-Window Workspaces, Overview Window & Native Full Screen

    func testMultiWindowWorkspaceOverviewAndNativeFullScreen() async throws {
        // Verify ⇧⌘N shortcut exists in File menu.
        let newWinShortcut = try XCTUnwrap(AppDelegate.shortcuts.first { $0.menu == "File" && $0.title == "New Window" })
        XCTAssertEqual(newWinShortcut.displayKeys, "⇧⌘N")
        XCTAssertEqual(newWinShortcut.menuKey.0, "N")
        XCTAssertEqual(newWinShortcut.menuKey.1, .command)

        let saved = ChangesFixture.prepare(features: "sync.delta,daemon.health,pane.keys")
        defer { ChangesFixture.restore(saved) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("initial workspace") { app.store.focusedWorkspace != nil }

        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let ws1 = try XCTUnwrap(app.store.focusedWorkspace?.id)
        let created2 = try await fake.createWorkspace(name: "Secondary WS")
        try await ChangesFixture.wait("second workspace") { app.store.state.workspace(created2.workspace) != nil }
        try await app.store.focus(.workspace(ws1))
        try await ChangesFixture.wait("ws1 focused") { app.store.state.focus.workspace == ws1 }

        // Open ws2 in an independent secondary window; primary window must stay on ws1.
        let wsController = app.openWorkspaceInNewWindow(machine: AppDelegate.localKey, workspace: created2.workspace)
        XCTAssertEqual(app.secondaryWindows.count, 1)
        XCTAssertEqual(wsController.mode, .workspace(machine: AppDelegate.localKey, workspace: created2.workspace))
        XCTAssertTrue(wsController.window?.title.contains("Secondary WS") == true)
        XCTAssertEqual(app.store.state.focus.workspace, ws1, "secondary window must not hijack primary workspace focus")
        XCTAssertNotNil(wsController.paneHosts[PaneKey(machine: AppDelegate.localKey, pane: created2.pane)])

        // Open a dedicated Overview window on top of that.
        let overviewController = app.openOverviewInNewWindow()
        XCTAssertEqual(app.secondaryWindows.count, 2)
        XCTAssertEqual(overviewController.mode, .overview)
        XCTAssertTrue(overviewController.window?.title.contains("Overview") == true)

        // Closing secondary windows removes them and cleans up pane hosts.
        wsController.closeThisWindow()
        overviewController.closeThisWindow()
        XCTAssertTrue(app.secondaryWindows.isEmpty)
        XCTAssertTrue(wsController.paneHosts.isEmpty)

        // FullScreenStyle switches collectionBehavior cleanly on BOTH primary and secondary windows.
        let fsController = app.openWorkspaceInNewWindow(machine: AppDelegate.localKey, workspace: created2.workspace)
        defer { fsController.closeThisWindow() }
        app.setFullScreenStyle(.native)
        XCTAssertEqual(FullScreenStyle.current, .native)
        XCTAssertTrue(app.window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertTrue(fsController.window?.collectionBehavior.contains(.fullScreenPrimary) == true)
        app.setFullScreenStyle(.notchFill)
        XCTAssertEqual(FullScreenStyle.current, .notchFill)
        XCTAssertTrue(app.window.collectionBehavior.contains(.fullScreenNone))
        XCTAssertTrue(fsController.window?.collectionBehavior.contains(.fullScreenNone) == true)
    }

    func testMultiWindowSubscriptionRefCountingKeepsOtherWindowLive() async throws {
        let fake = FakeBackend()
        let store = ModelStore(backend: fake)
        try await store.start()
        defer { store.stop() }

        let created = try await fake.createWorkspace(name: "Shared")
        try await ChangesFixture.wait("pane in model") { store.state.pane(created.pane) != nil }
        let pane = try XCTUnwrap(store.state.pane(created.pane))
        let font = AppDelegate.terminalFont(size: 13)

        let hostA = PaneHostView(pane: pane, store: store, font: font)
        let hostB = PaneHostView(pane: pane, store: store, font: font)
        hostA.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        hostB.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        hostA.subscribe()
        hostB.subscribe()
        XCTAssertEqual(store.activeSubscriberCount(for: pane.id), 2)

        // Detaching / unsubscribing hostB MUST NOT unsubscribe the pane on the backend while hostA stays live.
        hostB.detach()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.activeSubscriberCount(for: pane.id), 1)
        XCTAssertTrue(fake.unsubscribedPanes.isEmpty, "backend.unsubscribe must wait until the last subscriber leaves")

        // Detaching the final host MUST unsubscribe cleanly so no server subscription leaks.
        hostA.detach()
        try await ChangesFixture.wait("backend unsubscribed after last host detached") {
            fake.unsubscribedPanes == [pane.id]
        }
        XCTAssertEqual(store.activeSubscriberCount(for: pane.id), 0)
    }

    func testSecondaryWindowsWireAskBarDecisionsAndOverviewQuickLook() async throws {
        let saved = ChangesFixture.prepare(features: "sync.delta,agent.decide,pane.keys,agents,peek")
        defer { ChangesFixture.restore(saved) }
        let savedSeen = AppDelegate.windowIsSeen
        AppDelegate.windowIsSeen = { _ in true }
        defer { AppDelegate.windowIsSeen = savedSeen }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("initial workspace") { app.store.focusedWorkspace != nil }

        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        let created = try await fake.createWorkspace(name: "Agent WS")
        try await ChangesFixture.wait("agent ws in store") { app.store.state.workspace(created.workspace) != nil }

        let req = PermissionRequest(id: "req-sec-1", tool: "Bash", summary: "swift test")
        let agent = AgentInfo(
            kind: "claude",
            state: .waiting,
            message: "Run swift test?",
            since: Date().timeIntervalSince1970,
            attention: true,
            requests: [req],
            needsUser: true,
            tier: .action
        )
        fake.setAgent(created.pane, agent)
        try await ChangesFixture.wait("agent state synced") {
            app.store.state.pane(created.pane)?.agent?.requests?.first?.id == "req-sec-1"
        }

        // Secondary Workspace window must wire AskBar onDecide / onChoose / header.onResolve.
        let wsController = app.openWorkspaceInNewWindow(machine: AppDelegate.localKey, workspace: created.workspace)
        defer { wsController.closeThisWindow() }
        let paneKey = PaneKey(machine: AppDelegate.localKey, pane: created.pane)
        let host = try XCTUnwrap(wsController.paneHosts[paneKey])
        XCTAssertNotNil(host.onDecide)
        XCTAssertNotNil(host.onChoose)
        XCTAssertNotNil(host.header.onResolve)
        XCTAssertNotNil(host.onShowChanges)
        host.onDecide?("req-sec-1", .allow, nil)
        try await ChangesFixture.wait("secondary window AskBar decision forwarded") {
            fake.decisions.contains { $0.pane == created.pane && $0.request == "req-sec-1" && $0.decision == .allow }
        }

        // Secondary Overview window must wire Quick Look drawer + open changed file + live onPeek while primary Overview is closed.
        let ovController = app.openOverviewInNewWindow()
        defer { ovController.closeThisWindow() }
        XCTAssertFalse(app.isOverviewShown)
        XCTAssertTrue(app.hasAnyOverviewShown)
        XCTAssertNotNil(ovController.overviewView.onQuickLookChange)
        XCTAssertNotNil(ovController.overviewView.quickLookDrawer.onOpenChangedFile)
        XCTAssertNotNil(ovController.overviewView.onOpenBeside)
        ovController.overviewView.openQuickLook(for: paneKey)
        XCTAssertEqual(ovController.overviewView.quickLookDrawer.currentDetail?.card.key, paneKey)
        // Verify live onPeek reaches secondary Overview while primary Overview is hidden.
        try await ChangesFixture.wait("secondary overview peek subscribed") {
            app.overviewPeeks[AppDelegate.localKey]?.panes.contains(created.pane) == true
        }
        app.store.onPeek?(created.pane, ["compiling Clotho..."])
        XCTAssertEqual(ovController.overviewView.quickLookDrawer.currentDetail?.peekLines, ["compiling Clotho..."])
        // Closing primary Overview while secondary Overview is open must preserve secondary peeks.
        app.showOverview()
        app.closeOverview()
        XCTAssertTrue(app.hasAnyOverviewShown)
        XCTAssertTrue(app.overviewPeeks[AppDelegate.localKey]?.panes.contains(created.pane) == true)
        app.store.onPeek?(created.pane, ["compiling Clotho... done"])
        XCTAssertEqual(ovController.overviewView.quickLookDrawer.currentDetail?.peekLines, ["compiling Clotho... done"])
    }

    // MARK: 2. Semantic Terminal Links (URL & file:line:col + strict scheme safety)

    func testSemanticTerminalLinkDetectorSafetyAndParsing() throws {
        // 1. Safe http/https URLs with balanced parens and trailing punctuation trimming.
        let line1 = "See (https://en.wikipedia.org/wiki/Swift_(programming_language)), and http://localhost:8080/health."
        let matches1 = TerminalLinkDetector.allMatches(in: line1)
        XCTAssertEqual(matches1.count, 2)
        if case let .webURL(u1) = matches1[0].target {
            XCTAssertEqual(u1.absoluteString, "https://en.wikipedia.org/wiki/Swift_(programming_language)")
        } else {
            XCTFail("expected https webURL")
        }
        if case let .webURL(u2) = matches1[1].target {
            XCTAssertEqual(u2.absoluteString, "http://localhost:8080/health")
        } else {
            XCTFail("expected http webURL")
        }

        // 2. Dangerous / non-http(s) schemes MUST be strictly rejected.
        let dangerous = [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "ssh://evil.example.net/shell",
            "data:text/html,<script>alert(1)</script>",
            "applescript://com.apple.scripteditor",
            "smb://fileserver.lan/share",
            "mailto:dev@example.com",
            "vbscript:msgbox(1)",
        ]
        for bad in dangerous {
            XCTAssertTrue(TerminalLinkDetector.allMatches(in: bad).isEmpty, "must reject dangerous scheme: \(bad)")
        }

        // 3. file:line:col, file:line, file(line,col), file#L42, relative/tilde/absolute paths.
        let line2 = "error: src/main.rs:42:10 and ./mac/Sources/Clotho/PaneView.swift:120 and ~/notes/todo.md#L7 and Makefile:5"
        let matches2 = TerminalLinkDetector.allMatches(in: line2)
        XCTAssertEqual(matches2.map(\.target), [
            .file(path: "src/main.rs", line: 42, column: 10),
            .file(path: "./mac/Sources/Clotho/PaneView.swift", line: 120, column: nil),
            .file(path: "~/notes/todo.md", line: 7, column: nil),
            .file(path: "Makefile", line: 5, column: nil),
        ])

        let mParen = TerminalLinkDetector.allMatches(in: "at /tmp/foo/bar.ts(18,4)")
        XCTAssertEqual(mParen.map(\.target), [.file(path: "/tmp/foo/bar.ts", line: 18, column: 4)])

        // 4. Non-files like timestamps and version strings must not false-positive.
        XCTAssertTrue(TerminalLinkDetector.allMatches(in: "12:34:56 version 0.1.36 done").isEmpty)

        // 5. C1 controls and Trojan Source bidi overrides MUST be strictly rejected in URLs, file paths, and resolvePath.
        let spoofedTokens = [
            "https://example.com/\u{202E}txt.exe",
            "https://example.com/\u{2066}safe\u{2069}",
            "https://example.com/a\u{0085}b",
            "https://example.com/a\u{009B}31m",
            "src/main\u{202E}gpj.swift:10",
            "src/file\u{200F}.swift:4",
            "src/file\u{061C}.rs:1",
            "src/file\u{0085}.swift",
        ]
        for spoof in spoofedTokens {
            XCTAssertTrue(TerminalLinkDetector.allMatches(in: spoof).isEmpty, "must reject C1/bidi token: \(spoof)")
        }
        XCTAssertNil(TerminalLinkDetector.resolvePath("src/bad\u{202E}.swift", cwd: "/tmp", home: "/Users/dev", repoRoot: nil))
        XCTAssertNil(TerminalLinkDetector.resolvePath("src/bad\u{009B}.swift", cwd: "/tmp", home: "/Users/dev", repoRoot: nil))

        // 6. Path resolution with cwd, home, repoRoot, and control-char rejection.
        XCTAssertEqual(
            TerminalLinkDetector.resolvePath("~/src/app.swift", cwd: "/tmp", home: "/Users/dev", repoRoot: nil),
            "/Users/dev/src/app.swift"
        )
        XCTAssertEqual(
            TerminalLinkDetector.resolvePath("src/../src/main.rs", cwd: "/Users/dev/repo", home: "/Users/dev", repoRoot: nil),
            "/Users/dev/repo/src/main.rs"
        )
        XCTAssertNil(TerminalLinkDetector.resolvePath("bad\u{0000}path.swift", cwd: "/tmp", home: "/Users/dev", repoRoot: nil))
    }

    func testPaneTerminalViewReadsVisibleRowAndDetectsSemanticLink() throws {
        let store = ModelStore(backend: FakeBackend())
        let pane = Pane(id: 1, cols: 80, rows: 10)
        let host = PaneHostView(pane: pane, store: store, font: AppDelegate.terminalFont(size: 13))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        host.layoutSubtreeIfNeeded()

        host.terminal.feedFromBackend(Data("open https://example.com/guide or src/main.rs:99:3\r\n".utf8))
        let rowData = try XCTUnwrap(host.terminal.visibleRowText(row: 0))
        XCTAssertTrue(rowData.text.contains("https://example.com/guide"))
        XCTAssertTrue(rowData.text.contains("src/main.rs:99:3"))

        let urlMatch = try XCTUnwrap(TerminalLinkDetector.detect(in: rowData.text, at: 10))
        XCTAssertEqual(urlMatch.target, .webURL(URL(string: "https://example.com/guide")!))
        let fileCol = try XCTUnwrap(rowData.text.range(of: "src/main.rs")?.lowerBound)
        let fileOffset = rowData.text.distance(from: rowData.text.startIndex, to: fileCol)
        let fileMatch = try XCTUnwrap(TerminalLinkDetector.detect(in: rowData.text, at: fileOffset))
        XCTAssertEqual(fileMatch.target, .file(path: "src/main.rs", line: 99, column: 3))
    }

    // MARK: 3. Live daemon.health Telemetry & QR Pairing Sheet

    func testDaemonHealthFormatterAndSettingsMachinesRow() async throws {
        let health = DaemonHealth(
            version: "0.1.36",
            buildId: "0.1.36-abc",
            uptimeSecs: 7380, // 2h 3m
            panes: 5,
            clients: 2,
            serveRssBytes: 18_874_368,
            holderRssBytes: 9_437_184,
            pushDevices: 1,
            rewriteHealth: .init(state: .ok, at: 1_700_000_000)
        )
        let summary = DaemonHealthFormatter.summary(for: health)
        XCTAssertTrue(summary.contains("v0.1.36"))
        XCTAssertTrue(summary.contains("up 2h 3m"))
        XCTAssertTrue(summary.contains("5 panes"))
        XCTAssertTrue(summary.contains("2 clients"))
        XCTAssertTrue(summary.contains("serve /"))
        XCTAssertTrue(summary.contains("holder"))
        XCTAssertTrue(summary.contains("Rewrite OK"))

        let saved = ChangesFixture.prepare(features: "daemon.health,settings,alerts")
        defer { ChangesFixture.restore(saved) }
        let app = ChangesFixture.launch()
        defer { ChangesFixture.quit(app) }
        try await ChangesFixture.wait("hello with daemon.health") { app.store.hello?.features.contains(.daemonHealth) == true }
        let fake = try XCTUnwrap(app.store.backend as? FakeBackend)
        fake.setDaemonHealth(health)

        app.showMachineManager(nil)
        let settings = try XCTUnwrap(app.settingsWindow)
        defer { settings.window?.close() }
        try await ChangesFixture.wait("health row loaded") {
            settings.machines.healthRow?.captionLabel?.stringValue == summary
        }
        XCTAssertEqual(settings.machines.healthRow?.titleLabel.stringValue, "Daemon health")
        XCTAssertEqual(settings.machines.pairButton.title, "Pair iPhone via QR…")
    }

    func testPairingSheetGeneratesNonSecretQRAndValidatesFields() throws {
        let fp = "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU"
        let profile = MachineProfile(host: "devbox.example.net", port: 2222, user: "dev", label: "Dev Box", hostKeyFingerprint: fp)
        let sheet = PairingSheet(profile: profile)
        defer { sheet.close() }

        XCTAssertNotNil(sheet.currentInvite)
        XCTAssertNotNil(sheet.qrImageView.image, "CoreImage CIQRCodeGenerator produces a QR image")
        XCTAssertTrue(sheet.copyLinkButton.isEnabled)
        XCTAssertTrue(sheet.statusLabel.isHidden)
        XCTAssertTrue(sheet.sharedSummaryLabel.stringValue.contains("devbox.example.net"))
        XCTAssertTrue(sheet.sharedSummaryLabel.stringValue.contains("2222"))

        var copied: String?
        sheet.copyToPasteboard = { copied = $0 }
        sheet.copyLinkClicked()
        let copiedStr = try XCTUnwrap(copied)
        let roundTripped = try PairingInvite(string: copiedStr)
        XCTAssertEqual(roundTripped.profile, profile)
        XCTAssertFalse(copiedStr.contains("private_key"))
        XCTAssertFalse(copiedStr.contains("token"))

        // Invalid host (SSH option injection) must fail validation and clear QR.
        sheet.hostField.stringValue = "-oProxyCommand=evil"
        sheet.regenerateQR()
        XCTAssertNil(sheet.currentInvite)
        XCTAssertNil(sheet.qrImageView.image)
        XCTAssertFalse(sheet.copyLinkButton.isEnabled)
        XCTAssertFalse(sheet.statusLabel.isHidden)

        // Restoring valid host regenerates QR cleanly.
        sheet.hostField.stringValue = "devbox.example.net"
        sheet.regenerateQR()
        XCTAssertNotNil(sheet.currentInvite)
        XCTAssertNotNil(sheet.qrImageView.image)
        XCTAssertTrue(sheet.copyLinkButton.isEnabled)
    }
}
