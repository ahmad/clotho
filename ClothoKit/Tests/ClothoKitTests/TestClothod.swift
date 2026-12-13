import Foundation

/// Running clothod's CLI from tests. Every call names the test's runtime dir twice, as `--runtime-dir`
/// and as CLOTHOD_RUNTIME_DIR, so a test client never falls back to the default instance, the user's;
/// and every call is bounded: after `timeout` the process is ended (SIGTERM, then SIGKILL a second
/// later), so an interrupted run can't leave a client waiting for long.
///
/// A test daemon must never be able to start a real agent CLI, in a pane or from the daemon itself
/// (its summary writer looks up `claude` on PATH). So every call gets a fixed `PATH` (`safePath`) and
/// a `SHELL` that reads no rc files (`safeShell`): PATH alone is undone by a pane's default shell,
/// which clothod runs as a login shell (`$SHELL -l`), and a login shell's profile puts `~/.local/bin`
/// and Homebrew back. `HOME` stays the user's: several tests and clothod's own hook code depend on it.
/// A test that needs a tool from elsewhere adds its directory through its own `environment`.
enum TestClothod {
    static let timeout: TimeInterval = 15

    /// The system's own directories only: no `~/.local/bin`, no Homebrew, so no `claude`, `codex` or
    /// `agy`.
    static let safePath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// Where the runtime dir's safe shell is: beside the dir, not in it (the dir is the daemon's).
    static func safeShellPath(runtimeDir: String) -> String { runtimeDir + ".sh" }

    /// The daemon's `SHELL`: a file that ignores its arguments (clothod's `-l`), sets `safePath`, and
    /// becomes a `/bin/sh` that is not a login shell and has no `ENV` file: no `/etc/profile` (macOS's
    /// `path_helper`), no `~/.profile`, no zsh rc files. Written once per runtime dir, under another
    /// name first, so nothing ever runs a file that is open for writing; `shutdown` removes it.
    static func safeShell(runtimeDir: String) throws -> String {
        let path = safeShellPath(runtimeDir: runtimeDir)
        if FileManager.default.isExecutableFile(atPath: path) { return path }
        let script = "#!/bin/sh\n# Clotho test shell: a fixed PATH, no rc files.\nPATH=\(safePath)\nexport PATH\nunset ENV BASH_ENV\nexec /bin/sh\n"
        let draft = path + ".\(UUID().uuidString.prefix(6))"
        guard FileManager.default.createFile(atPath: draft, contents: Data(script.utf8), attributes: [.posixPermissions: 0o755]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: draft])
        }
        guard rename(draft, path) == 0 else {
            try? FileManager.default.removeItem(atPath: draft)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        return path
    }

    /// `clothod <args> --runtime-dir <runtimeDir>`; its combined output. The environment is the test
    /// process's, then `safePath` and the safe shell, then the caller's `environment` (so a test can
    /// still name a stand-in directory of its own), then the runtime dir.
    @discardableResult
    static func run(_ clothod: String, _ args: [String], runtimeDir: String, environment: [String: String] = [:],
                    timeout: TimeInterval = timeout) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: clothod)
        process.arguments = args + ["--runtime-dir", runtimeDir]
        let safe = ["PATH": safePath, "SHELL": try safeShell(runtimeDir: runtimeDir)]
        process.environment = ProcessInfo.processInfo.environment
            .merging(safe) { $1 }
            .merging(environment) { $1 }
            .merging(["CLOTHOD_RUNTIME_DIR": runtimeDir]) { $1 }
        // A file, not a pipe: `start` forks the daemon, which must not hold a pipe we read to its end.
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("cmac-clothod-\(UUID().uuidString).out")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = handle
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
        }
        return (try? String(contentsOf: output, encoding: .utf8)) ?? ""
    }

    /// Stops the test's instance: `clothod shutdown` (bounded), then anything still using its runtime
    /// dir (shutdown needs the logic process, which a test may have killed), then its safe shell.
    static func shutdown(_ clothod: String, runtimeDir: String) {
        _ = try? run(clothod, ["shutdown"], runtimeDir: runtimeDir, environment: ["HOME": NSHomeDirectory()])
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-f", "runtime-dir \(runtimeDir)"]
        try? pkill.run()
        pkill.waitUntilExit()
        try? FileManager.default.removeItem(atPath: safeShellPath(runtimeDir: runtimeDir))
    }
}
