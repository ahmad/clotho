#if os(macOS)
import Foundation
import XCTest
@testable import ClothoKit

/// SSHCommandRunner against an ssh that goes away before, or while, its input is written. Right after wake
/// the network isn't up, ssh exits at once, and the write to its closed stdin used to end the whole app
/// (an Objective-C exception from FileHandle.write; SIGPIPE where that isn't ignored).
final class SSHCommandRunnerTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        root = "/tmp/ckp-\(getpid())-\(UUID().uuidString.prefix(4))"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
    }

    /// A stand-in for ssh: a shell script that ignores its arguments.
    private func runner(_ name: String, _ script: String) throws -> SSHCommandRunner {
        let path = root + "/" + name
        try ("#!/bin/sh\n" + script + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        var runner = SSHCommandRunner(target: "devbox", options: [])
        runner.sshPath = path
        return runner
    }

    private static let small = Data(repeating: 0x23, count: 2 << 10)
    private static let large = Data(repeating: 0x41, count: 12 << 20)
    private static let unreachable = "ssh: Could not resolve hostname devbox: nodename nor servname provided, or not known"

    /// ssh exits 255 without reading: the caller gets its status and its message, every time.
    private func checkUnreachable(_ runner: SSHCommandRunner, _ input: Data, times: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        for _ in 0 ..< times {
            let result = try runner.run("clothod probe", input: input)
            XCTAssertEqual(result.status, 255, file: file, line: line)
            XCTAssertEqual(result.stderr, Self.unreachable, file: file, line: line)
        }
    }

    private func withSIGPIPE(_ action: sig_t?,_ body: () throws -> Void) rethrows {
        let previous = signal(SIGPIPE, action)
        defer { signal(SIGPIPE, previous) }
        try body()
    }

    /// The app ignores SIGPIPE, so there the write fails with EPIPE (which FileHandle.write raised on).
    func testSSHThatExitsAtOnceReturnsItsStatusAndStderr() throws {
        let runner = try runner("gone", "echo '\(Self.unreachable)' >&2\nexit 255")
        try withSIGPIPE(SIG_IGN) {
            try checkUnreachable(runner, Self.small, times: 40)
            try checkUnreachable(runner, Self.large, times: 40)
        }
    }

    /// Nothing ignores SIGPIPE in a test run or a command-line tool: the write must not raise it either.
    func testSSHThatExitsAtOnceWithSIGPIPEAtItsDefault() throws {
        let runner = try runner("gone", "echo '\(Self.unreachable)' >&2\nexit 255")
        try withSIGPIPE(SIG_DFL) {
            try checkUnreachable(runner, Self.small, times: 40)
            try checkUnreachable(runner, Self.large, times: 40)
        }
    }

    /// Three machines reconnect at once after wake, each on a Swift concurrency thread.
    func testThreeMachinesAtOnce() async throws {
        let runner = try runner("gone", "echo '\(Self.unreachable)' >&2\nexit 255")
        let previous = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, previous) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for machine in 0 ..< 3 {
                group.addTask {
                    for round in 0 ..< 25 {
                        let result = try runner.run("clothod probe", input: (machine + round) % 2 == 0 ? Self.small : Self.large)
                        XCTAssertEqual(result.status, 255)
                        XCTAssertEqual(result.stderr, Self.unreachable)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// ssh dies partway through an upload (the installer sends a clothod binary of about 10 MB).
    func testSSHThatReadsHalfThenFails() throws {
        let runner = try runner("half", "head -c 6000000 > /dev/null\necho 'Connection to devbox closed by remote host.' >&2\nexit 255")
        try withSIGPIPE(SIG_IGN) {
            for _ in 0 ..< 10 {
                let result = try runner.run("cat > clothod", input: Self.large)
                XCTAssertEqual(result.status, 255)
                XCTAssertEqual(result.stderr, "Connection to devbox closed by remote host.")
            }
        }
    }

    /// Input that didn't arrive is an error even when the command claims success.
    func testLostInputWithStatusZeroThrows() throws {
        for (name, script) in [("half-ok", "head -c 6000000 > /dev/null\nexit 0"), ("none-ok", "exit 0")] {
            let runner = try runner(name, script)
            try withSIGPIPE(SIG_IGN) {
                XCTAssertThrowsError(try runner.run("cat > clothod", input: Self.large)) { error in
                    XCTAssertTrue(error is RemoteInstaller.Failure, "\(error)")
                    XCTAssertTrue(error.localizedDescription.contains("input could not be sent to devbox"), error.localizedDescription)
                }
            }
        }
    }

    /// The normal case still works: every byte arrives, and the output comes back.
    func testInputArrivesWhole() throws {
        let runner = try runner("count", "wc -c | tr -d ' '")
        for (input, count) in [(Self.large, 12 << 20), (Self.small, 2 << 10), (Data(), 0), (nil, 0)] as [(Data?, Int)] {
            let result = try runner.run("wc", input: input)
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(result.stdout, "\(count)")
            XCTAssertEqual(result.stderr, "")
        }
    }
}
#endif
