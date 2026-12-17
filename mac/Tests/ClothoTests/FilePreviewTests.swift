import AppKit
import ClothoFake
import ClothoKit
import WebKit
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
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/shot.avif"), .image)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/spec.pdf"), .pdf)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/main.rs", data: Data("fn main() {}".utf8)), .code)
        XCTAssertEqual(FilePreviewKind.classify(path: "/a/blob.dat", data: Data([0x00, 0x01, 0xFF])), .binary)

        let md = """
        ---
        title: Architecture Spec
        status: Ready
        ---

        # Design Spec

        > [!NOTE]
        > Local images and **GFM alerts** work out of the box.

        | Item | Status | Count |
        | :--- | :---: | ---: |
        | HTML | Ready | 42 |

        - [x] Done task
          - Nested item with ~~strike~~ and `inline`
        - Safe [link][ref] and bad [xss](javascript:alert(1))[^1]
        - Raw <script>alert(1)</script>
        - Inline HTML <img src="file:///tmp/demo.png" onerror="alert(1)" width="200"> and <kbd>⌘F</kbd>

        ```swift
        func greet() -> String { return "hi" }
        ```

        [ref]: https://example.com "Example"
        [^1]: Footnote body here.
        """
        let html = FilePreviewMarkdown.renderHTML(md, isDark: true, title: "spec.md", schemeHost: "local", machineHome: "/Users/dev")
        XCTAssertTrue(html.contains("class=\"frontmatter\""))
        XCTAssertTrue(html.contains("<h1 id=\"design-spec\">Design Spec</h1>"))
        XCTAssertTrue(html.contains("class=\"md-alert md-alert-note\""))
        XCTAssertTrue(html.contains("<th style=\"text-align:left\">Item</th>"))
        XCTAssertTrue(html.contains("<th style=\"text-align:center\">Status</th>"))
        XCTAssertTrue(html.contains("<th style=\"text-align:right\">Count</th>"))
        XCTAssertTrue(html.contains("type=\"checkbox\" checked disabled"))
        XCTAssertTrue(html.contains("<del>strike</del>"))
        XCTAssertTrue(html.contains("href=\"https://example.com\""))
        XCTAssertTrue(html.contains("class=\"fn-ref\""))
        XCTAssertTrue(html.contains("Footnote body here."))
        XCTAssertTrue(html.contains("class=\"tok-kw\">func</span>"))
        XCTAssertTrue(html.contains("clothoCopyCode"))
        XCTAssertTrue(html.contains("<img src=\"clotho-file://local/tmp/demo.png\" width=\"200\">"))
        XCTAssertTrue(html.contains("<kbd>⌘F</kbd>"))
        XCTAssertFalse(html.contains("onerror="))
        XCTAssertFalse(html.contains("javascript:alert"))
        XCTAssertFalse(html.contains("<script>alert(1)</script>"))
    }

    func testPreviewAssetRewriterAndSchemeSecurity() {
        let rawHTML = """
        <img src="file:///Users/dev/my%20pic.png">
        <img src="file://localhost/tmp/a.png">
        <img src="~/Desktop/shot.png">
        <img srcset="file:///tmp/1x.png 1x, ~/2x.png 2x">
        <a href="https://example.com/page">web</a>
        <style>body { background: url("file:///tmp/bg.png"); }</style>
        """
        let rewritten = PreviewAssetRewriter.rewriteHTML(rawHTML, schemeHost: "remote", machineHome: "/home/dev")
        XCTAssertTrue(rewritten.contains("src=\"clotho-file://remote/Users/dev/my%20pic.png\""), rewritten)
        XCTAssertTrue(rewritten.contains("src=\"clotho-file://remote/tmp/a.png\""), rewritten)
        XCTAssertTrue(rewritten.contains("src=\"clotho-file://remote/home/dev/Desktop/shot.png\""), rewritten)
        XCTAssertTrue(rewritten.contains("clotho-file://remote/tmp/1x.png 1x, clotho-file://remote/home/dev/2x.png 2x"), rewritten)
        XCTAssertTrue(rewritten.contains("href=\"https://example.com/page\""), rewritten)
        XCTAssertTrue(rewritten.contains("url(\"clotho-file://remote/tmp/bg.png\")"), rewritten)

        let handler = RemotePreviewSchemeHandler()
        handler.allowedRoots = ["/tmp/project"]
        XCTAssertTrue(handler.isPathAllowed("/tmp/project/data.json"))
        XCTAssertTrue(handler.isPathAllowed("/Users/dev/Desktop/screenshot.png"))
        XCTAssertTrue(handler.isPathAllowed("/home/dev/.gemini/brain/123/mockup.png"))
        XCTAssertFalse(handler.isPathAllowed("/Users/dev/.ssh/id_rsa"))
        XCTAssertFalse(handler.isPathAllowed("/Users/dev/.aws/credentials"))
        XCTAssertFalse(handler.isPathAllowed("/etc/shadow"))
        XCTAssertFalse(handler.isPathAllowed("/etc/passwd"))
    }

    func testHTMLAndMarkdownActuallyRenderLocalImagesInWebKit() async throws {
        // Valid 1x1 red PNG
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("clotho-browser-test-\(UUID().uuidString)")
        let docsDir = root.appendingPathComponent("docs")
        let assetsDir = docsDir.appendingPathComponent("assets")
        let sharedDir = root.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let relImg = assetsDir.appendingPathComponent("rel.png")
        let sibImg = sharedDir.appendingPathComponent("sib.png")
        let absImg = root.appendingPathComponent("abs with space.png")
        try pngData.write(to: relImg)
        try pngData.write(to: sibImg)
        try pngData.write(to: absImg)

        let absFileURI = URL(fileURLWithPath: absImg.path).absoluteString
        let htmlFile = docsDir.appendingPathComponent("page.html")
        try """
        <!doctype html>
        <html><head><title>Browser Demo</title></head><body>
          <img id="rel" src="assets/rel.png">
          <img id="sib" src="../shared/sib.png">
          <img id="abs" src="\(absImg.path)">
          <img id="uri" src="\(absFileURI)">
        </body></html>
        """.write(to: htmlFile, atomically: true, encoding: .utf8)

        let mdFile = docsDir.appendingPathComponent("readme.md")
        try """
        # Image Test

        ![rel](assets/rel.png)
        ![sib](../shared/sib.png)
        ![uri](\(absFileURI))
        <img id="rawimg" src="assets/rel.png">
        """.write(to: mdFile, atomically: true, encoding: .utf8)

        let backend = LocalFileBackend()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let preview = FilePreviewView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = preview

        // 1) HTML page renders relative, sibling (../), absolute, AND file:// images!
        preview.load(machineKey: AppDelegate.localKey, machineLabel: "This Mac", isLocal: true,
                     path: htmlFile.path, line: nil, repoRoot: docsDir.path, backend: backend)
        try await waitUntil(timeout: 5.0) { preview.currentKind == .html && !preview.webView.isHidden }
        let htmlImagesLoaded = try await waitForWebKitImages(in: preview.webView, expectedCount: 4)
        XCTAssertTrue(htmlImagesLoaded, "all 4 local images in HTML must load with naturalWidth == 1")

        // 2) Markdown page renders all 4 local images (relative, sibling, file://, inline <img>)!
        preview.load(machineKey: AppDelegate.localKey, machineLabel: "This Mac", isLocal: true,
                     path: mdFile.path, line: nil, repoRoot: docsDir.path, backend: backend)
        try await waitUntil(timeout: 5.0) { preview.currentKind == .markdown && preview.currentPath == mdFile.path }
        let mdImagesLoaded = try await waitForWebKitImages(in: preview.webView, expectedCount: 4)
        XCTAssertTrue(mdImagesLoaded, "all 4 local images in Markdown must load with naturalWidth == 1")

        // 3) Browser history (Back / Forward) & Zoom controls
        XCTAssertTrue(preview.canNavigateBack)
        XCTAssertFalse(preview.canNavigateForward)
        preview.zoomIn()
        XCTAssertGreaterThan(preview.webView.pageZoom, 1.05)
        XCTAssertFalse(preview.zoomButton.isHidden)
        preview.resetZoom()
        XCTAssertEqual(preview.webView.pageZoom, 1.0, accuracy: 0.001)
        XCTAssertTrue(preview.zoomButton.isHidden)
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

    private func waitForWebKitImages(in webView: WKWebView, expectedCount: Int, timeout: TimeInterval = 5.0) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let script = """
        (function() {
          var imgs = Array.from(document.querySelectorAll('img')).filter(function(i) { return !i.closest('#clotho-lightbox'); });
          if (imgs.length < \(expectedCount)) return false;
          return imgs.every(function(i) { return i.complete && i.naturalWidth === 1 && i.naturalHeight === 1; });
        })()
        """
        while Date() < deadline {
            if let ok = try? await webView.evaluateJavaScript(script) as? Bool, ok {
                return true
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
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
