import XCTest

/// The hooks screen (Settings, Agent Status, a machine) over canned statuses (`-PreviewHooks older|conflict|invalid`):
/// an older daemon's Gemini CLI row, which can only be removed, and an Antigravity file Clotho can't write.
/// Nothing is installed or removed: no confirmation is ever confirmed, and a preview sends nothing anyway.
final class HooksUITests: XCTestCase {
    func testOlderDaemonGeminiRowOnlyUninstalls() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Settings tab") }
        let app = launch("older")
        let gemini = row(app, "gemini")
        reveal(app, gemini)
        XCTAssertTrue(gemini.exists, "an installed Gemini CLI hook keeps its row")
        attach(app, "hooks older daemon")
        XCTAssertTrue(app.buttons["hookUninstall-gemini"].exists, "the retired hook can be removed")
        XCTAssertFalse(app.buttons["hookInstall-gemini"].exists, "a retired kind is never installed or updated")
        XCTAssertTrue(text(in: gemini, containing: "Gemini CLI hooks are retired").exists, "no retired note on the row")
        XCTAssertTrue(app.buttons["hookInstall-codex"].exists, "codex is outdated: it offers Update")
        XCTAssertFalse(row(app, "antigravity").exists)

        // Uninstall… opens the sheet naming the file; cancelled.
        app.buttons["hookUninstall-gemini"].tap()
        let confirm = app.buttons["confirmHooksAction"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "no confirmation sheet")
        XCTAssertTrue(app.staticTexts["hookConfirmFile-gemini"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
    }

    func testAntigravityConflict() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Settings tab") }
        var app = launch("conflict")
        checkCantInstall(app)
        attach(app, "hooks conflict")
        XCTAssertFalse(row(app, "gemini").exists)

        app.terminate()
        // The app's own Appearance setting, for this launch only.
        app = launch("conflict", ["-Appearance", "dark"])
        checkCantInstall(app)
        attach(app, "hooks conflict dark")

        app.terminate()
        app = launch("conflict", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        checkCantInstall(app, swipes: 8)
        attach(app, "hooks conflict large")
    }

    func testAntigravityInvalid() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Settings tab") }
        let app = launch("invalid")
        checkCantInstall(app)
        XCTAssertTrue(text(in: row(app, "antigravity"), containing: "valid JSON").exists)
        attach(app, "hooks invalid")
    }

    /// Antigravity's row says why it can't be installed and offers no Install.
    private func checkCantInstall(_ app: XCUIApplication, swipes: Int = 3) {
        let antigravity = row(app, "antigravity")
        reveal(app, antigravity, swipes: swipes)
        XCTAssertTrue(antigravity.exists, "no Antigravity row")
        XCTAssertTrue(text(in: antigravity, containing: "Can\u{2019}t install").exists, "the row doesn't say why")
        XCTAssertFalse(app.buttons["hookInstall-antigravity"].exists, "no Install over a file Clotho can't write")
        XCTAssertFalse(app.buttons["hookUninstall-antigravity"].exists)
    }

    /// Launches with the preview on and opens the dev machine's hooks screen.
    private func launch(_ preview: String, _ more: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-PreviewHooks", preview] + more
        app.launch()
        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        app.showTab("Settings")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let hooks = app.buttons["agentHooks-Local Mac (dev)"]
        for _ in 0..<12 where !hooks.exists { app.swipeUp() }
        XCTAssertTrue(hooks.waitForExistence(timeout: 5), "no Agent Status row for the dev machine")
        hooks.tap()
        XCTAssertTrue(app.navigationBars["Agent Status · Local Mac (dev)"].waitForExistence(timeout: 5))
        XCTAssertTrue(row(app, "claude").waitForExistence(timeout: 10), "the hooks list didn't load")
        return app
    }

    private func row(_ app: XCUIApplication, _ agent: String) -> XCUIElement {
        app.descendants(matching: .any)["hookRow-\(agent)"]
    }

    /// The list builds rows as they come into view.
    private func reveal(_ app: XCUIApplication, _ element: XCUIElement, swipes: Int = 3) {
        for _ in 0..<swipes where !element.waitForExistence(timeout: 2) { app.swipeUp() }
    }

    /// The row reads as one element, so its texts are in that element's label.
    private func text(in row: XCUIElement, containing part: String) -> XCUIElement {
        row.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        sleep(1)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
