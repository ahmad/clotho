import AppKit
import ClothoFake
import ClothoKit
import XCTest
@testable import Clotho

@MainActor
final class FilePreviewTests: XCTestCase {
    override func setUp() {
        _ = NSApplication.shared
    }

    func testOSC8HyperlinkPayloadClassificationAndSafety() {
        // Web URLs -> .webURL
        if case let .webURL(url) = TerminalLinkDetector.classifyHyperlinkPayload("https://preview.example.com/assistant?sessionId=abc") {
            XCTAssertEqual(url.host, "preview.example.com")
        } else {
            XCTFail("expected https webURL")
        }

        // file:// URIs -> .file with percent decoding and line/col parsing
        XCTAssertEqual(
            TerminalLinkDetector.classifyHyperlinkPayload("file:///Users/dev/project/index.html"),
            .file(path: "/Users/dev/project/index.html", line: nil, column: nil)
        )
        XCTAssertEqual(
            TerminalLinkDetector.classifyHyperlinkPayload("file:///Users/dev/project/App.swift#L42-L50"),
            .file(path: "/Users/dev/project/App.swift", line: 42, column: nil)
        )
        XCTAssertEqual(
            TerminalLinkDetector.classifyHyperlinkPayload("file://localhost/tmp/notes.md:18:4"),
            .file(path: "/tmp/notes.md", line: 18, column: 4)
        )
        XCTAssertEqual(
            TerminalLinkDetector.classifyHyperlinkPayload("file:///tmp/my%20report.html"),
            .file(path: "/tmp/my report.html", line: nil, column: nil)
        )

        // Dangerous schemes & bidi/control spoofing MUST be rejected
        for bad in [
            "javascript:alert(1)",
            "ssh://evil.example.net/shell",
            "data:text/html,<script>alert(1)</script>",
            "applescript://com.apple.scripteditor",
            "smb://fileserver.lan/share",
            "mailto:dev@example.com",
            "vbscript:msgbox(1)",
            "file:///tmp/bad\u{202E}gpj.html",
            "https://example.com/\u{2066}spoof",
        ] {
            XCTAssertNil(TerminalLinkDetector.classifyHyperlinkPayload(bad), "must reject: \(bad)")
        }
    }

    func testLiteralMarkdownLinksAndMediaBareFiles() {
        let line = "See [notes](docs/guide.md) and [PR](https://example.com/pr/1) and mockup.html and shot.png and report.pdf"
        let matches = TerminalLinkDetector.allMatches(in: line)
        XCTAssertEqual(matches.map(\.target), [
            .file(path: "docs/guide.md", line: nil, column: nil),
            .webURL(URL(string: "https://example.com/pr/1")!),
            .file(path: "mockup.html", line: nil, column: nil),
            .file(path: "shot.png", line: nil, column: nil),
            .file(path: "report.pdf", line: nil, column: nil),
        ])
    }

    func testPaneTerminalViewDetectsOSC8FileAndWebHyperlinks() throws {
        let store = ModelStore(backend: FakeBackend())
        let pane = Pane(id: 1, cols: 100, rows: 10)
        let host = PaneHostView(pane: pane, store: store, font: AppDelegate.terminalFont(size: 13))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        host.layoutSubtreeIfNeeded()

        let seq = "Open \u{1b}]8;;file:///Users/dev/demo/index.html\u{1b}\\mockup\u{1b}]8;;\u{1b}\\ or \u{1b}]8;;https://clotho.app/docs\u{1b}\\docs\u{1b}]8;;\u{1b}\\\r\n"
        host.terminal.feedFromBackend(Data(seq.utf8))

        let fileLink = try XCTUnwrap(host.terminal.osc8Link(row: 0, col: 6))
        XCTAssertEqual(fileLink.match.target, .file(path: "/Users/dev/demo/index.html", line: nil, column: nil))
        XCTAssertEqual(fileLink.colRange, 5..<11)

        let webLink = try XCTUnwrap(host.terminal.osc8Link(row: 0, col: 16))
        XCTAssertEqual(webLink.match.target, .webURL(URL(string: "https://clotho.app/docs")!))
        XCTAssertEqual(webLink.colRange, 15..<19)

        XCTAssertNil(host.terminal.osc8Link(row: 0, col: 0))
    }

    func testFilePreviewKindClassificationAndMarkdownRendering() {
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/index.html"), .html)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/README.md"), .markdown)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/logo.svg"), .svg)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/shot.png"), .image)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/spec.pdf"), .pdf)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/main.rs", data: Data("fn main() {}".utf8)), .code)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/blob.dat", data: Data([0x00, 0x01, 0xFF])), .binary)

        let md = """
        # Design Spec

        | Item | Status |
        | --- | --- |
        | HTML | Ready |

        - [x] Done task
        - Safe [link](https://example.com) and bad [xss](javascript:alert(1))
        - Raw <script>alert(1)</script>
        """
        let html = FilePreviewMarkdown.renderHTML(md, isDark: true, title: "spec.md")
        XCTAssertTrue(html.contains("<h1>Design Spec</h1>"))
        XCTAssertTrue(html.contains("<table><thead><tr><th>Item</th><th>Status</th></tr></thead>"))
        XCTAssertTrue(html.contains("type=\"checkbox\" checked disabled"))
        XCTAssertTrue(html.contains("href=\"https://example.com\""))
        XCTAssertFalse(html.contains("javascript:alert"))
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        XCTAssertFalse(html.contains("<script>alert(1)</script>"))
    }

    func testFilePreviewViewLoadsHTMLMarkdownAndCodeLocally() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clotho-preview-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let htmlFile = dir.appendingPathComponent("demo.html")
        try "<h1>Hello Inline</h1>".write(to: htmlFile, atomically: true, encoding: .utf8)
        let codeFile = dir.appendingPathComponent("app.swift")
        try "import Foundation\nfunc greet() -> String {\n    return \"hi\"\n}\n".write(to: codeFile, atomically: true, encoding: .utf8)

        let backend = LocalFileBackend()
        let preview = FilePreviewView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))

        preview.load(machineKey: AppDelegate.localKey, machineLabel: "This Mac", isLocal: true,
                     path: htmlFile.path, line: nil, repoRoot: dir.path, backend: backend)
        try await waitUntil { preview.currentKind == .html && !preview.modeControl.isHidden }
        XCTAssertFalse(preview.webView.isHidden)
        XCTAssertEqual(preview.modeControl.selectedSegment, FilePreviewView.Mode.preview.rawValue)

        preview.load(machineKey: AppDelegate.localKey, machineLabel: "This Mac", isLocal: true,
                     path: codeFile.path, line: 2, repoRoot: dir.path, backend: backend)
        try await waitUntil { preview.currentKind == .code && preview.currentPath == codeFile.path && preview.modeControl.isHidden }
        XCTAssertEqual(preview.pathLabel.stringValue, "\(codeFile.path):2")
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("timed out waiting for preview state")
    }
}
