import Darwin
import Foundation
import XCTest
@testable import ClothoKit
import ClothoFake

final class Phase4ClothoKitTests: XCTestCase {

    // MARK: 1. Protocol 0.1.37 Features & Models

    func testPhase4HelloFeaturesAndClientAdvertisement() throws {
        let json = """
        {
          "protocol": 1,
          "daemon": "clothod",
          "version": "0.1.37",
          "instance": "inst-37",
          "features": ["sync.delta", "daemon.health", "snapshot.zstd", "agent.questions", "pane.paste"]
        }
        """
        let hello = try JSONDecoder().decode(Hello.self, from: Data(json.utf8))
        XCTAssertTrue(hello.features.contains(.agentQuestions))
        XCTAssertTrue(hello.features.contains(.panePaste))
        XCTAssertTrue(hello.features.contains(.snapshotZstd))
        XCTAssertEqual(Hello.Feature.agentQuestions.rawValue, "agent.questions")
        XCTAssertEqual(Hello.Feature.panePaste.rawValue, "pane.paste")
        XCTAssertEqual(Hello.Feature.snapshotZstd.rawValue, "snapshot.zstd")
        XCTAssertTrue(ClothodBackend.clientHelloFeatures.contains("snapshot.zstd"))
        XCTAssertTrue(ClothodBackend.clientHelloFeatures.contains("sync.delta"))
    }

    func testStructuredQuestionsAndPermissionRequestKindDecoding() throws {
        let json = """
        {
          "kind": "claude",
          "state": "waiting",
          "source": "hook",
          "attention": true,
          "questions": [
            {
              "question": "Which database should we use?",
              "header": "Database",
              "multi_select": false,
              "options": [
                {"label": "PostgreSQL", "description": "Relational with JSONB"},
                {"label": "SQLite", "description": "Zero-config embedded"}
              ]
            },
            {
              "question": "Which extras?",
              "multi_select": true,
              "options": [
                {"label": "Migrations"},
                {"label": "Seeds"}
              ]
            }
          ],
          "requests": [
            {
              "id": "q-1",
              "tool": "AskUserQuestion",
              "summary": "Which database should we use?",
              "req_kind": "question",
              "choices": ["PostgreSQL", "SQLite"],
              "questions": [
                {
                  "question": "Which database should we use?",
                  "header": "Database",
                  "options": [
                    {"label": "PostgreSQL", "description": "Relational with JSONB"},
                    {"label": "SQLite", "description": "Zero-config embedded"}
                  ]
                }
              ]
            },
            {
              "id": "p-1",
              "tool": "ExitPlanMode",
              "summary": "Ready to implement Phase 4",
              "req_kind": "plan"
            },
            {
              "id": "t-1",
              "tool": "Bash",
              "summary": "cargo test"
            }
          ]
        }
        """
        let info = try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.questions?.count, 2)
        XCTAssertEqual(info.questions?[0].multiSelect, false)
        XCTAssertEqual(info.questions?[1].multiSelect, true)
        XCTAssertEqual(info.pendingRequests.count, 3)

        let qReq = info.pendingRequests[0]
        XCTAssertEqual(qReq.reqKind, .question)
        XCTAssertEqual(qReq.questions.count, 1)
        XCTAssertEqual(qReq.questions[0].header, "Database")
        XCTAssertFalse(qReq.questions[0].multiSelect, "multi_select defaults false when omitted")
        XCTAssertEqual(qReq.questions[0].options.map(\.label), ["PostgreSQL", "SQLite"])
        XCTAssertEqual(qReq.questions[0].options[0].description, "Relational with JSONB")
        XCTAssertEqual(qReq.choices, ["PostgreSQL", "SQLite"])
        XCTAssertEqual(info.pendingQuestions, qReq.questions)
        XCTAssertEqual(info.pendingChoices, ["PostgreSQL", "SQLite"])

        let pReq = info.pendingRequests[1]
        XCTAssertEqual(pReq.reqKind, .plan)
        XCTAssertEqual(pReq.question, "Plan ready to review: Ready to implement Phase 4")

        let tReq = info.pendingRequests[2]
        XCTAssertEqual(tReq.reqKind, .permission)
        XCTAssertEqual(tReq.question, "Run: cargo test")

