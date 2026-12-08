#if os(macOS)
import Foundation
import XCTest
@testable import ClothoKit

final class PipedProcessTests: XCTestCase {
    /// A program that neither reads its input nor exits can't hold the caller for good: after the stall
    /// limit it's ended, and the result says so.
    func testAProgramThatStopsReadingIsEnded() throws {
        let started = Date()
        let output = try PipedProcess.run("/bin/sleep", ["60"], input: Data(repeating: 0x41, count: 1 << 20), inputStall: 0.5)
        XCTAssertTrue(output.inputStalled)
        XCTAssertNotNil(output.inputFailure)
        XCTAssertEqual(output.status, SIGTERM)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    /// Bytes come back exactly, with input and output both far larger than a pipe holds.
    func testLargeInputAndOutputPassThrough() throws {
        var input = Data(count: 12 << 20)
        input.withUnsafeMutableBytes { raw in
            for index in stride(from: 0, to: raw.count, by: 4093) { raw[index] = UInt8(truncatingIfNeeded: index) }
        }
        let output = try PipedProcess.run("/bin/cat", [], input: input)
        XCTAssertEqual(output.status, 0)
        XCTAssertNil(output.inputFailure)
        XCTAssertFalse(output.inputStalled)
        XCTAssertEqual(output.stdout, input)
    }

    func testAMissingProgramThrows() {
        XCTAssertThrowsError(try PipedProcess.run("/nonexistent/ssh", [], input: Data("x".utf8)))
    }

    /// ByteStream on a non-blocking descriptor: a full pipe must be waited for, not treated as the end
    /// (which dropped the rest of the frame).
    func testByteStreamWaitsForRoomOnANonBlockingDescriptor() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        _ = fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL) | O_NONBLOCK)
        let stream = ByteStream(readFD: fds[0], writeFD: fds[1], onShutdown: {})
        let count = 1 << 20
        let received = expectation(description: "read")
        let readFD = fds[0]
        DispatchQueue.global().async {
            usleep(200_000)
            var total = 0
            var chunk = [UInt8](repeating: 0, count: 64 << 10)
            while total < count {
                let n = chunk.withUnsafeMutableBytes { read(readFD, $0.baseAddress, $0.count) }
                if n <= 0 { break }
                total += n
            }
            XCTAssertEqual(total, count)
            received.fulfill()
        }
        stream.write(Data(repeating: 0x42, count: count))
        wait(for: [received], timeout: 20)
        close(fds[0])
        close(fds[1])
    }
}
#endif
