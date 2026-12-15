#!/bin/zsh
# Builds Clotho for the simulator. Usage: ./build.sh [build|test] [simulator id] [xcodebuild args...]
# (e.g. ./build.sh test "" -only-testing:ClothoTests/SSHIntegrationTests).
# `test` starts the "Local Mac (dev)" clothod first and always runs scripts/cleanup-dev.sh afterwards, so no
# test daemon outlives the run. Test daemons get a fixed PATH and a SHELL with no rc files, and the run stops
# before any test if agy, claude, codex or copilot resolves in their shell.
# `test` also puts a stand-in for Antigravity's agy in /tmp/cki-ios-agy (scripts/fake-agy), for
# ClothoUITests/AgentAnswerUITests; its end-to-end tests run only when the tested clothod has agent.answer, and
# the one that answers two questions a step at a time only when it has agent.answer.steps.
# CLOTHO_TAILNET=1 also links Clotho's own tailnet node (tailnet.yml) and its debug-only Tailnet Test screen; it
# needs ../ClothoKit/Tailnet/build/ClothoTailnet.xcframework (ClothoKit/scripts/build-tailnet.sh). With `test` it
# also starts the offline test tailnet (scripts/tailnet-test-net.sh). Every other build checks that the app
# doesn't link the node (scripts/check-no-tailnet.sh).
# Privacy manifests (scripts/check-privacy.py): the committed ones are linted before xcodegen runs, and every build
# checks that the app and both extensions carry their own PrivacyInfo.xcprivacy declaring every required-reason
# API their executables import.
# `test` builds the app without the push relay's URL (it unsets CLOTHO_RELAY_URL), so no test run can register
# with the deployed relay or send through it; afterwards it checks the built app's Info.plist has none and fails
# if it does. /tmp/clotho-ios-push-e2e (a file or a folder) opts in, for the real push tests (README, "Push alerts").
# Exits with xcodebuild's status (non-zero on a build error or a failed test), or 1 from a failed check.
cd "$(dirname "$0")"
# Where Homebrew has no xcodegen (the build Mac), the release zip lives in ~/Builds/tools.
# The signing team and the push relay URL come from the environment (CLOTHO_TEAM_ID, CLOTHO_RELAY_URL; see
# project.yml), which scripts/clotho-build passes from the dev box's private settings. Without them the app
# still builds, with push registration off.
[ -x "$HOME/Builds/tools/xcodegen/bin/xcodegen" ] && PATH=$HOME/Builds/tools/xcodegen/bin:$PATH
action=${1:-build}
sim=${2:-$(xcrun simctl list devices booted | grep -m1 -o '[0-9A-F-]\{36\}')}
# CLOTHOD_DIST=<dir> bundles (and tests against) that clothod dist instead of the release in clothod/dist, e.g.
# CLOTHOD_DIST=$PWD/../clothod/target/dist-dev after `DIST_DIR=target/dist-dev clothod/scripts/dist.sh --dev`.
export CLOTHOD_DIST=${CLOTHOD_DIST:-$PWD/../clothod/dist}
# Simulator builds include push alerts (push.yml); see docs/push.md.
# The packed clothod builds land here at build time; xcodegen needs the folder to exist (it is gitignored).
mkdir -p build-resources/dist
tailnet=NO
if [ "${CLOTHO_TAILNET:-}" = 1 ]; then
  xcf=../ClothoKit/Tailnet/build/ClothoTailnet.xcframework
  if [ ! -f $xcf/Info.plist ] || ! ls -d $xcf/ios-arm64*-simulator >/dev/null 2>&1; then
    echo "error: CLOTHO_TAILNET=1 needs ClothoKit/Tailnet/build/ClothoTailnet.xcframework with a simulator slice:" \
      "run ClothoKit/scripts/build-tailnet.sh --slices \"ios-arm64 iossim-arm64\" first" >&2
    exit 1
  fi
  tailnet=YES
