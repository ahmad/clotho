@testable import Clotho
import XCTest

/// Writes that used to raise an Objective-C exception (which Swift can't catch, so the app ended): input
/// for an ssh that has already exited, and a log line that can't be written.
final class PipeWriteTests: XCTestCase {
    private func stub(_ script: String) throws -> String {
        let path = "/tmp/cmac-pipe-\(getpid())-\(UUID().uuidString.prefix(4))"
        try ("#!/bin/sh\n" + script + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    func testSSHRunWithInputWhenSSHExitsAtOnce() throws {
        let ssh = try stub("echo 'ssh: connect to host devbox port 22: Network is unreachable' >&2\nexit 255")
        let previous = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, previous) }
        for input in [Data(repeating: 0x23, count: 2 << 10), Data(repeating: 0x41, count: 12 << 20)] {
            for _ in 0 ..< 20 {
                XCTAssertThrowsError(try SSH.run(executable: ssh, arguments: ["--", "devbox", "cat"], label: "devbox", input: input)) { error in
                    XCTAssertEqual(error.localizedDescription, "Can't reach devbox over SSH. ssh: connect to host devbox port 22: Network is unreachable")
                }
            }
        }
    }

    /// An ssh that stops reading its input is ended after the stall limit, and the error says the input was
    /// lost, not "Command failed" (the status is only the signal that ended it).
    func testSSHRunSaysTheInputWasLostWhenSSHStopsReading() throws {
        let ssh = try stub("exec sleep 60")
        let input = Data(repeating: 0x41, count: 1 << 20)
        let started = Date()
        XCTAssertThrowsError(try SSH.run(executable: ssh, arguments: [], label: "devbox", input: input, inputStall: 0.5)) { error in
            XCTAssertTrue(error.localizedDescription.hasPrefix("The command's input could not be sent to devbox: it stopped reading after "),
                          error.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testSSHRunPassesInputAndOutput() throws {
        let ssh = try stub("wc -c | tr -d ' \\n'")
        let data = try SSH.run(executable: ssh, arguments: [], label: "devbox", input: Data(repeating: 0x41, count: 3 << 20))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\(3 << 20)")
        XCTAssertEqual(String(decoding: try SSH.run(executable: ssh, arguments: [], label: "devbox", input: nil), as: UTF8.self), "0")
    }

    func testLogLineSurvivesAHandleThatFails() throws {
        let url = URL(fileURLWithPath: "/tmp/cmac-log-\(getpid())-\(UUID().uuidString.prefix(4)).log")
        try Data("first\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        // A handle that can't be written to stands in for a full disk: the line is dropped, nothing more.
        let readOnly = try FileHandle(forReadingFrom: url)
        XCTAssertFalse(appendLogLine("lost\n", to: readOnly))
        try readOnly.close()
        let good = try FileHandle(forWritingTo: url)
        XCTAssertTrue(appendLogLine("second\n", to: good))
        try good.close()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "first\nsecond\n")
    }
}