        // Compatibility fallback on older daemons without `req_kind`.
        let legacyJSON = """
        [
          {"id": "1", "tool": "AskUserQuestion", "summary": "Pick one?"},
          {"id": "2", "tool": "ExitPlanMode"},
          {"id": "3", "tool": "EnterPlanMode"},
          {"id": "4", "tool": "Write", "summary": "README.md"}
        ]
        """
        let legacy = try JSONDecoder().decode([PermissionRequest].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.map(\.reqKind), [.question, .plan, .plan, .permission])
        XCTAssertEqual(legacy[3].question, "Write README.md")
    }

    func testPasteModelsDecoding() throws {
        let paste = try JSONDecoder().decode(PasteResult.self, from: Data(#"{"bytes":42,"bracketed":true}"#.utf8))
        XCTAssertEqual(paste, PasteResult(bytes: 42, bracketed: true))
        let file = try JSONDecoder().decode(PasteFileResult.self, from: Data(#"{"path":"/tmp/p.png","bytes":1024}"#.utf8))
        XCTAssertEqual(file, PasteFileResult(path: "/tmp/p.png", bytes: 1024))
    }

    // MARK: 2. PushPayload v2 (`rk` & `qs`) + v1 Compat

    func testPushPayloadV2QuestionAndPlanDecodingAndNotice() throws {
        let qJSON = """
        {
          "v": 2,
          "m": "550E8400-E29B-41D4-A716-446655440000 DevBox",
          "p": 9,
          "k": "claude",
          "s": "waiting",
          "msg": "Claude needs your input",
          "t": 1700000500,
          "w": "Clotho",
          "wid": 3,
          "tb": "phase4",
          "pj": "clotho",
          "tool": "AskUserQuestion",
          "rq": "req-q1",
          "nu": true,
          "tr": "a",
          "rk": "q",
          "qs": [
            {
              "q": "Which renderer should be default?",
              "h": "Renderer",
              "o": [
                {"l": "Metal", "d": "GPU accelerated"},
                {"l": "CoreGraphics"}
              ]
            },
            {
              "q": "Enable extras?",
              "ms": true,
              "o": [{"l": "Metrics"}, {"l": "Tracing"}]
            }
          ]
        }
        """
        guard case .alert(let qAlert) = try PushEnvelope.decode(from: Data(qJSON.utf8)) else {
            return XCTFail("expected alert")
        }
        XCTAssertEqual(qAlert.reqKind, .question)
        XCTAssertEqual(qAlert.effectiveReqKind, .question)
        XCTAssertEqual(qAlert.category, .question)
        XCTAssertEqual(qAlert.questions?.count, 2)
        XCTAssertEqual(qAlert.questions?[0].question, "Which renderer should be default?")
        XCTAssertEqual(qAlert.questions?[0].header, "Renderer")
        XCTAssertEqual(qAlert.questions?[0].multiSelect, false, "omitted ms defaults to false")
        XCTAssertEqual(qAlert.questions?[0].options.map(\.label), ["Metal", "CoreGraphics"])
        XCTAssertEqual(qAlert.questions?[0].options[0].description, "GPU accelerated")
        XCTAssertEqual(qAlert.questions?[1].multiSelect, true)

        let qNotice = qAlert.notice()
        XCTAssertEqual(qNotice.title, "Clotho › phase4")
        XCTAssertFalse(qNotice.title.contains("Needs you"))
        XCTAssertEqual(qNotice.body, "Which renderer should be default? 1. Metal · 2. CoreGraphics")
        XCTAssertFalse(qNotice.body.contains("Allow AskUserQuestion"))
        XCTAssertFalse(qNotice.body.contains("??"))

        // Plan review push (`rk: "p"`)
        let pJSON = """
        {
          "v": 2,
          "m": "DevBox",
          "p": 10,
          "k": "claude",
          "s": "waiting",
          "msg": "Claude needs your permission to use ExitPlanMode",
          "t": 1700000600,
          "w": "Clotho",
          "tb": "plan",
          "tool": "ExitPlanMode",
          "rq": "req-p1",
          "nu": true,
          "rk": "p"
        }
        """
        guard case .alert(let pAlert) = try PushEnvelope.decode(from: Data(pJSON.utf8)) else {
            return XCTFail("expected plan alert")
        }
        XCTAssertEqual(pAlert.reqKind, .plan)
        XCTAssertEqual(pAlert.category, .plan)
        let pNotice = pAlert.notice()
        XCTAssertEqual(pNotice.title, "Clotho › plan")
        XCTAssertEqual(pNotice.body, "Plan ready to review")
        XCTAssertFalse(pNotice.body.contains("Allow ExitPlanMode"))
        XCTAssertFalse(pNotice.body.contains("permission"))

        // v1 push payload without `rk`/`qs` remains 100% compatible.
        let v1JSON = """
        {"v":1,"m":"devbox","p":3,"k":"claude","s":"waiting","msg":"Claude needs your permission to use Bash","t":1700000000,"w":"API","tb":"test","tool":"Bash","cmd":"cargo test","rq":"r1","nu":true}
        """
        guard case .alert(let v1) = try PushEnvelope.decode(from: Data(v1JSON.utf8)) else {
            return XCTFail("expected v1 alert")
        }
        XCTAssertNil(v1.reqKind)
        XCTAssertNil(v1.questions)
        XCTAssertEqual(v1.effectiveReqKind, .permission)
        XCTAssertEqual(v1.category, .permission)
        XCTAssertEqual(v1.notice().title, "API › test")
        XCTAssertEqual(v1.notice().body, "Run: cargo test")

        // Round-trip encoding of v2 PushAlertPayload preserves `rk` and `qs`.
        let encoded = try JSONEncoder().encode(qAlert)
        let decoded = try JSONDecoder().decode(PushAlertPayload.self, from: encoded)
        XCTAssertEqual(decoded.reqKind, .question)
        XCTAssertEqual(decoded.questions, qAlert.questions)
    }

    // MARK: 3. Notification Copy Overhaul (`AgentNotice`)

    func testAgentNoticeCopyOverhaul() {
        // placeTitle drops "Needs you · " prefix; keeps "Done · " for plain Done.
        XCTAssertEqual(AgentNotice.placeTitle(state: "waiting", needsUser: true, workspace: "Clotho", tab: "phase4"), "Clotho › phase4")
        XCTAssertEqual(AgentNotice.placeTitle(state: "done", needsUser: true, workspace: "Clotho", tab: nil), "Clotho")
        XCTAssertEqual(AgentNotice.placeTitle(state: "done", needsUser: false, workspace: "Clotho", tab: "phase4"), "Done · Clotho › phase4")

        // Tool-aware copy: Bash, Edit, MultiEdit, Write, Plan, Question.
        XCTAssertEqual(AgentNotice.formatPermissionAsk(tool: "Bash", toolInput: "swift test"), "Run: swift test")
        XCTAssertEqual(AgentNotice.formatPermissionAsk(tool: "Bash", toolInput: nil), "Run command")
        XCTAssertEqual(AgentNotice.formatPermissionAsk(tool: "Edit", toolInput: "PaneView.swift"), "Edit PaneView.swift")
        XCTAssertEqual(AgentNotice.formatPermissionAsk(tool: "MultiEdit", toolInput: "AskBar.swift"), "Edit AskBar.swift")
        XCTAssertEqual(AgentNotice.formatPermissionAsk(tool: "Write", toolInput: "CopyMode.swift"), "Write CopyMode.swift")
        XCTAssertEqual(AgentNotice.formatPermissionAsk(tool: "ExitPlanMode", toolInput: nil), "Plan ready to review")
        XCTAssertEqual(AgentNotice.formatPermissionAsk(tool: "ExitPlanMode", toolInput: "Refactor networking"), "Plan ready to review: Refactor networking")

        let q = AskQuestion(question: "Deploy to staging?", options: [
            AskQuestionOption(label: "Yes"),
            AskQuestionOption(label: "Wait"),
            AskQuestionOption(label: "Dry run")
        ])
        XCTAssertEqual(
            AgentNotice.formatPermissionAsk(tool: "AskUserQuestion", toolInput: nil, reqKind: .question, questions: [q]),
            "Deploy to staging? 1. Yes · 2. Wait · 3. Dry run"
        )
        XCTAssertFalse(
            (AgentNotice.formatPermissionAsk(tool: "AskUserQuestion", toolInput: "Pick target?") ?? "").contains("Allow AskUserQuestion")
        )

        // NEVER double ?? or append ? after !, ., …
        XCTAssertEqual(AgentNotice.appendQuestionMarkIfNeeded("Allow Read: file?"), "Allow Read: file?")
        XCTAssertEqual(AgentNotice.appendQuestionMarkIfNeeded("Allow Read: done!"), "Allow Read: done!")
        XCTAssertEqual(AgentNotice.appendQuestionMarkIfNeeded("Allow Read: done."), "Allow Read: done.")
        XCTAssertEqual(AgentNotice.appendQuestionMarkIfNeeded("Allow Read: more…"), "Allow Read: more…")
        XCTAssertEqual(AgentNotice.appendQuestionMarkIfNeeded("Allow WebFetch: example.com"), "Allow WebFetch: example.com?")

        // Redundant boilerplate suppressed completely (even on older daemons).
        let boilerplates = [
            "Claude needs your permission",
            "Claude needs your permission to use Bash",
            "Claude needs your permission to use AskUserQuestion.",
            "Claude needs your input",
            "Claude is waiting for your input",
            "Waiting for your input",
            "Codex needs your permission to use shell",
        ]
        for b in boilerplates {
            XCTAssertTrue(AgentNotice.isRedundantBoilerplate(b), "should detect boilerplate: \(b)")
            XCTAssertNil(AgentNotice.stripBoilerplate(b), "should suppress boilerplate: \(b)")
            let notice = AgentNotice(kind: "claude", state: "waiting", machine: "dev", workspace: "W",
                                     project: nil, duration: nil, result: b, tool: nil, toolInput: nil)
            XCTAssertEqual(notice.body, "", "boilerplate must not appear in body: \(b)")
        }

        // Boilerplate sentence embedded next to real content is stripped while preserving real content.
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Claude needs your permission to use Bash. Run the full suite."),
            "Run the full suite."
        )
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Should we ship now? Waiting for your input."),
            "Should we ship now?"
        )
    }

    func testStripBoilerplatePreservesDotsInFilenamesVersionsURLsAndEllipses() {
        // Filenames stay intact.
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Updated push.rs and Cargo.toml"),
            "Updated push.rs and Cargo.toml"
        )

        // Semantic versions stay intact.
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Upgraded to 0.1.37"),
            "Upgraded to 0.1.37"
        )

        // Ellipses and URLs (including query punctuation) stay intact.
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Wait... see https://clotho.app/docs"),
            "Wait... see https://clotho.app/docs"
        )
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("foo..."),
            "foo..."
        )
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("See https://clotho.app/docs?a=1&b=2"),
            "See https://clotho.app/docs?a=1&b=2"
        )

        // Combined filename + boilerplate sentence strips only the boilerplate.
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Updated push.rs. Claude needs your permission"),
            "Updated push.rs."
        )

        // Dotted tool names still match single-sentence boilerplate.
        XCTAssertTrue(AgentNotice.isRedundantBoilerplate("Claude needs your permission to use mcp.server.tool"))
        XCTAssertNil(AgentNotice.stripBoilerplate("Claude needs your permission to use mcp.server.tool"))
        XCTAssertNil(AgentNotice.stripBoilerplate("Claude needs your permission to use mcp.server.tool."))

        // Multi-sentence boilerplate + real sentence containing dotted filenames keeps the real sentence intact.
        XCTAssertFalse(AgentNotice.isRedundantBoilerplate("Claude needs your permission to use Bash. Run tests in push.rs."))
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Claude needs your permission to use Bash. Run tests in push.rs."),
            "Run tests in push.rs."
        )
        XCTAssertEqual(
            AgentNotice.stripBoilerplate("Claude needs your permission to use mcp.server.tool. Run tests in push.rs."),
            "Run tests in push.rs."
        )

        // End-to-end AgentNotice preserves filenames from Markdown messages (regression for push.rs).
        let md = "## Done\n\nI fixed **the flaky test** in `push.rs`:\n\n- [docs](https://clotho.app/docs)"
        let notice = AgentNotice(kind: "claude", state: "done", machine: "dev", workspace: "Clotho",
                                 project: nil, duration: nil, result: md, tool: nil, toolInput: nil)
        XCTAssertTrue(notice.body.contains("push.rs"), notice.body)
        XCTAssertFalse(notice.body.contains("push. rs"), notice.body)
    }

    // MARK: 4. Two-Lane Priority Write Queue

    func testPriorityWriteQueueInteractivePreemptsBulkAndPreservesFIFO() {
        let queue = PriorityWriteQueue(label: "clotho.test.priority")
        let gate = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)

        final class OrderRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            private let expected: Int
            private let done: DispatchSemaphore
            init(expected: Int, done: DispatchSemaphore) {
                self.expected = expected
                self.done = done
            }
            func record(_ data: Data) {
                let label = String(decoding: data, as: UTF8.self)
                lock.lock()
                items.append(label)
                let count = items.count
                lock.unlock()
                if count == expected { done.signal() }
            }
            var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return items }
        }

        let recorder = OrderRecorder(expected: 7, done: done)
        let record: @Sendable (Data) -> Void = { recorder.record($0) }

        // First bulk frame starts draining immediately and blocks on `gate`, letting subsequent
        // frames accumulate in both lanes before draining resumes.
        queue.enqueue(lane: .bulk, frame: Data("bulk-1".utf8)) { data in
            started.signal()
            gate.wait()
            record(data)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)

        queue.enqueue(lane: .bulk, frame: Data("bulk-2".utf8), write: record)
        queue.enqueue(lane: .bulk, frame: Data("bulk-3".utf8), write: record)
        queue.enqueue(lane: .interactive, frame: Data("key-1".utf8), write: record)
        queue.enqueue(lane: .interactive, frame: Data("rpc-2".utf8), write: record)
        queue.enqueue(lane: .bulk, frame: Data("bulk-4".utf8), write: record)
        queue.enqueue(lane: .interactive, frame: Data("key-3".utf8), write: record)

        gate.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)

        // Interactive frames MUST preempt queued bulk frames while preserving FIFO within each lane.
        XCTAssertEqual(recorder.snapshot, ["bulk-1", "key-1", "rpc-2", "key-3", "bulk-2", "bulk-3", "bulk-4"])
    }

    // MARK: 5. Pure-C ClothoZstd & ZstdDecoder (Round-trip, Corrupt, Zip-Bomb)

    func testZstdDecoderRoundTripAndBoundary() throws {
        // Empty valid zstd frame (known size 0).
        let emptyFrame = Self.makeZstdRawFrame(Data())
        XCTAssertEqual(try ZstdDecoder.decompress(emptyFrame), Data())

        // Raw multi-block frame.
        let message = Data("Hello Clotho Phase 4! \u{1b}[32mZstandard works offline.\u{1b}[0m\n".utf8)
        let rawFrame = Self.makeZstdRawFrame(message)
        XCTAssertEqual(try ZstdDecoder.decompress(rawFrame), message)

        // RLE frame (unknown content size) decompresses cleanly.
        let rleFrame = Self.makeZstdRLEFrame(byte: 0x41, count: 65_536, includeContentSize: false)
        let decoded = try ZstdDecoder.decompress(rleFrame)
        XCTAssertEqual(decoded.count, 65_536)
        XCTAssertTrue(decoded.allSatisfy { $0 == 0x41 })

        // Exact boundary: output == maxBytes MUST succeed; output == maxBytes + 1 MUST fail.
        let exact = Self.makeZstdRLEFrame(byte: 0x42, count: 4096, includeContentSize: false)
        XCTAssertEqual(try ZstdDecoder.decompress(exact, maxBytes: 4096).count, 4096)

        let overByOne = Self.makeZstdRLEFrame(byte: 0x42, count: 4097, includeContentSize: false)
        XCTAssertThrowsError(try ZstdDecoder.decompress(overByOne, maxBytes: 4096)) { err in
            XCTAssertEqual(err as? ZstdDecoder.Error, .outputExceedsLimit(maxBytes: 4096))
        }
    }

    func testZstdDecoderRejectsCorruptTruncatedTrailingAndZipBombs() {
        // Empty input.
        XCTAssertThrowsError(try ZstdDecoder.decompress(Data())) { err in
            XCTAssertEqual(err as? ZstdDecoder.Error, .emptyInput)
        }

        // Corrupt magic / random bytes.
        XCTAssertThrowsError(try ZstdDecoder.decompress(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01]))) { err in
            XCTAssertEqual(err as? ZstdDecoder.Error, .corruptFrame)
        }

        // Truncated valid frame.
        let valid = Self.makeZstdRawFrame(Data("abcdefghijklmnop".utf8))
        let truncated = valid.prefix(valid.count - 3)
        XCTAssertThrowsError(try ZstdDecoder.decompress(Data(truncated))) { err in
            XCTAssertTrue(err as? ZstdDecoder.Error == .truncatedFrame || err as? ZstdDecoder.Error == .corruptFrame)
        }

        // Trailing garbage after a valid frame.
        var trailing = valid
        trailing.append(contentsOf: [0x01, 0x02, 0x03])
        XCTAssertThrowsError(try ZstdDecoder.decompress(trailing)) { err in
            XCTAssertEqual(err as? ZstdDecoder.Error, .trailingData)
        }

        // Zip bomb with KNOWN content size > 16 MiB (17 MiB in ~550 compressed bytes).
        let bombSize = 17 * 1024 * 1024
        let knownBomb = Self.makeZstdRLEFrame(byte: 0x00, count: bombSize, includeContentSize: true)
        XCTAssertLessThan(knownBomb.count, 1024, "zip bomb compresses under 1 KiB")
        XCTAssertThrowsError(try ZstdDecoder.decompress(knownBomb)) { err in
            XCTAssertEqual(err as? ZstdDecoder.Error, .outputExceedsLimit(maxBytes: ZstdDecoder.defaultMaxBytes))
        }

        // Zip bomb with UNKNOWN content size > 16 MiB (streaming cap must abort without allocating > 16 MiB).
        let unknownBomb = Self.makeZstdRLEFrame(byte: 0x00, count: bombSize, includeContentSize: false)
        XCTAssertLessThan(unknownBomb.count, 1024, "streaming zip bomb compresses under 1 KiB")
        XCTAssertThrowsError(try ZstdDecoder.decompress(unknownBomb)) { err in
            XCTAssertEqual(err as? ZstdDecoder.Error, .outputExceedsLimit(maxBytes: ZstdDecoder.defaultMaxBytes))
        }
    }

    // MARK: 6. ClothodBackend Wire RPCs & T_SNAPSHOT_ZSTD (Scripted Transport)

    func testClothodBackendDecideAnswersPasteAndSnapshotZstdFrame() async throws {
        let compressedVT = Self.makeZstdRawFrame(Data("\u{1b}[2JHello from zstd snapshot!".utf8))
        let daemon = Phase4ScriptedDaemon(snapshotZstdPayload: compressedVT)
        let backend = ClothodBackend(configuration: .init(transport: daemon, clientName: "p4-test"))
        let collector = FakeBackendTests.Collector()
        let reader = Task { for await event in backend.events { collector.add(event) } }
        defer { backend.stop(); reader.cancel() }

        try await backend.start()
        try await daemon.waitFor { $0.contains { $0.method == "events.subscribe" } }

        // Verify client advertised snapshot.zstd in hello.
        let helloCall = try XCTUnwrap(daemon.calls.first { $0.method == "hello" })
        let clientFeatures = helloCall.params?["features"] as? [String] ?? []
        XCTAssertTrue(clientFeatures.contains("snapshot.zstd"))

        // 1. decidePermission sends `answers` when non-empty.
        try await backend.decidePermission(
            pane: 7,
            request: "req-q",
            decision: .allow,
            message: nil,
            answers: ["Which DB?": "PostgreSQL"]
        )
        let decideCall = try XCTUnwrap(daemon.calls.first { $0.method == "agent.decide" })
        XCTAssertEqual(decideCall.params?["decision"] as? String, "allow")
        XCTAssertEqual(decideCall.params?["answers"] as? [String: String], ["Which DB?": "PostgreSQL"])

        // 2. pasteText sends `pane.paste` and decodes `PasteResult`.
        let pasteRes = try await backend.pasteText(pane: 7, text: "line 1\nline 2", bracketed: true)
        XCTAssertEqual(pasteRes, PasteResult(bytes: 13, bracketed: true))
        let pasteCall = try XCTUnwrap(daemon.calls.first { $0.method == "pane.paste" })
        XCTAssertEqual(pasteCall.params?["text"] as? String, "line 1\nline 2")
        XCTAssertEqual(pasteCall.params?["bracketed"] as? Bool, true)

        // 3. pasteFile encodes base64 and decodes `PasteFileResult`; rejects > 4 MiB client-side BEFORE sending RPC!
        let sampleData = Data("PNGDATA".utf8)
        let fileRes = try await backend.pasteFile(pane: 7, name: "shot.png", data: sampleData, pastePath: true)
        XCTAssertEqual(fileRes, PasteFileResult(path: "/cache/paste/shot.png", bytes: sampleData.count))
        let fileCall = try XCTUnwrap(daemon.calls.first { $0.method == "pane.paste_file" })
        XCTAssertEqual(fileCall.params?["name"] as? String, "shot.png")
        XCTAssertEqual(fileCall.params?["data_base64"] as? String, sampleData.base64EncodedString())
        XCTAssertEqual(fileCall.params?["paste_path"] as? Bool, true)

        let oversized = Data(count: TerminalPaste.maxPasteFileBytes + 1)
        let callsBefore = daemon.calls.filter { $0.method == "pane.paste_file" }.count
        do {
            _ = try await backend.pasteFile(pane: 7, name: "huge.png", data: oversized)
            XCTFail("expected client-side >4 MiB cap error")
        } catch let err as BackendError {
            XCTAssertEqual(err.code, "bad_request")
        }
        let callsAfter = daemon.calls.filter { $0.method == "pane.paste_file" }.count
        XCTAssertEqual(callsBefore, callsAfter, "oversized pasteFile must be rejected client-side before sending RPC")

        // 4. T_SNAPSHOT_ZSTD (frame type 6) sent on pane.subscribe is decompressed into `.snapshot`.
        _ = try await backend.subscribe(7, haveSeq: nil, scrollback: nil, viewport: nil)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let found = collector.all.contains { ev in
                if case let .snapshot(p, seq, cols, rows, bytes) = ev {
                    return p == 7 && seq == 99 && cols == 120 && rows == 40
                        && String(data: bytes, encoding: .utf8) == "\u{1b}[2JHello from zstd snapshot!"
                }
                return false
            }
            if found { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let gotSnapshot = collector.all.contains { ev in
            if case let .snapshot(p, _, _, _, bytes) = ev {
                return p == 7 && String(data: bytes, encoding: .utf8) == "\u{1b}[2JHello from zstd snapshot!"
            }
            return false
        }
        XCTAssertTrue(gotSnapshot, "expected decompressed T_SNAPSHOT_ZSTD snapshot event")
        XCTAssertGreaterThan(backend.zstdSnapshotCount, 0)
    }

    // MARK: 7. Shared TerminalCopy & TerminalPaste

    func testTerminalCopySmartCleanGuttersAndCodeBlocks() {
        // Strips trailing spaces & rejoins soft-wrapped prose while keeping paragraphs, lists, headings, code.
        let raw = [
            "## Summary   ",
            "",
            "This is a long paragraph that wraps cleanly across ",
            "two terminal lines because of the 80-column width.   ",
            "",
            "- First item that also wraps",
            "  onto a continuation line",
            "- Second item",
            "1. Numbered step",
            "    indentedCode()",
            "    moreIndented()",
            "```swift",
            "let x = 1   ",
            "let y = 2",
            "```",
        ].joined(separator: "\n")

        let cleaned = TerminalCopy.smartClean(raw)
        XCTAssertTrue(cleaned.contains("## Summary\n\nThis is a long paragraph that wraps cleanly across two terminal lines because of the 80-column width."))
        XCTAssertTrue(cleaned.contains("- First item that also wraps\n  onto a continuation line\n- Second item"))
        XCTAssertTrue(cleaned.contains("1. Numbered step"))
        XCTAssertTrue(cleaned.contains("    indentedCode()\n    moreIndented()"))
        XCTAssertTrue(cleaned.contains("```swift\nlet x = 1\nlet y = 2\n```"))

        // Box gutters & borders stripped when stripBoxGutters: true.
        let boxed = """
        ┌──────────────────────────┐
        │ Hello from inside a box  │
        │ wrapped onto next line.  │
        │                          │
        │ - Bullet item            │
        └──────────────────────────┘
        """
        let unboxed = TerminalCopy.smartClean(boxed, stripBoxGutters: true)
        XCTAssertEqual(unboxed, "Hello from inside a box wrapped onto next line.\n\n- Bullet item")

        // Code block extraction.
        let md = """
        Here is Swift:
        ```swift
        struct Foo {}
        ```
        And shell:
        ~~~bash
        echo hi
        ~~~
        Plain:
        ```
        raw block
        ```
        """
        let blocks = TerminalCopy.extractCodeBlocks(from: md)
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0], TerminalCopy.CodeBlock(language: "swift", code: "struct Foo {}"))
        XCTAssertEqual(blocks[1], TerminalCopy.CodeBlock(language: "bash", code: "echo hi"))
        XCTAssertEqual(blocks[2], TerminalCopy.CodeBlock(language: nil, code: "raw block"))
    }

    func testTerminalPasteThresholdFilenamesAndHistoryRing() {
        XCTAssertEqual(TerminalPaste.largePasteThreshold, 10 * 1024)
        XCTAssertFalse(TerminalPaste.isLargePaste(String(repeating: "a", count: 10 * 1024)))
        XCTAssertTrue(TerminalPaste.isLargePaste(String(repeating: "a", count: 10 * 1024 + 1)))

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(TerminalPaste.suggestedFilename(for: #"{"a": 1}"#, now: fixedDate).hasSuffix(".json"))
        XCTAssertTrue(TerminalPaste.suggestedFilename(for: "[INFO] boot\n[ERROR] fail", now: fixedDate).hasSuffix(".log"))
        XCTAssertTrue(TerminalPaste.suggestedFilename(for: "# Plan\n\n- Step 1", now: fixedDate).hasSuffix(".md"))
        XCTAssertTrue(TerminalPaste.suggestedFilename(for: "plain text payload", now: fixedDate).hasSuffix(".txt"))

        var ring = PasteHistoryBuffer()
        XCTAssertEqual(ring.capacity, 20)
        XCTAssertNil(ring.record(""))

        for i in 1...25 {
            ring.record("item-\(i)")
        }
        XCTAssertEqual(ring.items.count, 20)
        XCTAssertEqual(ring.items.first?.text, "item-25")
        XCTAssertEqual(ring.items.last?.text, "item-6")

        // Deduplicating moves existing entry to index 0 without growing past capacity.
        ring.record("item-10")
        XCTAssertEqual(ring.items.count, 20)
        XCTAssertEqual(ring.items.first?.text, "item-10")
        XCTAssertEqual(ring.items.filter { $0.text == "item-10" }.count, 1)

        // Preview strips control/bidi chars via DiffText.display.
        let unsafeItem = PasteHistoryItem(text: "hello\u{1b}[31m\u{202E}world\nline2")
        XCTAssertFalse(unsafeItem.preview.contains("\u{1b}"))
        XCTAssertFalse(unsafeItem.preview.contains("\u{202E}"))
        XCTAssertEqual(unsafeItem.lineCount, 2)

        ring.remove(id: ring.items[0].id)
        XCTAssertEqual(ring.items.count, 19)
        ring.clear()
        XCTAssertTrue(ring.items.isEmpty)
    }

    // MARK: RFC 8878 Test Frame Generators (Offline, Zero External Deps)

    /// Builds a valid RFC 8878 Zstandard frame using Raw blocks (known content size).
    static func makeZstdRawFrame(_ payload: Data) -> Data {
        var out = Data([0x28, 0xB5, 0x2F, 0xFD]) // Zstandard magic
        // FHD: FCS_Flag = 2 (4-byte FCS), Single_Segment = 1 -> 0xA0
        out.append(0xA0)
        var fcs = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &fcs) { out.append(contentsOf: $0) }

        if payload.isEmpty {
            // Single empty last Raw block: header = (0 << 3) | (0 << 1) | 1 = 1
            out.append(contentsOf: [0x01, 0x00, 0x00])
            return out
        }

        let maxBlock = 128 * 1024
        var offset = 0
        while offset < payload.count {
            let end = min(offset + maxBlock, payload.count)
            let size = end - offset
            let isLast: UInt32 = (end == payload.count) ? 1 : 0
            let header: UInt32 = (UInt32(size) << 3) | (0 << 1) | isLast
            out.append(UInt8(header & 0xFF))
            out.append(UInt8((header >> 8) & 0xFF))
            out.append(UInt8((header >> 16) & 0xFF))
            out.append(payload[offset..<end])
            offset = end
        }
        return out
    }

    /// Builds a valid RFC 8878 Zstandard frame using RLE blocks (either known or unknown content size).
    static func makeZstdRLEFrame(byte: UInt8, count: Int, includeContentSize: Bool) -> Data {
        var out = Data([0x28, 0xB5, 0x2F, 0xFD])
        if includeContentSize {
            // Single_Segment=1, FCS_Flag=2 (4-byte FCS) -> 0xA0
            out.append(0xA0)
            var fcs = UInt32(count).littleEndian
            withUnsafeBytes(of: &fcs) { out.append(contentsOf: $0) }
        } else {
            // Single_Segment=0, FCS_Flag=0 (no FCS!) -> 0x00, Window_Descriptor=0x70 (128 KiB window)
            out.append(0x00)
            out.append(0x70)
        }

        let maxBlock = 128 * 1024
        var remaining = count
        if remaining == 0 {
            out.append(contentsOf: [0x01, 0x00, 0x00])
            return out
        }
        while remaining > 0 {
            let size = min(remaining, maxBlock)
            remaining -= size
            let isLast: UInt32 = (remaining == 0) ? 1 : 0
            // Block_Type = 1 (RLE_Block)
            let header: UInt32 = (UInt32(size) << 3) | (1 << 1) | isLast
            out.append(UInt8(header & 0xFF))
            out.append(UInt8((header >> 8) & 0xFF))
            out.append(UInt8((header >> 16) & 0xFF))
            out.append(byte)
        }
        return out
    }
}

