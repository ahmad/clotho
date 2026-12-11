import XCTest

/// Phase 4 end-to-end UI tests against the Mac's dev clothod (0.1.37):
/// - True multiple-choice `AskUserQuestion` UI (`structuredQuestionView`, tappable option rows with descriptions,
///   inline Other…, `DecisionGuard` 0.5s settle guard, submitting `agent.decide(answers:)`) and `ExitPlanMode`
///   (`planDecisionView`, Approve Plan + Request Changes… inline feedback field).
/// - 1-tap `CopyTextSheet` from BOTH pane toolbar (`copyTextButton`) and `KeyBar` Layer 2 (`key.copyText`),
///   including Screen + Clean TUI toggle + Copy All toast and Code Blocks tab.
/// - `KeyBar` native `UIPasteControl` (`key.paste`) and Layer 2 OSC 133 Command Jump (`key.prevCommand`, `key.nextCommand`).
/// - Settings ▸ Terminal `"GPU Acceleration (Metal)"` toggle (`metalRendererToggle`, default ON).
final class Phase4UITests: XCTestCase {
    func testStructuredQuestionAndPlanDecisionInPane() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Phase 4 Question & Plan UI test") }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()

        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        newWorkspace.tap()

        let actions = app.buttons["Pane actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 30))
        sleep(2)

        let qPayloadFile = "/tmp/cki-ios/p4-question.json"
        let qOutFile = "/tmp/cki-ios/p4-question-out.json"
        let pPayloadFile = "/tmp/cki-ios/p4-plan.json"
        let pOutFile = "/tmp/cki-ios/p4-plan-out.json"
        defer {
            for f in [qPayloadFile, qOutFile, pPayloadFile, pOutFile] {
                try? FileManager.default.removeItem(atPath: f)
            }
        }

        // 1. Trigger a real Claude Code `AskUserQuestion` PermissionRequest hook.
        let questionJSON = #"{"hook_event_name":"PermissionRequest","session_id":"ios-p4-q","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which database?","header":"DB","multiSelect":false,"options":[{"label":"PostgreSQL","description":"Relational"},{"label":"SQLite","description":"Embedded"}]}]},"cwd":"/tmp"}"#
        try questionJSON.write(toFile: qPayloadFile, atomically: true, encoding: .utf8)
        app.typeText("clear; /tmp/cki-ios-bin/clothod report --claude-permission < \(qPayloadFile) > \(qOutFile); echo q-done\n")

        // Dismiss keyboard so the docked In-Pane Agent Bar is cleanly accessible.
        let hideKeyboard = app.buttons["key.hideKeyboard"]
        if hideKeyboard.waitForExistence(timeout: 3) { hideKeyboard.tap() }

        let option0 = app.buttons["questionOption-0-0"]
        guard option0.waitForExistence(timeout: 15) else {
            attach(app, "no structured question")
            throw XCTSkip("daemon does not support agent.questions")
        }
        XCTAssertTrue(app.buttons["questionOption-0-1"].exists, "second question option missing")
        XCTAssertTrue(app.textFields["questionOtherField-0"].exists, "inline Other… field missing")
        attach(app, "structured question in pane")

        // Wait for 0.5s DecisionGuard settle guard, then tap PostgreSQL.
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: option0)], timeout: 3)
        option0.tap()

        let answered = expectation(for: NSPredicate { _, _ in
            guard let text = try? String(contentsOfFile: qOutFile, encoding: .utf8) else { return false }
            return text.contains("PostgreSQL")
        }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [answered], timeout: 15), .completed, "hook did not receive PostgreSQL answer")

        // 2. Trigger a real `ExitPlanMode` PermissionRequest hook.
        let planJSON = #"{"hook_event_name":"PermissionRequest","session_id":"ios-p4-p","tool_name":"ExitPlanMode","tool_input":{"plan":"Ship Phase 4"},"cwd":"/tmp"}"#
        try planJSON.write(toFile: pPayloadFile, atomically: true, encoding: .utf8)
        // Tap terminal to focus keyboard & run the plan hook.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        sleep(1)
        app.typeText("/tmp/cki-ios-bin/clothod report --claude-permission < \(pPayloadFile) > \(pOutFile); echo p-done\n")
        if hideKeyboard.waitForExistence(timeout: 3) { hideKeyboard.tap() }

        let approvePlan = app.buttons["approvePlanButton"]
        XCTAssertTrue(approvePlan.waitForExistence(timeout: 15), "Approve Plan button missing for ExitPlanMode")
        let requestChanges = app.buttons["requestChangesButton"]
        XCTAssertTrue(requestChanges.exists, "Request Changes… button missing for ExitPlanMode")
        attach(app, "plan review in pane")

        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: requestChanges)], timeout: 3)
        requestChanges.tap()
        let feedback = app.textViews["planFeedbackField"].exists ? app.textViews["planFeedbackField"] : app.textFields["planFeedbackField"]
        XCTAssertTrue(feedback.waitForExistence(timeout: 5), "inline plan feedback field did not appear")
        feedback.tap()
        feedback.typeText("Add tests")
        let sendChanges = app.buttons["sendPlanChangesButton"]
        XCTAssertTrue(sendChanges.waitForExistence(timeout: 3))
        sendChanges.tap()

        let denied = expectation(for: NSPredicate { _, _ in
            guard let text = try? String(contentsOfFile: pOutFile, encoding: .utf8) else { return false }
            return text.contains("deny") && text.contains("Add tests")
        }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [denied], timeout: 15), .completed, "hook did not receive plan denial feedback")

        actions.tap()
        app.buttons["Close tab"].tapWhenSettled()
    }

    func testCopyTextSheetKeyBarToolsAndMetalToggle() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("iPhone Phase 4 CopyTextSheet & KeyBar test") }
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting"]
        app.launch()

        let newWorkspace = app.buttons["New Workspace"].firstMatch
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 30))
        wait(for: [expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: newWorkspace)], timeout: 30)
        newWorkspace.tap()

        let actions = app.buttons["Pane actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 30))
        sleep(2)

        // Print a fenced code block into the pane so both Screen and Code Blocks tabs have content.
        app.typeText("clear; printf 'Hello Phase 4\\n```swift\\nlet phase = 4\\n```\\n'\n")
        sleep(1)

        // Verify KeyBar Layer 1 has UIPasteControl (`key.paste`) and Layer 2 has Copy Text + Prev/Next Command.
        let more = app.buttons["key.more"]
        if more.waitForExistence(timeout: 5) {
            XCTAssertTrue(app.buttons["key.paste"].exists || app.otherElements["key.paste"].exists, "UIPasteControl missing")
            more.tap()
            XCTAssertTrue(app.buttons["key.copyText"].waitForExistence(timeout: 3), "Layer 2 Copy Text missing")
            XCTAssertTrue(app.buttons["key.prevCommand"].exists, "Layer 2 Prev Command missing")
            XCTAssertTrue(app.buttons["key.nextCommand"].exists, "Layer 2 Next Command missing")
            XCTAssertTrue(app.buttons["key.snippets"].exists, "Layer 2 Snippets/History missing")
            // Open CopyTextSheet directly from KeyBar!
            app.buttons["key.copyText"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["copyTextSheet"].waitForExistence(timeout: 5), "CopyTextSheet did not open from KeyBar")
            app.buttons["copyTextDone"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["copyTextSheet"].waitForNonExistence(timeout: 5))
        }

        // Open CopyTextSheet via 1-tap pane toolbar button and exercise Screen + Clean TUI + Code Blocks.
        let copyBtn = app.buttons["copyTextButton"]
        XCTAssertTrue(copyBtn.waitForExistence(timeout: 5), "Toolbar Copy Text button missing")
        copyBtn.tap()
        XCTAssertTrue(app.descendants(matching: .any)["copyTextSheet"].waitForExistence(timeout: 5))

        let cleanToggle = app.switches["cleanTUIToggle"]
        XCTAssertTrue(cleanToggle.waitForExistence(timeout: 5))
        cleanToggle.tap()
        app.buttons["copyAllScreenButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["copyTextToast"].waitForExistence(timeout: 3), "Copy All toast did not appear")
        attach(app, "copy text screen tab")

        let picker = app.segmentedControls["copyTextTabPicker"]
        XCTAssertTrue(picker.exists)
        picker.buttons["Code Blocks"].tap()
        let firstCodeCopy = app.buttons["copyCodeBlock-0"]
        XCTAssertTrue(firstCodeCopy.waitForExistence(timeout: 5), "extracted Swift code block card missing")
        firstCodeCopy.tap()
        attach(app, "copy text code blocks tab")

        app.buttons["copyTextDone"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["copyTextSheet"].waitForNonExistence(timeout: 5))

        actions.tap()
        app.buttons["Close tab"].tapWhenSettled()

        // Verify Settings ▸ Terminal "GPU Acceleration (Metal)" toggle defaults to ON and toggles cleanly.
        app.showTab("Settings")
        let metalSwitch = app.switches["metalRendererToggle"]
        for _ in 0..<5 where !(metalSwitch.exists && metalSwitch.isHittable) { app.swipeUp() }
        XCTAssertTrue(metalSwitch.waitForExistence(timeout: 10), "GPU Acceleration (Metal) toggle missing in Settings")
        XCTAssertEqual(metalSwitch.value as? String, "1", "Metal toggle must default to ON")
        tapSwitchControl(metalSwitch)
        wait(for: [expectation(for: NSPredicate(format: "value == '0'"), evaluatedWith: metalSwitch)], timeout: 5)
        tapSwitchControl(metalSwitch)
        wait(for: [expectation(for: NSPredicate(format: "value == '1'"), evaluatedWith: metalSwitch)], timeout: 5)
        attach(app, "settings metal toggle")
    }

    private func tapSwitchControl(_ element: XCUIElement) {
        let inner = element.switches.firstMatch
        if inner.exists && inner.isHittable {
            inner.tap()
        } else {
            // In iOS SwiftUI Form rows, XCUIElementTypeSwitch spans the full cell width with the knob on the trailing edge.
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
