@testable import Clotho
import XCTest

/// The environment the app gives clothod (LocalDaemon.environment): the mac role's test dirs under
/// `/tmp/cmac-` get a fixed PATH and a shell that reads no startup files; every other dir keeps the
/// app's own. Nothing here starts a daemon or writes a file.
final class LocalDaemonEnvironmentTests: XCTestCase {
    private let base = [
        "PATH": "/Users/someone/.local/bin:/opt/homebrew/bin:/usr/bin:/bin",
        "SHELL": "/bin/zsh",
        "HOME": "/Users/someone",
        "CLOTHO_PANE": "7",
        "HERDR_X": "1",
    ]

    private func environment(_ runtimeDir: String?, installDir: String? = nil) -> [String: String] {
        LocalDaemon.environment(base: base, runtimeDir: runtimeDir, installDir: installDir)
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
        XCTAssertEqual(LocalDaemon.safeShellPath(runtimeDir: "/tmp/cmac-x/"), "/tmp/cmac-x.sh")
        XCTAssertEqual(LocalDaemon.safeShellPath(runtimeDir: "/tmp/cmac-x/rt"), "/tmp/cmac-x/rt.sh")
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
        XCTAssertNil(LocalDaemon.safeShellPath(runtimeDir: dir))
    }

    func testOtherDirsAreUntouched() {
        for dir in ["/Users/someone/clotho-side", "/tmp/clotho-dev", "/tmp/cmac", "/tmp/clt-x", "/var/tmp/cmac-x",
                    "tmp/cmac-x", "/tmp/cmac-x/../../Users/someone/rt"] {
            let env = environment(dir)
            XCTAssertEqual(env["PATH"], base["PATH"], dir)
            XCTAssertEqual(env["SHELL"], base["SHELL"], dir)
            XCTAssertNil(LocalDaemon.safeShellPath(runtimeDir: dir), dir)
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
}
