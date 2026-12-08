#if os(macOS)
import Darwin
import Foundation

/// Runs a program to its end, sends it `input` on stdin and collects its stdout and stderr.
///
/// Nothing here can end the app. FileHandle's old calls (`write(_:)`, `readDataToEndOfFile()`) raise an
/// Objective-C exception that Swift can't catch when the other end is gone, and a plain write to a closed
/// pipe raises SIGPIPE. An ssh that exits at once (no network right after wake) closes its stdin before the
/// input is written, so this writes and reads with the system calls and reports a failed write in `Output`.
public enum PipedProcess {
    public struct Output: Sendable {
        public var status: Int32
        public var stdout: Data
        public var stderr: Data
        /// Why the input didn't all reach the program, or nil when it did (or there was none). The program's
        /// own status and stderr usually say more: it's set whenever the program ends without reading it all.
        public var inputFailure: String?
        /// The program stopped reading its input for `inputStall` seconds without exiting, and was ended.
        public var inputStalled = false
    }

    /// How long the program may leave its input unread before it's ended. Longer than ssh's own limits
    /// (ConnectTimeout, and 45 s of unanswered keepalives), so ssh reports a dead link itself first.
    public static let defaultInputStall: TimeInterval = 90

    public static func run(_ executable: String, _ arguments: [String], input: Data?,
                           inputStall: TimeInterval = defaultInputStall) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdin = input == nil ? nil : Pipe()
        let stdout = Pipe(), stderr = Pipe()
        if let stdin { process.standardInput = stdin } else { process.standardInput = FileHandle.nullDevice }
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        // Read both streams to their ends while writing, so a chatty command can't fill a pipe and stall.
        let group = DispatchGroup()
        let collected = Collected()
        for (pipe, isOutput) in [(stdout, true), (stderr, false)] {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                collected.set(readToEnd(pipe.fileHandleForReading.fileDescriptor), isOutput: isOutput)
                group.leave()
            }
        }
        var output = Output(status: 0, stdout: Data(), stderr: Data())
        if let input, let stdin {
            let (failure, stalled) = send(input, to: stdin.fileHandleForWriting.fileDescriptor, stall: inputStall)
            try? stdin.fileHandleForWriting.close()
            output.inputFailure = failure
            output.inputStalled = stalled
            if stalled {
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    if process.isRunning { kill(pid, SIGKILL) }
                }
            }
        }
        process.waitUntilExit()
        group.wait()
        output.status = process.terminationStatus
        output.stdout = collected.output
        output.stderr = collected.errors
        return output
    }

    /// Writes all of `data` to a pipe. Returns why it couldn't (the reader went away, or took nothing for
    /// `stall` seconds), never raising SIGPIPE and never blocking for longer than `stall` without progress.
    static func send(_ data: Data, to fd: Int32, stall: TimeInterval) -> (failure: String?, stalled: Bool) {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        // Non-blocking, so a reader that stops reading can't hold the write (only this end is affected).
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        return data.withUnsafeBytes { raw -> (String?, Bool) in
            var sent = 0
            // Uptime doesn't count time asleep, so a sleeping Mac isn't a stalled reader.
            var lastProgress = DispatchTime.now().uptimeNanoseconds
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n > 0 {
                    sent += n
                    lastProgress = DispatchTime.now().uptimeNanoseconds
                    continue
                }
                let code = errno
                if n < 0, code == EINTR { continue }
                guard n < 0, code == EAGAIN else {
                    return (n < 0 ? String(cString: strerror(code)) : "nothing was written", false)
                }
                let waited = Double(DispatchTime.now().uptimeNanoseconds - lastProgress) / 1e9
                if waited >= stall { return ("it stopped reading after \(sent) of \(raw.count) bytes", true) }
                var waiting = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&waiting, 1, Int32(min(stall - waited, 1) * 1000) + 1)
            }
            return (nil, false)
        }
    }

    /// Everything up to the end of the stream; a read error ends it like the end does.
    static func readToEnd(_ fd: Int32) -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return data }
            data.append(contentsOf: chunk[..<n])
        }
    }
}

private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var output = Data()
    private(set) var errors = Data()

    func set(_ data: Data, isOutput: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if isOutput { output = data } else { errors = data }
    }
}
#endif