fi
unset CLOTHO_TAILNET
python3 -I scripts/check-privacy.py sources || exit 1
PUSH=YES WIDGET=YES LIVE_ACTIVITY=YES TAILNET=$tailnet xcodegen generate --quiet
# Pack before xcodebuild, not only in its pre-build phase: Xcode plans the resource copy before that phase
# runs, so the first build after a new clothod release would otherwise bundle the previous one.
python3 scripts/pack-dist.py "$CLOTHOD_DIST" build-resources/dist || exit 1
app=build/Build/Products/Debug-iphonesimulator/Clotho.app
# The relay URL the built app carries (Info.plist ClothoRelayURL); empty when it has none or isn't built.
built_relay() { /usr/libexec/PlistBuddy -c 'Print :ClothoRelayURL' $app/Info.plist 2>/dev/null; }
real_relay=NO
if [ "$action" = test ]; then
  if [ -e /tmp/clotho-ios-push-e2e ]; then
    real_relay=YES
    echo "push relay: /tmp/clotho-ios-push-e2e exists, so this test build keeps CLOTHO_RELAY_URL (real push tests)"
  else
    unset CLOTHO_RELAY_URL
    echo "push relay: none in this test build (CLOTHO_RELAY_URL unset; touch /tmp/clotho-ios-push-e2e to keep it)"
    # An earlier build's Info.plist may carry the URL, and an incremental build may not write it again: remove
    # it, so this build has to.
    if [ -n "$(built_relay)" ]; then rm -f $app/Info.plist; fi
  fi
  trap 'scripts/cleanup-dev.sh' EXIT
  mkdir -p /tmp/cki-ios-bin && rm -f /tmp/cki-ios-bin/clothod && cp "$CLOTHOD_DIST/macos-aarch64/clothod" /tmp/cki-ios-bin/clothod
  # The stand-in for Antigravity's agy (scripts/fake-agy; ClothoUITests/AgentAnswerUITests types its absolute
  # path in a Pane). It is not named on any PATH, so the agent check below stays as it is. Each file is written
  # under another name first, like the shell file below, and the folder is made new for every run.
  # scripts/cleanup-dev.sh removes it. The marker has-answer is there only when this clothod has agent.answer
  # (0.1.40): without it the end-to-end tests skip, and the tests on made-up agents still run. The marker
  # has-steps is there only when it also has agent.answer.steps (0.1.41): without it the end-to-end test that
  # answers a call of two questions a step at a time (the stand-in's `?quiz`, scripts/fake-agy/quiz.sh) skips.
  agy_dir=/tmp/cki-ios-agy
  rm -rf $agy_dir && mkdir -p $agy_dir || exit 1
  for f in scripts/fake-agy/*(.N); do
    cp $f $agy_dir/.${f:t}.$$ && chmod 755 $agy_dir/.${f:t}.$$ && mv -f $agy_dir/.${f:t}.$$ $agy_dir/${f:t} || exit 1
  done
  if [ ! -x $agy_dir/agy ]; then
    echo "error: the stand-in agy ($agy_dir/agy) is missing or not executable" >&2
    exit 1
  fi
  if grep -a -q agent.answer /tmp/cki-ios-bin/clothod; then
    : > $agy_dir/has-answer
    echo "stand-in agy: in $agy_dir; this clothod has agent.answer, so the end-to-end answer tests run"
  else
    echo "stand-in agy: in $agy_dir; this clothod has no agent.answer, so the end-to-end answer tests skip"
  fi
  if grep -a -q agent.answer.steps /tmp/cki-ios-bin/clothod; then
    : > $agy_dir/has-steps
    echo "stand-in agy: this clothod has agent.answer.steps (has-steps), so the end-to-end test of two questions runs"
  else
    echo "stand-in agy: this clothod has no agent.answer.steps, so the end-to-end test of two questions skips"
  fi
  # Its own config file, so settings tests never write the user's ~/.config/clothod/config.toml.
  # Notification summaries come from a fake (scripts/fake-summarizer.sh), never a real claude.
  # CLOTHOD_TEST_SETTLE_MS=300: a done report raises attention after about 0.4 s instead of 30 s, so tests can
  # wait for it. CLOTHOD_TEST_MIN_TURN_MS=0: fast done turns in UI tests still classify as review rather than
  # passive. CLOTHOD_TEST_AT_MAC_MS=0: no at-the-Mac hold before a push goes out in push tests.
  # Daemons the app installs over SSH don't get these settings and keep the real timings.
  # CLOTHOD_HOOKS_HOME: the daemon reads and writes agent hooks under this empty folder, never the real
  # ~/.claude, ~/.codex, ~/.gemini or ~/.copilot of whoever runs the tests. So hooks.status is the same on every
  # run: each agent, not installed. scripts/cleanup-dev.sh removes it with the rest of /tmp/cki-ios.
  mkdir -p /tmp/cki-ios/hooks-home
  # A test daemon must never be able to start a real agent CLI (agy, claude, codex, copilot), in a pane or from
  # the daemon itself. So it gets a fixed PATH, the system's own directories only (no ~/.local/bin, no Homebrew),
  # and a SHELL that reads no rc files. PATH alone is undone by a pane's default shell: clothod runs it as a login
  # shell ($SHELL -l), and a login shell's profile puts ~/.local/bin and Homebrew back. The SHELL file ignores its
  # arguments, sets that PATH and becomes a /bin/sh that is not a login shell and has no ENV file. It lives beside
  # the runtime dir, not in it (the dir is the daemon's), and is written under another name first, so nothing ever
  # runs a file that is open for writing. scripts/cleanup-dev.sh removes it. The rest of the environment stays
  # (HOME too), as in the mac harness (ClothoKit/Tests/ClothoKitTests/TestClothod.swift).
  # The daemons the app installs over the test sshd get the same PATH and such a SHELL from its SetEnv
  # (scripts/ssh-test-server.sh). Both are checked below, before any test runs.
  daemon_path=/usr/bin:/bin:/usr/sbin:/sbin
  daemon_shell=/tmp/cki-ios.sh
  agents='agy claude codex copilot'
  printf '#!/bin/sh\n# Clotho test shell: a fixed PATH, no rc files.\nPATH=%s\nexport PATH\nunset ENV BASH_ENV\nexec /bin/sh\n' \
    $daemon_path > $daemon_shell.$$ && chmod 755 $daemon_shell.$$ && mv -f $daemon_shell.$$ $daemon_shell
  if [ ! -f $daemon_shell ] || [ ! -x $daemon_shell ]; then
    rm -f $daemon_shell.$$
    echo "error: the test daemon's SHELL ($daemon_shell) is missing or not executable" >&2
    exit 1
  fi
  PATH=$daemon_path SHELL=$daemon_shell \
    CLOTHOD_SUMMARIZER=$PWD/scripts/fake-summarizer.sh CLOTHOD_CONFIG=/tmp/cki-ios/config.toml \
    CLOTHOD_HOOKS_HOME=/tmp/cki-ios/hooks-home \
    CLOTHOD_TEST_SETTLE_MS=300 CLOTHOD_TEST_MIN_TURN_MS=0 CLOTHOD_TEST_AT_MAC_MS=0 \
    /tmp/cki-ios-bin/clothod start --runtime-dir /tmp/cki-ios --ephemeral
  # The check. What the daemon's own lookups find (its PATH), and what a pane's shell finds: the line goes on
  # stdin to the same file with the same PATH and SHELL the daemon got, run the way clothod runs it. Any output
  # is an agent program a test could start.
  found=$(env PATH=$daemon_path /bin/sh -c "command -v $agents" 2>/dev/null
    print -r -- "command -v $agents" | env PATH=$daemon_path SHELL=$daemon_shell $daemon_shell -l 2>/dev/null)
  if [ -n "$found" ]; then
    echo "error: an agent program resolves in the test daemon's shell (PATH $daemon_path, SHELL $daemon_shell):" \
      ${(f)found} >&2
    exit 1
  fi
  echo "test daemon: none of $agents resolve in its shell (PATH $daemon_path, SHELL $daemon_shell)"
  # Tools the UI tests type in panes; said, not checked.
  echo "test daemon: its shell finds" \
    ${(f)"$(print -r -- 'command -v python3 git' | env PATH=$daemon_path SHELL=$daemon_shell $daemon_shell -l 2>&1)"}
  # The sshd sets SHELL and PATH for everything run over it, and checks that SHELL arrives (it exits 1 if not).
  scripts/ssh-test-server.sh || exit 1
  # The same check over that sshd: what a daemon started over it finds on its PATH (the command runs in the
  # account's own shell, which may read an rc file), and what its panes' shell finds.
  S=/tmp/clotho-ios-sshtest
  over_sshd() {
    ssh -F /dev/null -p 2222 -i $S/client -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 "$(<$S/user)@127.0.0.1" "$@"
  }
  # ssh exits 255 when it could not connect or log in; any other status is the remote command's (`command -v`
  # fails when nothing resolves, which is the good case), so only the output and 255 count.
  found=$(over_sshd "command -v $agents" 2>&1 </dev/null); rc1=$?
  found+=$(print -r -- "command -v $agents" | over_sshd '"$SHELL" -l' 2>&1); rc2=$?
  if [ $rc1 = 255 ] || [ $rc2 = 255 ]; then
    echo "error: could not check the shell of a daemon started over the test sshd (ssh failed):" ${(f)found} >&2
    exit 1
  fi
  if [ -n "$found" ]; then
    echo "error: an agent program resolves in the shell of a daemon started over the test sshd:" ${(f)found} >&2
    exit 1
  fi
  echo "test sshd: none of $agents resolve for a daemon started over it ($(over_sshd 'echo PATH $PATH, SHELL $SHELL' </dev/null))"
  # The peer forwards its tailnet port 22 to that sshd.
  if [ $tailnet = YES ]; then scripts/tailnet-test-net.sh start || exit 1; fi
fi
# rc is xcodebuild's own status, not the last grep's (a grep that matches nothing exits 1, so no pipefail). It is
# read right after the pipeline: zsh resets pipestatus after every command.
xcodebuild -project Clotho.xcodeproj -scheme Clotho -destination "platform=iOS Simulator,id=$sim" \
  -derivedDataPath build -skipPackagePluginValidation -skipMacroValidation \
  $([ "$action" = test ] && echo -test-timeouts-enabled YES -default-test-execution-time-allowance 180) "${@:3}" "$action" 2>&1 \
  | grep -E "error:|warning: .*/ios/Clotho|ld: warning|\*\* |Test Case.*(passed|failed|skipped)|Executed" | grep -v SPMCustomBuildCommand
