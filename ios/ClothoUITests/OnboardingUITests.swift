import CryptoKit
import XCTest

/// The welcome guide from a clean app state (`-CleanState YES`: no machines, keys or trusted host keys), against
/// the local test sshd (scripts/ssh-test-server.sh) on this Mac, with the test install dirs. Runs a key the
/// server doesn't know yet first, to see the readable error, then adds it to the sshd's authorized_keys the way
/// the user would run the copied command.
final class OnboardingUITests: XCTestCase {
    private let sshd = "/tmp/clotho-ios-sshtest"

    override func tearDownWithError() throws {
        // Back to the integration tests' own key only.
        let client = sshd + "/client.pub"
        if FileManager.default.fileExists(atPath: client) {
            try? FileManager.default.removeItem(atPath: sshd + "/authorized_keys")
            try? FileManager.default.copyItem(atPath: client, toPath: sshd + "/authorized_keys")
        }
    }

    private func read(_ name: String) -> String? {
        (try? String(contentsOfFile: "\(sshd)/\(name)", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Waits for what a launch or a step brings, generously: a busy build host (other agents' builds and tests)
    /// can take many seconds to launch the app, and that shouldn't fail these tests.
    private let launch: TimeInterval = 30

    func testGuideSetsUpAMachineFromCleanState() throws {
        guard let user = read("user"), let hostKey = read("host_ed25519.pub") else { throw XCTSkip("no SSH test server") }
        let app = XCUIApplication()
        // A run that failed before its cleanup left "Guide test" in the simulator, with its test clothod on this
        // Mac and its row in every later test's Settings: remove both first. (The clean start below forgets the
        // machine, but not its clothod.)
        app.launchArguments = ["-UITesting"]
        app.launch()
        if app.navigationBars["Machines"].waitForExistence(timeout: launch) { _ = removeGuideMachine(app) }
        app.terminate()
        app.launchArguments = ["-UITesting", "-CleanState", "YES"]
        app.launch()

        // Screen 1: the machine, and the key (made silently: a clean state has none).
        XCTAssertTrue(guideShows(app), "no guide on a clean start")
        let host = app.textFields["Host"]
        XCTAssertTrue(host.waitForExistence(timeout: launch))
        let next = app.buttons["Continue"]
        XCTAssertFalse(next.isEnabled, "continues without a host")
        let publicKey = app.staticTexts["publicKey"]
        XCTAssertTrue(publicKey.waitForExistence(timeout: launch), "no key made")
        XCTAssertTrue(publicKey.label.hasPrefix("ssh-ed25519 "), publicKey.label)
        XCTAssertTrue(app.buttons["Copy Command"].exists)
        host.tap(); host.typeText("127.0.0.1")
        app.textFields["User"].tap(); app.textFields["User"].typeText(user)
        let port = app.textFields["Port"]
        port.tap(); port.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue + "2222")
        app.textFields["Name"].tap(); app.textFields["Name"].typeText("Guide test")
        attach(app, "add a machine")
        next.tap()

        // Screen 2: the host key, shown before it's trusted, matches the sshd's.
        XCTAssertTrue(app.descendants(matching: .any)["checkList"].waitForExistence(timeout: launch))
        let fingerprint = app.staticTexts["hostKeyFingerprint"]
        XCTAssertTrue(fingerprint.waitForExistence(timeout: launch), "no host key")
        XCTAssertEqual(fingerprint.label, Self.fingerprint(hostKey))
        attach(app, "host key")
        app.buttons["trustHostKey"].tap()

        // The server doesn't know the key yet: a readable error, with the key to add again.
        let error = app.descendants(matching: .any)["onboardingError"]
        XCTAssertTrue(error.waitForExistence(timeout: launch), "no login error")
        XCTAssertTrue(error.label.contains("didn't accept the key"), error.label)
        attach(app, "key rejected")
        let line = app.staticTexts["publicKey"].label
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: sshd + "/authorized_keys"))
        handle.seekToEndOfFile()
        handle.write(Data("\n\(line)\n".utf8))
        try handle.close()
        app.buttons["Try Again"].tap()
        // Logging in and installing go on by themselves once each works (each shows its check briefly), so
        // the next stop is screen 3. An error on the way would stop there instead.
        let open = app.buttons["openMachine"]
        let stopped = app.descendants(matching: .any)["onboardingError"]
        XCTAssertTrue(open.waitForExistence(timeout: 120), stopped.exists ? "stopped: \(stopped.label)" : "never reached the end")
        attach(app, "ready")
        open.tap()
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        attach(app, "machine open")

        // Seen once: a relaunch goes straight to the machines, and the ? button reopens the guide.
        app.terminate()
        app.launchArguments = ["-UITesting", "-CleanState", "NO"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Machines"].waitForExistence(timeout: launch))
        // Its section is below Local Mac (dev)'s Workspaces, and the list builds rows only once shown.
        let saved = app.staticTexts["Guide test"]
        scrollMachines(app) { saved.exists }
        XCTAssertTrue(saved.waitForExistence(timeout: launch), "the machine wasn't saved")
        XCTAssertFalse(app.staticTexts["Welcome to Clotho"].exists)
        // The guide again, from Settings.
        app.showTab("Settings")
        let guide = app.buttons["Welcome Guide"]
        for _ in 0..<6 where !(guide.exists && guide.isHittable) { app.swipeUp() }
        guide.tap()
        XCTAssertTrue(app.staticTexts["Welcome to Clotho"].waitForExistence(timeout: launch))
        app.buttons["onboardingSkip"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: launch))
        app.showTab("Machines")

        // Remove the test clothod from this Mac (cleanup-dev.sh would too), and the machine from the app.
        XCTAssertTrue(removeGuideMachine(app), "no Guide test machine on Machines to remove")
    }

    /// Removes the "Guide test" machine, if Machines (which must be showing) lists it: its header's menu has
    /// Disconnect, which removes the test clothod from this Mac, and Delete, which forgets the machine. The list
    /// builds rows only once shown, so it is scrolled to the machine first. Returns whether it was there.
    private func removeGuideMachine(_ app: XCUIApplication) -> Bool {
        let menu = app.buttons["Guide test menu"]
        let onScreen = { menu.exists && menu.isHittable }
        _ = menu.waitForExistence(timeout: 3)
        scrollMachines(app, until: onScreen)
        guard onScreen() else { return false }
        menu.tap()
        app.buttons["Disconnect and remove test clothod"].tapWhenSettled()
        // The removal runs on after the connection closes; give it time before the machine is forgotten, and
        // before the next clean start.
        sleep(3)
        scrollMachines(app, until: onScreen)
        guard onScreen() else { return true }
        menu.tap()
        app.buttons["Delete"].tapWhenSettled()
        XCTAssertTrue(menu.waitForNonExistence(timeout: 10), "Delete left the Guide test machine on Machines")
        return true
    }

    func testSkipLeavesTheMachinesList() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-CleanState", "YES"]
        app.launch()
        XCTAssertTrue(guideShows(app), "no guide on a clean start")
        app.buttons["onboardingSkip"].tap()
        XCTAssertTrue(app.navigationBars["Machines"].waitForExistence(timeout: launch))
        app.terminate()
        app.launchArguments = ["-UITesting", "-CleanState", "NO"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Machines"].waitForExistence(timeout: launch))
        // The guide would show as the app comes up; give it the moment it would take.
        XCTAssertFalse(app.staticTexts["Welcome to Clotho"].waitForExistence(timeout: 3), "the skipped guide came back")
    }

    /// Scrolls Machines' list down and then back up until `found`, each way until the screen stops changing (the
    /// list's end) or 20 swipes, so a machine that isn't listed costs a few swipes and not forty.
    private func scrollMachines(_ app: XCUIApplication, until found: () -> Bool) {
        for up in [true, false] {
            var last = Data()
            for _ in 0..<20 where !found() {
                if up { app.swipeUp() } else { app.swipeDown() }
                let now = app.screenshot().pngRepresentation
                if now == last { break }
                last = now
            }
        }
    }

    /// As ssh-keygen -l prints it.
    static func fingerprint(_ openSSH: String) -> String {
        let blob = Data(base64Encoded: String(openSSH.split(separator: " ")[1]))!
        return "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// Whether the guide comes up after a clean launch; if not, what the app shows instead, for the report.
    private func guideShows(_ app: XCUIApplication) -> Bool {
        if app.staticTexts["Welcome to Clotho"].waitForExistence(timeout: launch) { return true }
        attach(app, "no guide")
        let tree = XCTAttachment(string: "state \(app.state.rawValue)\n" + app.debugDescription)
        tree.name = "no guide: hierarchy"
        tree.lifetime = .keepAlways
        add(tree)
        return false
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