/// Scripted daemon that replies to Phase 4 RPCs and emits a `T_SNAPSHOT_ZSTD` (type 6) frame on `pane.subscribe`.
private final class Phase4ScriptedDaemon: ClothodTransport, @unchecked Sendable {
    struct Call {
        var method: String
        var params: [String: Any]?
    }

    let name = "phase4-scripted"
    let maxReconnectDelay: TimeInterval = 0.2
    let heartbeatInterval: TimeInterval? = nil

    private let snapshotZstdPayload: Data
    private let lock = NSLock()
    private var recorded: [Call] = []

    init(snapshotZstdPayload: Data) {
        self.snapshotZstdPayload = snapshotZstdPayload
    }

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return recorded }

    func waitFor(timeout: TimeInterval = 5, _ condition: ([Call]) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(calls) {
            if Date() > deadline { throw BackendError(code: "timeout", message: "timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func open(progress: @escaping @Sendable (String) -> Void) throws -> ByteStream {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw BackendError(code: "io", message: "socketpair failed")
        }
        let (client, server) = (fds[0], fds[1])
        Thread { [self] in serve(server) }.start()
        return ByteStream(readFD: client, writeFD: client, onShutdown: { shutdown(client, SHUT_RDWR) })
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        func readExactly(_ count: Int) -> [UInt8]? {
            var buffer = [UInt8](repeating: 0, count: count)
            var got = 0
            while got < count {
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
                if n <= 0 { return nil }
                got += n
            }
            return buffer
        }
        func writeFrame(type: UInt8, body: Data) {
            var frame = Data(capacity: 5 + body.count)
            var size = UInt32(body.count + 1).bigEndian
            withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
            frame.append(type)
            frame.append(body)
            _ = frame.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }

        while let header = readExactly(5) {
            let length = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            guard let body = readExactly(length - 1) else { return }
            guard header[4] == 1,
                  let message = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
                  let id = message["id"],
                  let method = message["method"] as? String else { continue }
            let params = message["params"] as? [String: Any]
            lock.lock()
            recorded.append(Call(method: method, params: params))
            lock.unlock()

            let result: Any
            switch method {
            case "hello":
                result = [
                    "protocol": 1,
                    "daemon": "clothod",
                    "version": "0.1.37",
                    "instance": "p4-inst",
                    "features": ["agent.decide", "agent.questions", "pane.paste", "snapshot.zstd", "sync.delta"]
                ]
            case "pane.paste":
                let text = params?["text"] as? String ?? ""
                let bracketed = params?["bracketed"] as? Bool ?? false
                result = ["bytes": text.utf8.count, "bracketed": bracketed]
            case "pane.paste_file":
                let name = params?["name"] as? String ?? "file.bin"
                let b64 = params?["data_base64"] as? String ?? ""
                let decoded = Data(base64Encoded: b64) ?? Data()
                result = ["path": "/cache/paste/\(name)", "bytes": decoded.count]
            case "pane.subscribe":
                result = ["mode": "snapshot", "seq": 99, "cols": 120, "rows": 40]
            default:
                result = [String: Any]()
            }

            let reply = try! JSONSerialization.data(withJSONObject: ["id": id, "result": result])
            writeFrame(type: 1, body: reply)

            if method == "pane.subscribe" {
                let pane = (params?["pane"] as? NSNumber)?.uint64Value ?? 7
                var snap = Data()
                var pBE = pane.bigEndian
                var seqBE = UInt64(99).bigEndian
                var colsBE = UInt16(120).bigEndian
                var rowsBE = UInt16(40).bigEndian
                withUnsafeBytes(of: &pBE) { snap.append(contentsOf: $0) }
                withUnsafeBytes(of: &seqBE) { snap.append(contentsOf: $0) }
                withUnsafeBytes(of: &colsBE) { snap.append(contentsOf: $0) }
                withUnsafeBytes(of: &rowsBE) { snap.append(contentsOf: $0) }
                snap.append(snapshotZstdPayload)
                writeFrame(type: ClothodBackend.snapshotZstdFrameType, body: snap)
            }
        }
    }
}

/// Live integration tests against a real `clothod 0.1.37` binary verifying:
/// - `hello` features (`agent.questions`, `pane.paste`, `snapshot.zstd`)
/// - real `T_SNAPSHOT_ZSTD` (type 6) streaming decompression from `clothod`
/// - `pane.paste` & `pane.paste_file` (plus client-side 4 MiB cap)
/// - `agent.permission` (`AskUserQuestion` with structured `questions`) + `agent.decide` with `answers`
final class Phase4DaemonTests: XCTestCase {
    var clothod: String!
    var runtimeDir: String!

    override func setUpWithError() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let repoRoot = package.deletingLastPathComponent()
        let candidates = [
            ProcessInfo.processInfo.environment["CLOTHOD_BIN"],
            repoRoot.appendingPathComponent("clothod/target/debug/clothod").path,
            repoRoot.appendingPathComponent("clothod/dist/macos-aarch64/clothod").path,
        ].compactMap { $0 }
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("clothod 0.1.37 binary not available")
        }
        clothod = binary
        let prefix = ProcessInfo.processInfo.environment["CLOTHOKIT_RUNTIME_PREFIX"] ?? "/tmp/ckt-"
        runtimeDir = "\(prefix)p4-\(getpid())-\(UUID().uuidString.prefix(6))"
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
    func testLiveClothod0137SnapshotZstdPasteAndStructuredQuestions() async throws {
        let backend = makeBackend(name: "clothokit-p4-live", startDaemon: true)
        let store = ModelStore(backend: backend)
        try await store.start()
        defer { store.stop() }

        try await waitFor("hello from clothod") { store.hello != nil }
        let hello = try XCTUnwrap(store.hello)
        try XCTSkipUnless(
            hello.features.contains(.agentQuestions)
                && hello.features.contains(.panePaste)
                && hello.features.contains(.snapshotZstd),
            "clothod binary predates 0.1.37 Phase 4 features"
        )

        // Create a pane and emit highly compressible content so clothod sends T_SNAPSHOT_ZSTD (type 6).
        let spawn = SpawnOptions(command: ["/bin/sh"], cwd: "/tmp", cols: 80, rows: 24)
        let ws = try await backend.createWorkspace(name: "Phase4", spawn: spawn)
        try await waitFor("workspace present") { store.state.pane(ws.pane) != nil }

        // Produce deterministic output in the pane (repeated lines compress dramatically under zstd).
        let marker = "CLOTHO_ZSTD_MARKER_0137"
        let cmd = "i=0; while [ $i -lt 30 ]; do echo '\(marker) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'; i=$((i+1)); done\n"
        backend.sendInput(ws.pane, Data(cmd.utf8))
        try await Task.sleep(nanoseconds: 400_000_000)

        // Subscribe via a fresh second ClothodBackend so it receives the initial zstd-compressed snapshot!
        let subscriber = makeBackend(name: "clothokit-p4-sub", startDaemon: false)
        let subEvents = FakeBackendTests.Collector()
        let reader = Task { for await ev in subscriber.events { subEvents.add(ev) } }
        defer { subscriber.stop(); reader.cancel() }
        try await subscriber.start()
        _ = try await subscriber.subscribe(ws.pane, haveSeq: nil, scrollback: nil, viewport: nil)
        try await waitFor("snapshot with marker from clothod") {
            subEvents.all.contains { ev in
                if case let .snapshot(p, _, _, _, bytes) = ev, p == ws.pane {
                    return String(decoding: bytes, as: UTF8.self).contains(marker)
                }
                return false
            }
        }
        XCTAssertGreaterThan(subscriber.zstdSnapshotCount, 0, "expected real T_SNAPSHOT_ZSTD frame from clothod 0.1.37")

        // Test `pane.paste` live.
        let pasteResult = try await backend.pasteText(pane: ws.pane, text: "echo CLOTHO_PASTE_OK\n", bracketed: false)
        XCTAssertEqual(pasteResult.bytes, "echo CLOTHO_PASTE_OK\n".utf8.count)
        XCTAssertFalse(pasteResult.bracketed)

        // Test `pane.paste_file` live.
        let filePayload = Data("hello paste file\n".utf8)
        let fileResult = try await backend.pasteFile(pane: ws.pane, name: "note.txt", data: filePayload, pastePath: true)
        XCTAssertEqual(fileResult.bytes, filePayload.count)
        XCTAssertTrue(fileResult.path.hasSuffix(".txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileResult.path))
        // Clean up the pasted test file we wrote into ~/.cache/clotho/paste/.
        try? FileManager.default.removeItem(atPath: fileResult.path)

        // Test structured `agent.permission` (`AskUserQuestion`) -> `ModelStore` -> `agent.decide` with `answers`.
        let socketPath = ClothodBackend.defaultSocketPath(runtimeDir: runtimeDir)
        let paneID = ws.pane
        let hookResultBox = HookResultBox()
        let hookTask = Task.detached { () -> [String: Any]? in
            Self.sendHookPermission(socketPath: socketPath, pane: paneID)
        }

        try await waitFor("structured question request in ModelStore") {
            guard let req = store.state.pane(ws.pane)?.agent?.pendingRequests.first else { return false }
            return req.reqKind == .question && req.questions.count == 1
        }
        let req = try XCTUnwrap(store.state.pane(ws.pane)?.agent?.pendingRequests.first)
        XCTAssertEqual(req.reqKind, .question)
        XCTAssertEqual(req.questions.first?.question, "Which DB?")
        XCTAssertEqual(req.questions.first?.header, "Database")
        XCTAssertEqual(req.questions.first?.options.map(\.label), ["PostgreSQL", "SQLite"])

        try await backend.decidePermission(
            pane: ws.pane,
            request: req.id,
            decision: .allow,
            message: nil,
            answers: ["Which DB?": "PostgreSQL"]
        )

        let hookReply = await hookTask.value
        hookResultBox.value = hookReply
        XCTAssertEqual(hookReply?["decision"] as? String, "allow")
        XCTAssertEqual(hookReply?["answers"] as? [String: String], ["Which DB?": "PostgreSQL"])
    }

    private final class HookResultBox: @unchecked Sendable {
        var value: [String: Any]?
    }

    /// Opens a raw Unix socket to `clothod`, says `hello`, sends `agent.permission` for `AskUserQuestion`,
    /// and waits for `clothod`'s JSON reply carrying the client's `decision` and `answers`.
    private static func sendHookPermission(socketPath: String, pane: PaneID) -> [String: Any]? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dst in
                for i in 0..<bytes.count { dst[i] = bytes[i] }
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        guard rc == 0 else { return nil }

        func writeJSON(_ obj: [String: Any]) -> Bool {
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
            var frame = Data(capacity: 5 + data.count)
            var size = UInt32(data.count + 1).bigEndian
            withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
            frame.append(1)
            frame.append(data)
            return frame.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var sent = 0
                while sent < raw.count {
                    let n = write(fd, base.advanced(by: sent), raw.count - sent)
                    if n <= 0 { return false }
                    sent += n
                }
                return true
            }
        }

        func readJSON() -> [String: Any]? {
            func readExact(_ n: Int) -> [UInt8]? {
                var buf = [UInt8](repeating: 0, count: n)
                var got = 0
                while got < n {
                    let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
                    if r <= 0 { return nil }
                    got += r
                }
                return buf
            }
            while let hdr = readExact(5) {
                let size = Int(hdr[0]) << 24 | Int(hdr[1]) << 16 | Int(hdr[2]) << 8 | Int(hdr[3])
                guard size >= 1, let body = readExact(size - 1) else { return nil }
                if hdr[4] == 1 {
                    return try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any]
                }
            }
            return nil
        }

        guard writeJSON(["id": 1, "method": "hello", "params": ["protocol": 1, "client": "p4-hook-test"]]),
              readJSON() != nil else { return nil }

        let permParams: [String: Any] = [
            "pane": pane,
            "kind": "claude",
            "tool": "AskUserQuestion",
            "tool_input": "Which DB?",
            "req_kind": "question",
            "key": "p4-key-1",
            "choices": ["PostgreSQL", "SQLite"],
            "questions": [
                [
                    "question": "Which DB?",
                    "header": "Database",
                    "multi_select": false,
                    "options": [
                        ["label": "PostgreSQL", "description": "Relational"],
                        ["label": "SQLite", "description": "Embedded"],
                    ],
                ]
            ],
        ]
        guard writeJSON(["id": 2, "method": "agent.permission", "params": permParams]),
              let reply = readJSON() else { return nil }
        return reply["result"] as? [String: Any]
    }
}