rc=${pipestatus[1]}
# Only CLOTHO_TAILNET=1 builds may link the node, and the extensions never do. Debug builds keep the code in
# <name>.debug.dylib next to a stub executable, so both are checked.
if [ -f $app/Clotho ]; then
  bins=()
  [ $tailnet = NO ] && bins+=($app/Clotho $app/Clotho.debug.dylib)
  for x in ClothoNotify ClothoWidget; do bins+=($app/PlugIns/$x.appex/$x $app/PlugIns/$x.appex/$x.debug.dylib); done
  existing=()
  for b in $bins; do [ -f $b ] && existing+=($b); done
  if [ ${#existing} -gt 0 ]; then scripts/check-no-tailnet.sh $existing || exit 1; fi
  # Each bundle's own manifest covers what its executable imports. The extensions are named, so a missing one fails.
  python3 -I scripts/check-privacy.py bundle $app $app/PlugIns/ClothoNotify.appex $app/PlugIns/ClothoWidget.appex \
    || exit 1
fi
# The second check that tests stay off the deployed relay (the first is in the app: PushRegistrar.relay).
if [ "$action" = test ] && [ $real_relay = NO ] && [ -f $app/Clotho ]; then
  if [ ! -f $app/Info.plist ]; then
    echo "error: the test app has no Info.plist, so its push relay URL can't be checked. Remove ios/build and run again." >&2
    exit 1
  fi
  if [ -n "$(built_relay)" ]; then
    echo "error: the test app was built with a push relay URL (Info.plist ClothoRelayURL) though CLOTHO_RELAY_URL" \
      "was unset: a stale Info.plist. Only the app's own check kept this run off the relay. Remove ios/build and run again." >&2
    exit 1
  fi
  echo "push relay: the test app's Info.plist has none"
fi
exit $rc
