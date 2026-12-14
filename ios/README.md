# Clotho for iOS

The iPhone and iPad client for clothod. There is no daemon on the device, so every machine is remote:
the app connects over SSH (SwiftNIO SSH), installs or upgrades clothod on the machine if needed, and
speaks [docs/protocol.md](../docs/protocol.md) over `clothod bridge` ([docs/remote.md](../docs/remote.md)).
Workspaces, tabs and their shells live on the machine, so closing or backgrounding the app costs nothing. On return, each pane
resubscribes from the seq it reached and resumes in live or replay mode.

## Build and test

Needs Xcode 26 or later and XcodeGen (`brew install xcodegen`; without Homebrew, the release zip unpacked in
`~/Builds/tools/xcodegen`, which the scripts find). The Xcode project is generated from `project.yml`. The
builds and tests run on the build Mac (`scripts/clotho-build ios ios/build.sh test` from the repo root, Xcode 27,
iOS 27 simulators); the laptop Mac (Xcode 26) still works.

```sh
./build.sh          # generate the project and build for the booted simulator
./build.sh test     # unit, integration and UI tests
```

Tests never use the deployed push relay: `./build.sh test` builds the app without its URL and says so
("push relay: none in this test build"), then fails if the built app's Info.plist has one after all. See
"Push alerts" for the two tests that opt in.

**Private settings.** The signing team, the push relay's URL and the APNs key ID are never in the repo. They
come from the environment: `CLOTHO_TEAM_ID`, `CLOTHO_RELAY_URL` and `CLOTHO_APNS_KEY_ID`, kept on the dev box in
`~/.config/clotho/local.env` and passed to the build Mac by `scripts/clotho-build`. `project.yml` takes the
team from `CLOTHO_TEAM_ID`; the app reads the relay URL (Info.plist `ClothoRelayURL`) and the Keychain group's
team prefix (`AppIdentifierPrefix`) from its Info.plist. A build without them works, with push alerts off.
`./build.sh test` drops `CLOTHO_RELAY_URL` on purpose.

The app uses `../ClothoKit` (model, ModelStore, ClothodBackend, RemoteInstaller), SwiftTerm and
swift-nio-ssh, and bundles `../clothod/dist` (manifest.json plus one clothod per platform) to install on
machines. App Store validation rejects other platforms' executables inside an iOS app, so a pre-build
step (`scripts/pack-dist.py`) deflates each build into `build-resources/dist`, and the app inflates the
exact bytes into Caches on first use (`DistBundle.swift`).

## TestFlight

```sh
./scripts/testflight.sh              # Release archive, team $CLOTHO_TEAM_ID, upload to App Store Connect
./scripts/testflight.sh --dry-run    # archive only
./scripts/testflight.sh --no-upload  # archive and export the signed .ipa, no upload
```

It needs `CLOTHO_TEAM_ID` and an https `CLOTHO_RELAY_URL` in the environment (`scripts/testflight-remote` passes
them) and refuses to archive without them; after archiving it checks that the app's relay URL and Keychain team
prefix match them, and it fills the team into a copy of `scripts/ExportOptions.plist`.

Signing: the archive uses the team's Apple Development identity, and the export the cloud-managed Apple
Distribution certificate, through the App Store Connect API key (`-allowProvisioningUpdates`),
so no Xcode account needs to be signed in. Over SSH the script unlocks the build Mac's build keychain
(`~/Library/Keychains/clotho-build.keychain-db`, password in `~/.config/clotho/build-keychain-pw`) when it
exists, else the login keychain with `~/.keychain_pw` (the laptop Mac).

