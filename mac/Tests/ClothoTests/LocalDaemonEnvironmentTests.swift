@testable import Clotho
import XCTest

/// The environment the app gives clothod (LocalDaemon.environment): the mac role's test dirs under
/// `/tmp/cmac-` get a fixed PATH and a shell that reads no startup files; every other dir keeps the
/// app's own, and so does every dir in the release app. Nothing here starts a daemon; the tests that
/// write the shell use their own dir under `/tmp/cmac-` and remove it.
final class LocalDaemonEnvironmentTests: XCTestCase {
    private let base = [
        "PATH": "/Users/someone/.local/bin:/opt/homebrew/bin:/usr/bin:/bin",
        "SHELL": "/bin/zsh",
        "HOME": "/Users/someone",
        "CLOTHO_PANE": "7",
        "HERDR_X": "1",
    ]

    /// The environment for a runtime dir, with the shell `prepareSafeShell` would choose when the
    /// write succeeds (the path itself), without writing anything.
    private func environment(_ runtimeDir: String?, installDir: String? = nil, devBuild: Bool = true) -> [String: String] {
        let safeShell = runtimeDir.flatMap { LocalDaemon.safeShellPath(runtimeDir: $0, devBuild: devBuild) }
        return LocalDaemon.environment(base: base, runtimeDir: runtimeDir, installDir: installDir, safeShell: safeShell)
    }

