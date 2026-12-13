import ClothoKit
import Foundation

/// Installs and starts this Mac's clothod, following docs/protocol.md ("Starting and upgrading the
/// daemon"): the bundled binary installs itself to a versioned directory under
/// ~/Library/Application Support/clothod/bin/, and the daemon always runs from there, never from inside
/// the app, so replacing the app never swaps the binary under a running daemon.
struct LocalDaemon: Sendable {
    enum Failure: Error, LocalizedError {
        /// `start` exited 3: the running holder (and its shells) is from a version this one can't drive.
        case holderTooOld(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .holderTooOld(let message): return message
            case .failed(let message): return message
            }
        }
    }

    /// The binary to install from (the app's bundled copy), or a development build used as is.
    let source: String
    /// Development builds (ClothodPath, CLOTHOD_BIN) run in place instead of being installed.
    let runInPlace: Bool
    let runtimeDir: String?
    /// Where builds install (CLOTHOD_INSTALL_DIR); nil for the user's normal location. The dev build keeps
    /// its own, so testing never adds a version to the user's machine or moves their `current`.
    var installDir: String? = nil
    /// Whether this is Clotho Dev.app. Only a dev build gives a test runtime dir the safe environment
    /// (see `environment`); the release app never changes PATH or SHELL, whatever dir it is given.
    var devBuild: Bool = LocalDaemon.isDevBuild

    /// The app's dev-build check (`isDevBuild` in main.swift), read from the bundle here because
    /// main.swift's globals are set only when its top-level code runs, which tests never do.
    static var isDevBuild: Bool { Bundle.main.object(forInfoDictionaryKey: "ClothoDevBuild") as? Bool == true }

    /// Where the bundled build lives once installed (`install --print-path`, which installs nothing).
    func bundledInstallPath() throws -> String {
        guard !runInPlace else { return source }
        let result = try Self.run(source, ["install", "--print-path"], runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild)
        guard result.status == 0, let path = result.stdout.split(separator: "\n").last.map(String.init), !path.isEmpty else {
            throw Failure.failed("Couldn't ask clothod where it installs: \(result.stderr)")
        }
        return path
    }

    var bundledID: String? { (try? bundledInstallPath()).flatMap(RemoteSetup.installID(ofExecutable:)) }

    /// The clothod this Mac runs: `<base>/current/clothod`, or another installed build for installs from
    /// before `current`. One version per machine: the bundled build is installed only when there's none at
    /// all; otherwise an update is only offered (DaemonUpdates.swift).
    func installedPath() throws -> String {
        guard !runInPlace else { return source }
        let bundled = try bundledInstallPath()
        let base = ((bundled as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let current = (base as NSString).appendingPathComponent("current/clothod")
        // With a `current`, it's used as is and nothing is installed: running `install` here could point
        // `current` back at the bundled build in the middle of an upgrade (while that build's dir still
        // exists), and the app's next `start` would bring the old daemon back.
        if FileManager.default.isExecutableFile(atPath: current) { return current }
        // First install: `install` installs only on a machine with no clothod (or this exact build), and
        // refuses otherwise, which is fine: then an older build from before `current` is used.
        let installed = try Self.run(source, ["install"], runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild)
        if FileManager.default.isExecutableFile(atPath: current) { return current }
        let builds = ((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [])
            .filter { $0.contains("-") && FileManager.default.isExecutableFile(atPath: "\(base)/\($0)/clothod") }.sorted()
        if let last = builds.last { return "\(base)/\(last)/clothod" }
        guard installed.status == 0, let path = installed.stdout.split(separator: "\n").last.map(String.init), !path.isEmpty else {
            throw Failure.failed("Couldn't install clothod: \(installed.stderr)")
        }
        return path
    }

    /// The installed clothod (see installedPath); kept for callers that start through `current`.
    func currentPath() throws -> String { try installedPath() }

    /// Starts the daemon unless it's running. Throws `holderTooOld` for exit code 3.
    func start() throws {
        let path = try currentPath()
        let result = try Self.run(path, ["start"], runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild)
        log("clothod start (\(path)) exited with \(result.status)")
        switch result.status {
        case 0: return
        case 3: throw Failure.holderTooOld(result.stderr.isEmpty ? "The running shells use an older clothod." : result.stderr)
        default: throw Failure.failed(result.stderr.isEmpty ? "clothod start exited with \(result.status)" : result.stderr)
        }
    }

    /// Where the daemon listens, as clothod itself reports it (`status --print-socket`), so the app never
    /// guesses at per-platform temp directories. Nil if this build can't say.
    func socketPath() -> String? {
        guard let path = try? installedPath(), let result = try? Self.run(path, ["status", "--print-socket"], runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild),
              result.status == 0, let socket = result.stdout.split(separator: "\n").last.map(String.init), !socket.isEmpty
        else { return nil }
        return socket
    }

    /// Runs a clothod subcommand (such as `hooks print claude`) with the installed build.
    func runClothod(_ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        try Self.run(try installedPath(), arguments, runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild)
    }

    /// Switches the running daemon to the installed build (`upgrade`: install, stop, start the new build,
    /// verify it took over). The holder and shells are kept. Throws `holderTooOld` for exit code 3.
    func upgrade() throws {
        // The bundled binary installs itself and switches the daemon over, removing the other versions.
        let path = source
        let result = try Self.run(path, ["upgrade"], runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild)
        log("clothod upgrade (\(path)) exited with \(result.status): \(result.stdout) \(result.stderr)")
        switch result.status {
        case 0: return
        case 3: throw Failure.holderTooOld(result.stderr.isEmpty ? "The running shells use an older clothod." : result.stderr)
        default: throw Failure.failed(result.stderr.isEmpty ? "clothod upgrade exited with \(result.status)" : result.stderr)
        }
    }

    /// Stops this daemon for good (holder, shells and all) and deletes its runtime and install directories.
    /// Only for the dev build's private daemon, when it quits.
    func shutdownAndRemove() {
        if let path = try? currentPath() { _ = try? Self.run(path, ["shutdown"], runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild) }
        removeFiles()
    }

    /// Deletes the runtime and install directories and the safe shell beside the runtime dir
    /// (`<runtimeDir>.sh`, see `safeShellPath`), so a test run leaves nothing behind.
    func removeFiles() {
        let safeShell = runtimeDir.flatMap { Self.safeShellPath(runtimeDir: $0, devBuild: devBuild) }
        for path in [runtimeDir, installDir, safeShell].compactMap({ $0 }) { try? FileManager.default.removeItem(atPath: path) }
    }

    /// Ends every workspace (the holder and its shells), then starts the current version.
    func restartClothod() throws {
        let path = try installedPath()
        _ = try Self.run(path, ["shutdown"], runtimeDir: runtimeDir, installDir: installDir, devBuild: devBuild)
        try start()
    }

    /// The PATH a test daemon and its shells get: the system's own directories and nothing of the user's.
    static let safePath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// The shell a test daemon starts in its panes. It ignores its arguments (clothod asks for a login
    /// shell, and a login shell reads the user's profile, which puts their PATH and tools back), sets the
    /// fixed PATH again, and drops `ENV` / `BASH_ENV` so `/bin/sh` reads no startup file either.
    /// The same few lines are in ClothoKit's test helper (TestClothod) on purpose: that one is test-only
    /// code in the kit's test target, this one is app code, and a shared public API isn't worth adding.
    static let safeShellScript = """
        #!/bin/sh
        # Clotho test shell: no arguments, a fixed PATH, no startup files.
        PATH=\(safePath)
        export PATH
        unset ENV BASH_ENV
        exec /bin/sh

        """

    /// Where the safe shell goes for a mac test runtime dir (`/tmp/cmac-…` or `/private/tmp/cmac-…`):
    /// `<runtimeDir>.sh`, beside the dir, so the daemon removing its own dir doesn't take the shell from
    /// under a running pane. Nil for every other dir, and always nil outside a dev build.
    static func safeShellPath(runtimeDir: String, devBuild: Bool) -> String? {
        guard devBuild else { return nil }
        var dir = runtimeDir
        while dir.count > 1, dir.hasSuffix("/") { dir.removeLast() }
        guard dir.hasPrefix("/tmp/cmac-") || dir.hasPrefix("/private/tmp/cmac-"),
              !dir.split(separator: "/").contains("..") else { return nil }
        return dir + ".sh"
    }

    /// The environment clothod runs with. Pure, so tests can check it without starting anything.
    ///
    /// `safeShell` is what `prepareSafeShell` returned. When it's set (only a dev build with one of the
    /// mac role's test dirs: a runtime dir under `/tmp/cmac-` or `/private/tmp/cmac-`, which is what a
    /// dev app started with `-ClothodRuntimeDir /tmp/cmac-…` uses), the daemon gets the safe environment:
    /// the fixed PATH and that shell, so a test pane never runs the user's own tools or startup files
    /// (their agents and hooks among them). Everything else keeps the app's environment as it is: the
    /// release app with any dir, the user's default instance (nil), the dev build's own `clotho-dev`
    /// dir, and any other `-ClothodRuntimeDir` the user chooses.
    static func environment(base: [String: String], runtimeDir: String?, installDir: String?, safeShell: String?) -> [String: String] {
        var environment = base.filter { !$0.key.hasPrefix("HERDR_") && !$0.key.hasPrefix("CLOTHO_") }
        if let runtimeDir { environment["CLOTHOD_RUNTIME_DIR"] = runtimeDir }
        if let installDir { environment["CLOTHOD_INSTALL_DIR"] = installDir }
        // A private runtime dir is a temporary instance: it ends itself, and removes its dir, once unused.
        // It also keeps its own config, so changing settings never writes the user's config.toml.
        if let runtimeDir {
            environment["CLOTHOD_EPHEMERAL"] = "exit"
            environment["CLOTHOD_CONFIG"] = filePath(runtimeDir, "config.toml")
        }
        if let safeShell {
            environment["PATH"] = safePath
            environment["SHELL"] = safeShell
            // The safe shell drops these itself; the fallback shell can't, so they go here too.
            environment["ENV"] = nil
            environment["BASH_ENV"] = nil
        }
        return environment
    }

    /// The shell used when the safe shell can't be written: SHELL must never name a file that isn't
    /// there. `/bin/sh` always exists and, with ENV and BASH_ENV dropped and the fixed PATH, reads no rc
    /// file. It is weaker than the safe shell: clothod starts it as a login shell, so it still reads
    /// /etc/profile and ~/.profile, which nothing in the environment can turn off.
    static let fallbackShell = "/bin/sh"

    /// The SHELL for a daemon with this runtime dir: nil (leave the environment alone) unless this is a
    /// dev build with a test dir; then the safe shell's path, written here, or `fallbackShell` if it
    /// can't be written.
    static func prepareSafeShell(runtimeDir: String?, devBuild: Bool) -> String? {
        guard let path = runtimeDir.flatMap({ safeShellPath(runtimeDir: $0, devBuild: devBuild) }) else { return nil }
        if writeSafeShell(at: path) { return path }
        log("clothod: couldn't write the test shell at \(path); its panes get \(fallbackShell)")
        return fallbackShell
    }

    /// Writes the safe shell (executable), creating its parent directory (a nested runtime dir's parent
    /// may not exist yet), unless it's already there with the same content. False if it isn't there,
    /// complete and executable, afterwards.
    private static func writeSafeShell(at path: String) -> Bool {
        let files = FileManager.default
        let data = Data(safeShellScript.utf8)
        let ready = { files.contents(atPath: path) == data && files.isExecutableFile(atPath: path) }
        if ready() { return true }
        try? files.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        _ = files.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o755])
        try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return ready()
    }

    static func run(_ executable: String, _ args: [String], runtimeDir: String?, installDir: String? = nil, devBuild: Bool) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let safeShell = prepareSafeShell(runtimeDir: runtimeDir, devBuild: devBuild)
        process.environment = environment(base: ProcessInfo.processInfo.environment, runtimeDir: runtimeDir, installDir: installDir, safeShell: safeShell)
        // Files, not pipes: `start` forks the daemon, which must not hold a pipe we wait on.
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("clothod-\(UUID().uuidString).out")
        let err = out.deletingPathExtension().appendingPathExtension("err")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        FileManager.default.createFile(atPath: err.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.removeItem(at: err)
        }
        process.standardOutput = try FileHandle(forWritingTo: out)
        process.standardError = try FileHandle(forWritingTo: err)
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let read = { (url: URL) in (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        return (process.terminationStatus, read(out), read(err))
    }
}