App Store Connect app: "Clotho: Remote Terminal" (bundle ID `nyc.amin.clotho`, SKU `clotho-ios`). The internal group "Personal testing" has automatic distribution on, so each upload reaches
its testers once Apple finishes processing. The app declares no non-exempt encryption
(`ITSAppUsesNonExemptEncryption = NO`; SSH runs on Apple's CryptoKit).

## Tailnet test (CLOTHO_TAILNET builds)

Phase 0 of PLAN.md's "Built-in Tailscale": Clotho's own tailnet node (`../ClothoKit/Tailnet`), in debug builds
made with `CLOTHO_TAILNET=1` only. Default builds and TestFlight never link it: `build.sh` and `testflight.sh`
run `scripts/check-no-tailnet.sh` on the app and both extensions, and the extensions never link it at all.

```sh
ClothoKit/scripts/build-tailnet.sh --slices "ios-arm64 iossim-arm64"   # once per mirror, from the repo root
CLOTHO_TAILNET=1 ./build.sh                                             # fails with a clear message without it
CLOTHO_TAILNET=1 ./build.sh test "" -only-testing:ClothoTests/TailnetNodeAppTests \
  -only-testing:ClothoTests/TailnetKeychainStoreTests -only-testing:ClothoTests/SSHDialTests \
  -only-testing:ClothoUITests/TailnetUITests
./scripts/tailnet-size.sh   # Release sizes with and without the node, linker warnings, required-reason imports
```

**The screen** (Settings > Developer > Tailnet Test, or `-TailnetTest YES` at launch): Start/Stop, sign-in in
an ephemeral `ASWebAuthenticationSession` sheet that closes itself once the node runs, the peers, Dial (shows
the first line the peer sends) and SSH Handshake (the host key's fingerprint), "Route SSH through this node"
(every machine's SSH then goes over the tailnet: `SSHSession.socketDialer`, an fd handed to NIO with
`withConnectedSocket`), and the foreground check. The node starts on a background queue, never the main thread.

**State** is in the Keychain (`TailnetKeychainStore`, after first unlock, this device only), one item per tsnet
state key, in service `nyc.amin.clotho.tailnet-dev` (debug), `-test` (any loopback control server, and the
tests) or `nyc.amin.clotho.tailnet` (release, unused yet). `-CleanState` wipes dev and test. The node dir
(Application Support/Clotho/tailnet-dev) holds only tsnet's other files. Nodes aren't ephemeral, even in
debug builds: an ephemeral node's clean shutdown logs it out, and recreating it would need a new sign-in.

**Launch arguments** (UserDefaults): `-TailnetControlURL` (empty: Tailscale's; a loopback one is test mode,
which stays on until a relaunch), `-TailnetDir`, `-TailnetHostname` (default `clotho-<model>-dev`),
`-TailnetAutoStart YES` (logs launch to Running and to the first probe dial), `-TailnetProbe host:port`,
`-TailnetForceRecreate YES` (every foreground; the screen's toggle is one-time), `-TailnetVerbose YES`.

**Foreground.** On background the node is left alone. On every foreground the app checks it (Running, and a
status call answering within 2 s) and dials the probe target within 3 s. If either fails it stops the node
without waiting (tailscale#21353) and starts a new one on the same Keychain store, revoking the old node's
write access first, then records how long until Running and until the probe dials (the Foreground list,
and one `tailnet: foreground` log line).

**Tests**, all offline. `build.sh test` with `CLOTHO_TAILNET=1` also runs `scripts/tailnet-test-net.sh start`.
That starts two clothod `testctl` control servers (one signs nodes in, one with `--require-auth`) and a
`tailnet-testpeer` that forwards its tailnet port 22 to the throwaway sshd on 127.0.0.1:2222, all in
/tmp/cki-tailnet, which `cleanup-dev.sh` stops and removes. Nothing joins a real tailnet or talks to
Tailscale. `TailnetNodeAppTests` covers Running with the state in the Keychain, a restart without a new login,
a dial, SSH with a full login over the node, the foreground recreate and the healthy case, and a refused start
that never blocks the main thread. `TailnetUITests` covers the sign-in sheet and a forced recreate across a trip
to the background. `TailnetKeychainStoreTests` and `SSHDialTests` need no node and run in every build.

**On a physical iPhone** (not done yet; it needs the user's separate test tailnet): build with `CLOTHO_TAILNET=1`
signed for the device. Launch with `-TailnetAutoStart YES -TailnetProbe <machine>:22`, sign in, then lock the
phone for 30 s, 5 min and 30 min, unlocking each time. Read the Foreground timings: usable within 10 s of
foreground, and the UI never blocked.

## Layout

- `Clotho/Machines`: the machine list (JSON in Application Support; plain Codable records with stable
  ids and `modifiedAt`, ready for CloudKit sync) and the editor.
- `Clotho/SSH`: Keychain keys (Ed25519, or P-256 in the Secure Enclave; never synced), host keys
  (trust on first use, refused with a warning when they change), `SSHSession` (connection, exec
  channels, a socketpair glued to the bridge channel), `NIOCommandRunner` (ClothoKit's
  RemoteCommandRunner) and `SSHTransport` (ClothoKit's ClothodTransport).
- `Clotho/Session`: one `MachineConnection` per machine, the workspace/tab list, and the full-screen
  pane screen (pane strip, tab menu, actions, ⌘ shortcuts).
- `Clotho/Terminal`: `PaneHostView` (SwiftTerm fed from OUTPUT/SNAPSHOT, the emulator's own query
  replies dropped as in the Mac's PaneView) and the key bar.

## Development setups

**Local Mac (dev)**, simulator only. Simulator apps share the Mac's filesystem, so this machine uses
ClothoKit's Unix socket transport to a clothod on the Mac:

```sh
cp ../clothod/target/release/clothod /tmp/cki-ios-bin/clothod
/tmp/cki-ios-bin/clothod start --runtime-dir /tmp/cki-ios --ephemeral   # socket: /tmp/cki-ios/clothod.sock
/tmp/cki-ios-bin/clothod shutdown --runtime-dir /tmp/cki-ios  # when done
```

**Test install directories.** Machines added in Debug builds default to a separate clothod on the
remote side (toggle in the machine editor), so testing never touches the daemon the machine already
runs: install dir `$HOME/.local/share/clotho-ios-dev/bin`, runtime dir `/tmp/clothod-ios-dev-$(id -u)`.
Stop it with:

```sh
ssh <host> 'CLOTHOD_RUNTIME_DIR=/tmp/clothod-ios-dev-$(id -u) ~/.local/share/clotho-ios-dev/bin/*/clothod shutdown'
```

**SSH integration tests** (`ClothoTests/SSHIntegrationTests`, `ClothoUITests/RemoteUITests`) read their
target from `/tmp/clotho-ios-sshtest` and skip without it. `scripts/ssh-test-server.sh` starts a
throwaway sshd on 127.0.0.1:2222. It runs as you, uses only files in that directory, and changes
nothing on the system; `scripts/ssh-test-server.sh stop` ends it.

**Test daemons can't start real agent CLIs.** `build.sh test` starts its daemon with a fixed `PATH`
(`/usr/bin:/bin:/usr/sbin:/sbin`) and `SHELL=/tmp/cki-ios.sh`, a file that sets that `PATH` and becomes a
`/bin/sh` that reads no rc files; the test sshd sets the same pair (`SetEnv`, with
`/tmp/clotho-ios-sshtest/safe-shell`) for the daemons the app installs over it. Before any test runs,
`build.sh` asks both shells for `agy`, `claude`, `codex` and `copilot` and stops the run if one resolves.
A machine named in `host` or `ui-host` is not covered: its daemon runs with that account's own shell.
So what a UI test types in a pane runs in `/bin/sh`, not zsh: write it for a POSIX shell. One difference
that bit: `a && cd dir && job &` puts the whole list in a background subshell, `cd` included, so the pane's
shell never changes directory (zsh backgrounds only `job`). Put the job after a `;`.

**The stand-in for Antigravity's `agy`** (`scripts/fake-agy`). `build.sh test` copies it to `/tmp/cki-ios-agy`
(made new for every run; `scripts/cleanup-dev.sh` removes it). It is a `/bin/sh` file that starts nothing and
answers nothing real: `ClothoUITests/AgentAnswerUITests` types its absolute path in a Pane (it is on no
`PATH`, so the check above stays as it is), then the lines it takes. `!ask` reports the question in `ask.json`
through `clothod report --antigravity-hook` to the test daemon, so nothing is installed into `~/.gemini`;
`?pick kitty paste` draws the picker's list (`pick.screen`, again whenever the Pane changes size) and appends
every byte it is sent to `agy.keys`; any other line is printed as an OSC sequence (the test sends agy's own
`7501;state=blocked:…`). A UI test can't read a Pane's text, so the stand-in notes each step in `agy.log`, and
the test reads that and `agy.keys` from the Mac's `/tmp`. `build.sh` writes `/tmp/cki-ios-agy/has-answer` only
when the tested clothod has `agent.answer` (0.1.40); without it the two end-to-end tests skip and the tests on
made-up agents still run. To run them against a clothod built from the checkout, on the build Mac:

```sh
(cd clothod && DIST_DIR=target/dist-dev scripts/dist.sh --dev)
CLOTHOD_DIST=$PWD/clothod/target/dist-dev ios/build.sh test "" -only-testing:ClothoUITests/AgentAnswerUITests
```

To aim the tests at another machine, write its host and port to `/tmp/clotho-ios-sshtest/host` and
`port`, and `user@host` to `ui-host` for the UI test.

### The test key on the dev box

The integration tests log in with `/tmp/clotho-ios-sshtest/client`. Its public key (comment
`clotho-ios-dev-test`) was added to `user@devbox:~/.ssh/authorized_keys` on 2026-10-26, with the
user's approval. To remove it:

```sh
ssh user@devbox "sed -i '/clotho-ios-dev-test$/d' ~/.ssh/authorized_keys"
```

Over the tailnet, the dev box uses Tailscale SSH, which accepts the "none" method and never checks client
keys. Key authentication is therefore exercised against the local test sshd, and the wrong-key test
skips on the dev box.

## Notes

- XCUITest waits for the app to go idle, and SwiftTerm's blinking caret is a repeating animation that
  never does. UI tests launch with `-UITesting`, which turns UIView animations off.
- The PTY follows the last typer's viewport (protocol.md, Resize), so typing on the phone resizes the
  pane to the phone. Other clients letterbox. A pane sized larger by another client is scaled down to
  fit here.
- The Agents list (top of the home screen) reads each pane's `agent` field. Launch with
  `-FakeAgents YES` to give agent-less panes made-up states for UI work. With `-FakeAgentKinds YES` as well they
  are of every kind (the other coding agents, a script's report, a program's notification) and the running
  ones show a progress. With `-FakeAgentKind <kind>` (DEBUG builds) every made-up agent is that kind. Pull to
  refresh connects to every machine. Agents that start needing you post a local notification while the app runs.
- Quick replies: swipe or long-press a waiting agent for Reply (1/2/3/Enter/Esc for permission prompts, or
  text plus Enter). They go through clothod's `pane.keys`, which encodes keys for the pane's modes (a
  bare CR doesn't submit under the kitty keyboard protocol). Daemons without the `pane.keys` feature in
  hello get "Update clothod to reply" and never a raw-CR fallback. `ClothoUITests/QuickReplyUITests`
  replies to a real Claude Code in a dev pane; start it with `--setting-sources project,local` so
  user-level permission hooks (AgentHQ) don't answer the prompt first.
- An Antigravity agent that asks with its picker shows the question and its options in the Pane's bar, the
  Briefing and the triage deck, and they can be answered there. Its row on the Agents tab and in the iPad's
  sidebar stays a row: the question is its summary, and a tap opens the Pane. Answers go
  through clothod's `agent.answer` (0.1.40): an option, a Write-in of up to 512 characters, or Skip Question.
  One tap is one send and nothing is sent again by itself. Where it can't be answered from the app (an older
  daemon, a multi-select question, several questions, the picker not up yet) the options are plain text with
  "Answer in the terminal". To look at every state without Antigravity, launch a DEBUG build with
  `-FakeAgents YES -FakeAgentAnswer <scenario>`: every Pane without an agent gets a made-up Antigravity that
  asks, and answers go to a made-up sender that shows what it was told ("sent 2: option 1", identifier
  `fakeAnswerLog`). The scenarios are `options`, `long`, `viewonly`, `multi`, `several`, `running`, `offline`,
  `slow`, and `refuse-stale`, `refuse-not_showing`, `refuse-unsupported`, `refuse-busy`
  (`FakeAgents.answerScenarios` says what each is). `-AnswerSettle <seconds>` (DEBUG) makes a newly shown
  question take no tap for that long, in place of the usual half second.
- Not built yet: CloudKit sync of the machine list.

## Push alerts

Agent alerts while the app is closed; the design is docs/push.md.

- `relay/`: the Cloudflare Worker relay (plain JS). `cd relay && npm test` runs its tests; `node dev.js`
  runs it locally, delivering to the booted simulator with `simctl push`. Deploy with `cd relay && npm run deploy`
  (`deploy.sh`), never a bare `wrangler deploy`: it passes the team and APNs key IDs from `CLOTHO_TEAM_ID` and
  `CLOTHO_APNS_KEY_ID`, which aren't in `wrangler.toml`.
- `ClothoNotify/`: the notification service extension that decrypts alerts. It and the push
  entitlements come from `push.yml`, included only with `PUSH=YES` (`build.sh` sets it), so device and
  TestFlight builds don't touch the developer account's identifiers until push is set up there.
- The relay URL is built in from `CLOTHO_RELAY_URL` (Info.plist `ClothoRelayURL`,
  `PushRegistrar.deployedRelay`); a build without it has push alerts off and logs so. `-PushRelay <url>`
  overrides it, e.g. with the dev relay. Each machine has an "Agent alerts" switch, and "Send test alert" on its screen.
- Tests have no relay unless they opt in, so a test run can't register the simulator with the deployed relay
  or hand the test daemon a handle to push through. Two checks:
  - In the app (`PushRegistrar.relay(override:builtIn:underTest:realRelayAllowed:)`): under test (a
    `-UITesting` launch, or the unit tests' host app) the built-in relay isn't used. `-PushRelay <url>` still
    wins, and `-PushRealRelay YES` allows the built-in one for that launch.
  - In `build.sh test`: it unsets `CLOTHO_RELAY_URL` before building, prints which it did, and after the run
    exits 1 if the test app's Info.plist still has a `ClothoRelayURL`. `/tmp/clotho-ios-push-e2e` (a file or a
    folder) keeps the URL in the build.
- End to end, on request (needs the network and Apple): `touch /tmp/clotho-ios-push-e2e` runs
  `PushUITests.testRealSandboxPushIsDecrypted` (the app sends itself an alert through the deployed relay).
  Both real tests pass `-PushRealRelay YES`; every other test of that run still has no relay.
  For an alert from clothod itself: start the dev daemon with `CLOTHOD_TEST_PUSH_FAST=1`, create
  `/tmp/clotho-ios-push-e2e/agent`, run `PushUITests/testAgentAlertFromClothod`, and once it writes
  `/tmp/clotho-ios-push-e2e/ready` (the app is registered and in the background), run
  `scripts/fake-agent.py`. Then `scripts/cleanup-dev.sh` and remove `/tmp/clotho-ios-push-e2e`.