    /// A fresh dir of this test's own under /tmp/cmac-, removed when the test ends.
    private func scratchDir() -> String {
        let dir = "/tmp/cmac-ldenv-\(getpid())-\(UUID().uuidString.prefix(8))"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    func testTestDirGetsTheSafeEnvironment() {
        let env = environment("/tmp/cmac-x")
        XCTAssertEqual(env["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        XCTAssertEqual(env["SHELL"], "/tmp/cmac-x.sh")
        XCTAssertEqual(env["CLOTHOD_RUNTIME_DIR"], "/tmp/cmac-x")
        XCTAssertEqual(env["CLOTHOD_EPHEMERAL"], "exit")
        XCTAssertEqual(env["CLOTHOD_CONFIG"], "/tmp/cmac-x/config.toml")
        XCTAssertEqual(env["HOME"], "/Users/someone")
    }

    func testPrivateTmpTestDirGetsTheSafeEnvironment() {
        let env = environment("/private/tmp/cmac-x")
        XCTAssertEqual(env["PATH"], LocalDaemon.safePath)
        XCTAssertEqual(env["SHELL"], "/private/tmp/cmac-x.sh")
    }

    func testTheShellIsBesideTheDirNotInside() {
        XCTAssertEqual(LocalDaemon.safeShellPath(runtimeDir: "/tmp/cmac-x/", devBuild: true), "/tmp/cmac-x.sh")
        XCTAssertEqual(LocalDaemon.safeShellPath(runtimeDir: "/tmp/cmac-x/rt", devBuild: true), "/tmp/cmac-x/rt.sh")
    }

    func testDefaultInstanceIsUntouched() {
        let env = environment(nil)
        XCTAssertEqual(env["PATH"], base["PATH"])
        XCTAssertEqual(env["SHELL"], base["SHELL"])
        XCTAssertNil(env["CLOTHOD_RUNTIME_DIR"])
        XCTAssertNil(env["CLOTHOD_EPHEMERAL"])
        XCTAssertNil(env["CLOTHOD_CONFIG"])
    }

    func testDevBuildDirIsUntouched() {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("clotho-dev")
        let env = environment(dir, installDir: dir + "-bin")
        XCTAssertEqual(env["PATH"], base["PATH"])
        XCTAssertEqual(env["SHELL"], base["SHELL"])
        XCTAssertEqual(env["CLOTHOD_INSTALL_DIR"], dir + "-bin")
        XCTAssertEqual(env["CLOTHOD_EPHEMERAL"], "exit")
        XCTAssertNil(LocalDaemon.safeShellPath(runtimeDir: dir, devBuild: true))
    }

    func testOtherDirsAreUntouched() {
        for dir in ["/Users/someone/clotho-side", "/tmp/clotho-dev", "/tmp/cmac", "/tmp/clt-x", "/var/tmp/cmac-x",
                    "tmp/cmac-x", "/tmp/cmac-x/../../Users/someone/rt"] {
            let env = environment(dir)
            XCTAssertEqual(env["PATH"], base["PATH"], dir)
            XCTAssertEqual(env["SHELL"], base["SHELL"], dir)
            XCTAssertNil(LocalDaemon.safeShellPath(runtimeDir: dir, devBuild: true), dir)
        }
    }

    func testAppVariablesAreStillFilteredOut() {
        for dir in [nil, "/tmp/cmac-x"] as [String?] {
            let env = environment(dir)
            XCTAssertNil(env["CLOTHO_PANE"])
            XCTAssertNil(env["HERDR_X"])
        }
    }

    func testTheShellScriptIsNotALoginShellAndSetsPath() {
        let script = LocalDaemon.safeShellScript
        let lines = script.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "#!/bin/sh")
        XCTAssertTrue(lines.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        XCTAssertTrue(lines.contains("export PATH"))
        XCTAssertTrue(lines.contains("unset ENV BASH_ENV"))
        // The last command starts a plain /bin/sh: no arguments passed on, no login flag.
        XCTAssertEqual(lines.last, "exec /bin/sh")
        XCTAssertTrue(script.hasSuffix("\n"))
        XCTAssertFalse(script.contains("$@"))
        XCTAssertFalse(script.contains("-l"))
        XCTAssertFalse(script.contains("--login"))
    }

    // MARK: Dev builds only

    func testTheReleaseAppNeverGetsTheSafeEnvironment() {
        for dir in ["/tmp/cmac-x", "/private/tmp/cmac-x", "/tmp/cmac-x/rt"] {
            XCTAssertNil(LocalDaemon.safeShellPath(runtimeDir: dir, devBuild: false), dir)
            let env = environment(dir, devBuild: false)
            XCTAssertEqual(env["PATH"], base["PATH"], dir)
            XCTAssertEqual(env["SHELL"], base["SHELL"], dir)
            XCTAssertEqual(env["CLOTHOD_RUNTIME_DIR"], dir)
        }
    }

    func testTheReleaseAppWritesNoShell() {
        let dir = scratchDir() + "/rt"
        XCTAssertNil(LocalDaemon.prepareSafeShell(runtimeDir: dir, devBuild: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + ".sh"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: (dir as NSString).deletingLastPathComponent))
    }

    func testTheTestRunnerIsNotADevBuild() {
        // The default a LocalDaemon gets (the bundle's ClothoDevBuild) is false anywhere but Clotho Dev.app.
        XCTAssertFalse(LocalDaemon.isDevBuild)
        XCTAssertFalse(LocalDaemon(source: "/usr/bin/true", runInPlace: true, runtimeDir: "/tmp/cmac-x").devBuild)
    }

    // MARK: Writing the shell

    func testANestedRuntimeDirGetsItsParentAndTheShell() throws {
        let dir = scratchDir() + "/a/rt"
        XCTAssertFalse(FileManager.default.fileExists(atPath: (dir as NSString).deletingLastPathComponent))
        let shell = LocalDaemon.prepareSafeShell(runtimeDir: dir, devBuild: true)
        XCTAssertEqual(shell, dir + ".sh")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: dir + ".sh"))
        XCTAssertEqual(FileManager.default.contents(atPath: dir + ".sh"), Data(LocalDaemon.safeShellScript.utf8))
        // A second call finds it there and leaves it.
        XCTAssertEqual(LocalDaemon.prepareSafeShell(runtimeDir: dir, devBuild: true), dir + ".sh")
    }

    func testAFailedWriteFallsBackToBinShNotAMissingFile() throws {
        // The shell's parent is a regular file, so neither the directory nor the shell can be made.
        let root = scratchDir()
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: root + "/blocker", contents: Data()))
        let dir = root + "/blocker/rt"
        let shell = LocalDaemon.prepareSafeShell(runtimeDir: dir, devBuild: true)
        XCTAssertEqual(shell, "/bin/sh")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + ".sh"))
        var withRC = base
        withRC["ENV"] = "/Users/someone/.shrc"
        withRC["BASH_ENV"] = "/Users/someone/.bashenv"
        let env = LocalDaemon.environment(base: withRC, runtimeDir: dir, installDir: nil, safeShell: shell)
        XCTAssertEqual(env["SHELL"], "/bin/sh")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: try XCTUnwrap(env["SHELL"])))
        XCTAssertEqual(env["PATH"], LocalDaemon.safePath)
        XCTAssertNil(env["ENV"])
        XCTAssertNil(env["BASH_ENV"])
    }

    func testRemovingTheDaemonsFilesRemovesTheShell() throws {
        let root = scratchDir()
        let dir = root + "/rt", install = root + "/bin"
        for path in [dir, install] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        XCTAssertEqual(LocalDaemon.prepareSafeShell(runtimeDir: dir, devBuild: true), dir + ".sh")
        var daemon = LocalDaemon(source: "/usr/bin/true", runInPlace: true, runtimeDir: dir, installDir: install)
        daemon.devBuild = true
        daemon.removeFiles()
        for path in [dir, install, dir + ".sh"] { XCTAssertFalse(FileManager.default.fileExists(atPath: path), path) }
    }
}
