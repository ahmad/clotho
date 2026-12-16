# clothod client protocol

Status: **draft v1** (2026-10-26). The message shapes below are what clothod implements. Changes
before the first release are announced to the ClothoKit side; after it, they follow the
versioning rules in [Handshake](#handshake).

The protocol has one connection per client. That connection carries control traffic (requests,
replies, events) and the data channels of the panes the client subscribed to. The same byte
stream runs over every transport: a local Unix socket now, and `ssh host clothod bridge` (stdio)
later.

## Transport

- Local Unix socket. **Ask for its path with `clothod status --print-socket`** rather than
  computing it. Currently it is `/tmp/clothod-<uid>/clothod.sock` on Linux and
  `<per-user temp dir>/clothod/clothod.sock` on macOS, where the per-user temp dir is
  `confstr(_CS_DARWIN_USER_TEMP_DIR)`, usually equal to `$TMPDIR`. `CLOTHOD_RUNTIME_DIR` (or
  `--runtime-dir`) overrides it. The directory is mode 0700 and owned by the user, and the daemon
  also checks the peer's uid. docs/remote.md explains why it isn't `$XDG_RUNTIME_DIR`. The daemon
  keeps the socket alive against temp cleaners, touching it hourly and rebinding it if it is
  deleted.
- Remote machines: see docs/remote.md (`clothod bridge` over SSH).
- If the socket is missing or refuses connections, a client may start the daemon with
  `clothod start`, which forks it into the background and returns once the socket accepts
  connections.

## Framing

Every frame is

```
u32  length   big-endian, number of bytes after this field (type + body)
u8   type
...  body
```

The maximum `length` is 16 MiB. A peer that receives a larger frame closes the connection. JSON
nested deeper than 128 levels is malformed, and so does the same.

A client has to keep reading. If more than 64 MiB of replies and events are waiting for a client
that has stopped reading (a half-open connection, a suspended app), the daemon closes the
connection rather than buffering more: reconnect and resync as after any disconnect. Pane output
has its own limit, below that (see [Subscribing](#subscribing)).

| type | name     | body                                                                 | direction |
|------|----------|----------------------------------------------------------------------|-----------|
| 1    | JSON     | one UTF-8 JSON object                                                | both      |
| 2    | OUTPUT   | `u64 pane`, `u64 seq`, then raw PTY bytes                            | daemon → client |
| 3    | INPUT    | `u64 pane`, then raw bytes to write to the PTY                       | client → daemon |
| 4    | SNAPSHOT | `u64 pane`, `u64 seq`, `u16 cols`, `u16 rows`, then VT bytes         | daemon → client |
| 5    | FILE_DATA | `u64 stream`, `u64 offset`, `u8 flags`, then file bytes (see [Files](#files)) | both |
| 6    | SNAPSHOT_ZSTD | `u64 pane`, `u64 seq`, `u16 cols`, `u16 rows`, then zstd-compressed VT bytes (`<= 16 MiB` decompressed; feature `snapshot.zstd`) | daemon → client |

All integers are big-endian. Receivers ignore frame types they don't know, which leaves room to
add types later.

## JSON messages

Requests (client → daemon):

```json
{"id": 7, "method": "pane.split", "params": {"pane": 3, "direction": "right"}}
```

Replies (daemon → client) carry the request's `id` and either `result` or `error`:

```json
{"id": 7, "result": {"pane": 12}}
{"id": 7, "error": {"code": "not_found", "message": "no pane 3"}}
```

Events (daemon → client) have no `id`:

```json
{"event": "pane", "data": {...}}
```

`id` is any integer the client picks (unique among its pending requests). `params` may be left out
when a method takes none. Unknown fields are ignored on both sides.

Error codes: `bad_request`, `unknown_method`, `not_found`, `handshake_required`,
`protocol_mismatch`, `spawn_failed`, `wrong_pane`, `internal`. Some requests add their own
(`stale`, the `fs.*` codes, the git and worktree codes, and since 0.1.40 `agent.answer`'s
`not_showing`, `unsupported` and `busy` and `pane.keys`' `question_pending`): each is listed
where the request is described.

Replies carry the request's `id` because they may come out of order: most requests are answered
before the next one is read, but one that waits on something slow (a permission decision, git)
is answered when it is done, while later requests go ahead.

Ordering: the daemon writes every frame for a connection through one ordered queue, so replies,
events, OUTPUT and SNAPSHOT frames reach the client in the order the daemon produced them. That
order is what the guarantees in [Pane data](#pane-data) rely on.

## Handshake

The first request on a connection must be `hello`. Any other request gets `handshake_required`.

```json
→ {"id": 1, "method": "hello", "params": {"protocol": 1, "client": "clotho-mac/0.1", "features": ["snapshot.zstd", "sync.delta"]}}
← {"id": 1, "result": {
     "protocol": 1, "protocol_min": 1, "protocol_max": 1,
     "features": ["pane.keys", "agents", "agent.report.pid", "ping", "split.set_ratio", "fs", "push",
                  "pane.clipboard", "settings", "service", "agent.mute",
                  "pane.search", "agent.history", "agent.decide", "push.activity", "client.colors",
                  "restore", "move", "git", "pane.move", "pane.focus",
                  "summary", "alerts", "git.changes", "worktree", "peek",
                  "agent.osc", "pane.progress", "agent.kinds", "git.changes.token",
                  "presence", "alerts.v2", "agent.rich", "hooks",
                  "agent.turns", "pane.commands", "git.v2", "search.all",
                  "snapshot.zstd", "sync.delta", "daemon.health",
                  "agent.questions", "pane.paste", "agent.answer",
                  "agent.answer.steps"],
     "daemon": "clothod", "version": "0.1.0",
     "instance": "7f3a9c2e5b104d8a",
     "pid": 4242,
     "machine": {"hostname": "mbp", "os": "macos", "arch": "aarch64", "home": "/Users/me"},
     "exe": "/Users/me/Library/Application Support/clothod/bin/0.1.1-3f2a9c1b7d4e/clothod",
     "build": "0.1.1-3f2a9c1b7d4e",
     "holder": {"pid": 4100, "version": "0.1.1", "protocol": 1, "build": "0.1.1-3f2a9c1b7d4e",
                "can_upgrade": true, "outdated": false,
                "exe": "/Users/me/Library/Application Support/clothod/bin/0.1.1-3f2a9c1b7d4e/clothod"},
     "holder_outdated": false,
     "namespace": "Aqua"
   }}
```

- `features` lists what this build supports, as strings: currently `pane.keys`, `agents`,
  `agent.report.pid`, `ping`, `split.set_ratio`, `fs` (Files, below), `push` (`push.*`
  requests, docs/push.md), `pane.clipboard` (OSC 52 copies, see
  [Clipboard](#clipboard-osc-52)), `settings` (`settings.get` and `settings.set`, see
  [Settings](#settings)), `service` (`service.*`, see [Start at login](#start-at-login)) and
  `agent.mute` (the agent's `muted` field and the `agent.mute` request, see [Agents](#agents)),
  `pane.search` ([Searching scrollback](#searching-scrollback), since 0.1.11) and
  `agent.history` ([Agent history](#agent-history), since 0.1.11), `agent.decide`
  ([Permission requests](#permission-requests), the agent's `requests`, since 0.1.13),
  `push.activity` (Live Activities: `push.activity`, `push.activity_end` and `push.list`'s
  `activities`, see docs/push.md, Live Activities; since 0.1.16. Since 0.1.18 the content
  sent to the relay also carries the optional `tool`, `detail` and `msg`: the detail
  notifications carry, as one line of at most 64, 200 and 300 characters),
  `client.colors` (hello's `colors` and the `client.colors` request, see
  [Client colors](#client-colors); since 0.1.20), `restore` (panes' `restored` and
  `pane.dismiss_restored`, see [Restore after restart](#restore-after-restart); since 0.1.21),
  `move` (`workspace.move` and `tab.move`, see
  [Moving tabs and workspaces](#moving-tabs-and-workspaces); since 0.1.22), `git` (panes'
  `git` field, see [Git](#git); since 0.1.23), `pane.move` (`pane.move` and `tab.join`, see
  [Moving panes](#moving-panes); since 0.1.26), `pane.focus` (the `pane.focus` request; the
  client that focused a pane last sets its size, not the one that typed last, see
  [Resize](#resize); since 0.1.28), `summary` (agents' `summary` and `summary_pending`, the
  `notification_rewrite` setting and push records' `sm`, see
  [Notification text](#notification-text); since 0.1.29), `alerts` (fewer, clearer alerts:
  agents' `needs_user` and `settling`, the settle window before a finished turn raises
  `attention`, `agent.report`'s `tail`, the `client.active` request, the
  `notification_rewrite_health` setting, and push records' `nu` with `/v1/push`'s `silent`, see
  [Fewer, clearer alerts](#fewer-clearer-alerts); since 0.1.31), `git.changes` (the
  `changes` and `changes_reason` fields of a pane's `git`, and the `git.changes` and `git.diff`
  requests, see [Changes](#changes); since 0.1.32), `worktree` (the `worktree` option of
  `tab.create` and `workspace.create`, see [Worktree Tabs](#worktree-tabs); since 0.1.32) and
  `peek` (`peek.subscribe`, `peek.unsubscribe` and the `peek` event, see [Peek](#peek); since
  0.1.32), `agent.osc` (agents with `source: "osc"`: OSC 9, 99, 777 and 7501 from any program
  in a pane, see [Notifications from any program](#notifications-from-any-program)),
  `pane.progress` (a pane's `progress`), `agent.kinds` (more agent kinds, any reported name as
  `kind`, `agent.report`'s `needs_user`, and reports from scripts, see
  [Reporting from your own scripts](#reporting-from-your-own-scripts)) and `git.changes.token`
  (`changes.token` in a pane's `git` and `token` in the `git.changes` reply, see
  [Changes](#changes)). The last four are since 0.1.33; see
  [What changes for clients in 0.1.33](#what-changes-for-clients-in-0133).
  Since Phase 1: `presence` (`client.presence` cross-device arbitration and foreground device
  suppression, see [Presence-aware arbitration](#presence-aware-arbitration)), `alerts.v2`
  (3-tier `tier`, `attention_id`, `agent.resolved`, `notify.set`, `min_turn_secs`, `push.log`,
  `push.register` `clear_enabled`/`done_push`, encrypted `/v1/clear`, and upgraded push/activity
  fields, see [3-tier alerts and policy](#3-tier-alerts-and-policy)), `agent.rich` (structured
  `tool_input` details and `choices` for `AskUserQuestion`, `ExitPlanMode`, `Edit`/`Write`), and
  `hooks` (`hooks.status`, `hooks.install`, `hooks.uninstall` RPCs and `hooks` event, see
  [Hooks RPC](#hooks-rpc)).
  Since Phase 2: `agent.turns` (bounded per-pane structured Turn timeline, `agent.turns` RPC,
  lightweight `agent.turn` event, `PostToolUseFailure` + stall detection, and fallback
  summarizers, see [Structured Turn Timeline](#structured-turn-timeline)), `pane.commands`
  (opt-in OSC 133 shell integration, `clothod shell-init`, `pane.commands`, `pane.command_output`,
  and long non-agent command auto-alerts, see [Shell commands (OSC 133)](#shell-commands-osc-133)),
  `git.v2` (`git.commits`, `worktree.list`, `worktree.remove`), and `search.all` (`pane.search_all`
  across all panes within a 200 ms budget, plus 12-line `peek.subscribe`).
  Since Phase 3: `snapshot.zstd` (optional zstd-compressed `SNAPSHOT_ZSTD` type `6` frames,
  opt-in via client `hello.features`, bounded streaming decompression `<= 16 MiB`, plus 2 MiB
  default replay configurable via `limits.replay_limit_bytes` in `config.toml`), `sync.delta`
  (opt-in lightweight `focus.changed` and `layout.delta` events via client `hello.features`, plus
  decoupled per-client focus via `client.presence` / `focus {client_only: true}`), and
  `daemon.health` (privacy-safe `daemon.health` telemetry RPC).
  Since Phase 4: `agent.questions` (structured `AskUserQuestion` `questions`, `req_kind`
  classification `"question" | "plan" | "permission"` on `PermissionRequest`, `agent.decide`
  `answers` -> Claude Code `updatedInput: {questions, answers}` hook output, redundant
  permission boilerplate suppression when a structured `PermissionRequest` is active, and
  encrypted push payload `rk`/`qs`), and `pane.paste` (async chunked `pane.paste` with
  fixed-point bracketed-paste breakout stripping and one-shot hardened `pane.paste_file`).
  Since 0.1.40: `agent.answer` (an Antigravity agent's `questions` and `question`, the
  `agent.answer` request that answers its question picker, `agent.report`'s `question`, and
  `pane.keys` refusing `text` with `question_pending` while that agent has `questions`; see
  [Answering an Antigravity question](#answering-an-antigravity-question)).
  Since 0.1.41: `agent.answer.steps` (a call with several questions, and a multi-select
  question, are answered one question at a time: `question.count` and `question.step`, and
  `agent.answer`'s `index` and `options`).
  Since 0.1.42, with no new feature: Claude Code's `Interrupt` and `StopFailure` hooks, and
  `agent.report`'s `interrupted` and `at`; see
  [What changes for clients in 0.1.42](#what-changes-for-clients-in-0142).
  Clients opt into wire-format extensions by passing an optional `"features": [...]` string array
  in their `hello` request params (currently `"snapshot.zstd"` and `"sync.delta"`); older clients
  that omit `hello.features` always receive uncompressed `SNAPSHOT` frames and full `state`
  events.
  Builds share version numbers, so check
  `features` rather than `version`, and treat a missing list as none of them.
- `protocol` is an integer. The daemon accepts protocol versions in `[protocol_min,
  protocol_max]`, which a successful `hello` reports. If the
  client's version is outside that range, the reply is `protocol_mismatch` and the message names
  the supported range. Within one protocol version, changes are additive only (new methods,
  fields, events and frame types).
- `instance` identifies the PTY holder's lifetime. It stays the same across restarts and
  upgrades of the logic daemon, and changes only when the holder starts fresh, which means all
  shells are new and pane IDs may be reused. **A client must drop all cached seqs and pane state
  when `instance` changes.**

- `namespace` (macOS, since 0.1.24) is serve's launchd namespace, and `holder.namespace` is
  the holder's, which every shell inherits. Each is `"Aqua"` (the login session), `"Background"`
  (an SSH session's), another name, `"none"` (launchctl couldn't tell, for example because the
  namespace was torn down) or `null` (not macOS, or an older holder). A holder outside `Aqua`
  means the shells may lose DNS, user lookups, TLS trust and the keychain once that SSH session's
  namespace goes. Clients can offer a restart (`clothod shutdown`, then start), which brings the
  layout and agents back. See docs/remote.md, "macOS sessions".
- `exe` and `build` (install id, `<version>-<hash>`) describe the daemon. `holder` describes the
  PTY holder process, where the shells live. Normally both run the same build: a daemon that
  starts against a holder running another build upgrades it in place if it can
  (`can_upgrade`): same process, same shells. **`holder_outdated: true`** means the holder runs
  a different build and can't upgrade in place, because it is a legacy holder from before that
  existed. Everything keeps working, but the machine runs two builds until a one-time full
  restart (`clothod shutdown`, which ends every shell). Clients should offer that restart to the
  user, never do it on their own.

### Starting and upgrading the daemon (clients)

**One version, one instance per machine.** clothod keeps exactly one installed build
(`<base>/<version>-<hash>/clothod`, plus the `<base>/current` symlink) and one persistent
instance (the default runtime dir).

1. **First run:** `<bundle>/clothod install` installs the bundled build if nothing is installed
   yet (or this exact build is) and prints the path. If a *different* version is installed it
   refuses (exit 1) and leaves things alone. Nothing gets a second version by installing.
   `install` sets `current` only when nothing else is installed: while another version is
   there (such as in the middle of an upgrade) only `upgrade` moves it. Clients should still
   run `install` only when there is no `current/clothod` yet, since builds before 0.1.9 did
   move it.
2. **Start:** `<base>/current/clothod start` (exit 0: up; exit 3: incompatible holder, see
   below; any other code is a failure, with the reason on stderr). Starting through `current`
   means any client's restart revives the installed build, never an old one.
3. **Upgrade** (only when the user agrees, and only to a *higher* version, since builds of one
   version can't be ordered): `<bundle>/clothod upgrade`. All or nothing:
   - It installs the new build next to the old one and switches the logic process. The new
     serve upgrades the holder in place, so shells, screens and the same pids are kept.
   - It points `current` at the new build *before* it stops the old serve, so a client that
     restarts the daemon through `current` while it switches gets the new build.
   - While it runs it holds `upgrade.lock` in the runtime dir. A `start` (and so a `bridge`)
     from anyone else during that time waits up to 60 s for the daemon the upgrade brings up,
     and exits 0 once it answers, instead of starting a daemon of its own. Clients therefore
     need nothing special: reconnecting with `current/clothod start` right away is fine.
   - **The wait follows the serve that is starting**, not a fixed time. A serve takes
     `clothod.lock` in the runtime dir, writes its pid into it, recovers its panes and only
     then answers on the socket; with many panes, or on a loaded machine, that takes a while.
     (Since 0.1.33. Before, `start` gave up after 10 s and the upgrade after 30 s, and then started or rolled
     back next to a serve that was merely slow.)
     - `start` gives a serve 10 s to appear. After that it waits for as long as one is alive
       (the one it started, or the one that holds the lock), and never starts a second one next
       to it. The upgrade's switch does the same, for the new build and, when it rolls back,
       for the old one.
     - The ceilings: 60 s for a `start`, 600 s for the upgrade and the starts it runs.
     - While it waits it says so on stderr every 10 s: `clothod: waiting for clothod <pid> to
       recover its panes (<n> s)`.
     - `start` fails with `clothod exited (<status>):` and the log's last lines when its serve
       exited and no other is starting, with `clothod (pid <pid>, build <build>) was still
       starting after <n> s; see <log>` at the ceiling, and with `clothod did not start; see
       <log>` when none ever appeared.
     - The upgrade's reasons (inside `upgrade to <id> failed, …: <reason>`): `the new clothod
       exited while starting: <the log's last lines>`; `the new clothod (pid <pid>, build
       <build>) was still starting after <n> s`, followed by `; it was told to end (SIGTERM) and
       has not yet` or `; it was left running` when that is so; `another build (<build>, pid
       <pid>) was still starting after <n> s`; and `another clothod keeps getting started:
       another build (<build>, pid <pid>) was started 5 times during the switch; <path> is
       installed but not running`.
   - **The only process the upgrade ever signals** is a new build's serve that is still
     starting at the ceiling, so that the rollback can take the lock: SIGTERM, and only when
     its pid is the one written in `clothod.lock` and that pid is a clothod `serve` of this
     runtime dir. A serve found only in the process list (a build from before the lock held a
     pid) is left running, and the holder, where the shells live, is never signalled.
   - It verifies both run the new build, then makes it the only installed version. It prints
     `running <path>`.
   - On any failure it goes back to the old build (serve, and holder in place, and `current`),
     removes the new one and exits non-zero with `upgrade to <id> failed, rolled back:
     <reason>; now: <what runs>`. `<what runs>` is what was found afterwards, whatever was
     intended: `serve runs <build>, holder runs <build>`, `serve <build> (pid <pid>) is still
     starting, holder not known until it answers`, or `no serve is running`. A rollback that
     itself failed adds `; going back to <path> failed: <why>` before it.
   - One case is not rolled back: the new build's serve came up late and is the daemon after
     all. Taking its files and `current` away would break the next start and every hook, so
     the message is `upgrade to <id> failed, not rolled back (<id> stays installed and
     current: its serve is running or still starting): <reason>; now: <what runs>`, still with a non-zero exit.
   - A legacy holder stays as it is (`holder_outdated`), and stderr says so.
   - Exit 3 means the holder is incompatible (only `shutdown` + `start` fixes that).
4. **Check:** `<base>/current/clothod status --print-builds` prints `serve=<build>`,
   `holder=<build>`, `holder_can_upgrade=` and `holder_outdated=` lines. `clothod ps` lists
   every clothod process of the user, with the runtime dir it really uses (`--runtime-dir`,
   else `CLOTHOD_RUNTIME_DIR` from the environment it started with, else the default; `?`
   when that environment can't be read), and marks `EXTRA` anything that isn't provably the
   default instance (since 0.1.27; before, a dir set only in the environment showed as the
   default).

`clothod status`, `stop` and `shutdown` wait at most 15 s for the daemon's reply
(`CLOTHOD_CLIENT_TIMEOUT` seconds overrides it). A daemon whose socket accepts but never
answers (stopped, wedged, exiting) makes them exit non-zero with `clothod at <dir> did not
answer within 15 s`; `shutdown` then leaves the holder alone. `upgrade` gives up after
waiting 120 s for another upgrade's lock (since 0.1.27; before, all of these could wait
forever).

Temporary instances (tests, experiments) must use another runtime dir **and**
`--ephemeral[=SECS|exit]` (or `CLOTHOD_EPHEMERAL`). Without it, `start` and `serve` refuse
anything but the default dir. An ephemeral instance shuts down and deletes its dir after SECS
(default 600) with no clients and no panes, or, with `exit`, when its last client (one that sent
`hello`) disconnects. Its holder also ends itself after 60 s without a daemon.

## Model

```
Machine (the daemon) > Workspace > Tab > split tree > Pane
```

All IDs are unsigned integers below 2^53, so they are exact as JSON numbers. They are stable for
the life of the object and never reused within an `instance`.

`state.get` and the `state` event return:

```json
{
  "rev": 42,
  "focus": {"workspace": 1, "tab": 2, "pane": 3},
  "workspaces": [
    {"id": 1, "name": "main", "active_tab": 2, "tabs": [
      {"id": 2, "title": null, "active_pane": 3,
       "layout": {"type": "split", "id": 9, "axis": "horizontal", "ratio": 0.5,
                  "a": {"type": "pane", "pane": 3},
                  "b": {"type": "pane", "pane": 4}}}
    ]}
  ],
  "panes": [
    {"id": 3, "cols": 120, "rows": 40, "pid": 9811, "command": ["/bin/zsh", "-l"],
     "title": "vim notes.md", "cwd": "/Users/me/notes", "seq": 183230, "exited": null,
     "scrollback_lines": 2000, "progress": null}
  ]
}
```

- `rev` goes up by one with every model change (structure or pane fields).
- Layout nodes are either `{"type": "pane", "pane": <id>}` or
  `{"type": "split", "id", "axis", "ratio", "a", "b"}`. `axis` is `"horizontal"` (a left, b
  right) or `"vertical"` (a top, b bottom). `ratio` is the share of `a`, between 0.05 and 0.95.
- Pane fields:
  - `cols` and `rows` are the PTY size.
  - `seq` is the pane's output length so far (see [seq](#seq)).
  - `title` comes from OSC 0/2, and is `null` if never set. It holds no control characters (C0,
    DEL, C1 are dropped) and at most 1024 characters. `cwd` comes from OSC 7 (at most 4096 bytes;
    one with control characters is ignored) or the process.
  - A pane's output is untrusted: the program may be `cat` of any file or a shell on another
    machine. An OSC string over about 1.4 MiB (enough for a 1 MiB OSC 52 copy) is dropped whole,
    unparsed, so endless output can't grow the daemon. Clients get the raw OUTPUT bytes regardless
    and should apply their own limits.
  - `cwd` comes from OSC 7, with a fallback to the process's cwd (`/proc` on Linux, `proc_pidinfo`
    on macOS); it is `null` if unknown. Without OSC 7 (macOS zsh by default) the daemon checks the
    shell's cwd once a second and sends a `pane` event when it changed, so a `cd` shows up within
    about a second with nothing else happening in the pane.
  - `exited` is `null` while the pane runs, then `{"code": 0}` or `{"signal": 9}`.
  - `scrollback_lines` is the history the daemon keeps for the pane (spawn options).
  - `restored` is `null`, or `{"at", "agent", "session"}` for a pane brought back after a
    restart; see [Restore after restart](#restore-after-restart).
  - `git` is `null` outside a git work tree; see [Git](#git).
  - `notify_mode`, `watch_once`, `snooze_until` (feature `alerts.v2`): per-pane notification
    policy set via `notify.set` (`notify_mode`: `"smart" | "action_only" | "notify_done" |
    "muted" | null` where `null` inherits from the workspace/machine; `watch_once`: boolean,
    auto-disarms after firing once; `snooze_until`: unix seconds float or `null`). Workspaces
    carry the same three fields (`notify_mode`, `watch_once`, `snooze_until`). All persist across
    agent exits and daemon restarts (holder state and `layout.json`).
  - Title changes (`OSC 0`/`2`) emit `pane` events to clients without marking daemon persistence
    dirty on every spinner tick; titles are persisted alongside real state changes and on shutdown.
  - `progress` (feature `pane.progress`, since 0.1.33) is `null`, or what the pane's program says about how
    far it is: `{"state": "running" | "error" | "indeterminate" | "paused", "percent": 0..100 |
    null}`. `percent` is a whole number, `null` when the program gave none (always for
    `indeterminate`). Treat an unknown `state` as `running`.
    - It comes from OSC 9;4 and OSC 7501 `progress`, from any pane.
    - **It is the pane's, not an agent's.** It never creates an agent and is not a field of
      the `agent` object: a pane with a progress and no agent has `agent: null`, so nothing
      new shows in an Agents list or its counts, and a client that doesn't know the field
      (0.1.32 and before) shows nothing. A pane that has an agent keeps it unchanged beside
      the progress, whatever the agent's `source`.
    - It is only for drawing (a bar or ring on the pane's Tab, and on the agent's row when the
      pane has an agent): it never raises `attention`, never notifies or pushes, and makes no
      `agent` event or history entry. Its changes come as `pane` events, at most one a second
      per pane (the clear always arrives).
    - Cleared by the program (OSC 9;4 with state 0, or an OSC 7501 report of a state other
      than `working` or `blocked`), and when its **owner** is gone, so a crashed build doesn't
      leave a bar behind. The owner is the process group that reported it, and the rule is
      the one for a pane-bound agent's `running`: see [Agents](#agents), "Who it ends with".
      Not kept across a daemon restart.
- When a tab's active pane closes or exits, the new `active_pane` is the first pane of the
  sibling subtree that takes its place (as in tmux).
- A pane is removed from the layout when its process exits. A tab with no panes closes, but a
  workspace with no tabs stays.
- `focus` is shared by all clients (the daemon's notion of "where the user is").
  `active_tab` is each workspace's last focused tab and `active_pane` each tab's last focused
  pane. `focus` with only a `workspace` goes to that workspace's `active_tab` and its
  `active_pane` (or to its first tab if none). `focus` with only a `tab` goes to its
  `active_pane`.

## Moving tabs and workspaces

For drag to reorder (feature `move`, since 0.1.22). A move changes only where things are: ids,
panes, their shells, split trees, subscriptions and seqs are untouched, so an open pane needs
nothing new. Clients that apply a move before the reply (as the Mac does) mirror these rules
exactly.

- **`workspace.move {workspace, index}`.** Take the workspace out of the list, then insert it at
  `min(index, len)`, where `len` counts the list without it. Focus and active tabs don't change.
- **`tab.move {tab, index, workspace?, focus?}`.** `workspace` is the destination and defaults
  to the tab's own (a reorder within it). Take the tab out of its workspace S, at position `i`,
  then insert it into the destination W at `min(index, len)`, where `len` counts W's tabs
  without it. Then:
  1. Source. Only when W is not S, and only if S's `active_tab` was the moved tab: S's
     `active_tab` becomes the tab now at `max(i - 1, 0)` (the one before it, or the new first
     if it was first), or `null` if S has no tabs left. This is `tab.close`'s rule. An emptied
     workspace stays, as after closing its last tab.
  2. Destination. If the global focus was on the moved tab (`focus.tab`), or `focus` is
     `true`: W's `active_tab` becomes the tab, and `focus` becomes
     `{workspace: W, tab, pane: <its active_pane>}`. So `focus.tab` is always its workspace's
     active tab. Otherwise focus doesn't move, and W's `active_tab` is unchanged, unless W had
     none (it was empty), in which case it becomes the moved tab.
- **No-ops.** A move whose result is the state as it was (same place, nothing for focus to do)
  changes nothing: no `state` event, `rev` unchanged. The reply still gives the place.
- **Errors.** `not_found` for an unknown workspace or tab. `bad_request` for a missing,
  negative or non-integer `index`, a `workspace` that isn't an id, or a non-boolean `focus`.
  An index past the end is not an error: it means last.
- Every effective move sends one `state` event to every event subscriber, and the saved layout
  ([Restore after restart](#restore-after-restart)) follows it.

## Moving panes

For "open beside the current pane" (⌘↩ on a ⌘P row; feature `pane.move`, since 0.1.26). A live
pane, or every pane of a tab, moves into a split beside another pane, also in another tab or
workspace. As with [tab.move](#moving-tabs-and-workspaces), only places change: pane ids,
shells, PTYs, agents (with their sessions and hints), `restored` marks, subscriptions and seqs
are untouched, so an open pane needs nothing new. Its size changes only when a client focuses it or
sets a new viewport for it.

- **`pane.move {pane, to_pane, direction?, ratio?, focus?}`.** Take `pane` out of its tab, as
  `pane.close` would but without hanging it up: its parent split collapses, and the tab's
  `active_pane`, if it was this one, becomes the pane that took its place. A tab left with no
  panes closes, with `tab.close`'s rule for its workspace's `active_tab`; the workspace stays,
  even when empty. Then `to_pane`'s leaf becomes a split of `to_pane` and `pane`, exactly as
  `pane.split {pane: to_pane, direction, ratio}` would make it with `pane` as the new pane:
  `direction` (`right`, `down`, `left`, `up`; default `right`) is the side `pane` goes on, and
  `ratio` (default 0.5, clamped to 0.05–0.95) is `to_pane`'s share. Both may be in one tab.
- **`tab.join {tab, to_pane, direction?, ratio?, focus?}`.** The same with the tab's whole split
  tree, as it is (its splits keep their ids and ratios), in place of one pane. The tab goes
  (`tab.close`'s rule for `active_tab`; the workspace stays). `to_pane` must be in another tab.
  A one-pane tab joined is the same as `pane.move` of its pane.
- **Focus.** If `focus` is `true` (the default), or the global focus was on the moved pane
  (`pane.move`) or on the joined tab (`tab.join`): focus goes to the moved pane, or to the joined
  tab's `active_pane`, which also becomes the destination tab's `active_pane` and its
  workspace's `active_tab` (as `focus {pane}` does). Otherwise focus stays where it was, and the
  destination's `active_pane` and `active_tab` don't change.
- **Reply** `{"workspace", "tab", "split"}`: where the moved panes are now, and the id of the
  new split (a fresh id, as from `pane.split`).
- **Errors.** `not_found` for an unknown `pane`, `tab` or `to_pane`. `bad_request` for a missing
  `pane`/`tab` or `to_pane`, `pane` equal to `to_pane`, a `to_pane` inside the joined tab, an
  unknown `direction`, a non-number `ratio` or a non-boolean `focus`. Nothing changes on an
  error.
- **Machines.** A daemon only knows its own panes, so a move between machines can't be asked
  for: the other machine's ids are `not_found` here (or, by chance, other panes). Clients offer
  ⌘↩ only when both panes are on one machine, and otherwise open the tab instead.
- Every move sends one `state` event to every event subscriber, and the saved layout
  ([Restore after restart](#restore-after-restart)) follows it, agents included, so a restart
  restores the new arrangement.

## Git

Each pane's `git` field (feature `git`, since 0.1.23) describes the work tree its cwd is in, or
is `null` outside one:

```json
"git": {
  "repo": "clotho",
  "root": "/Users/me/Projects/clotho-fix",
  "remote": "ahmad/clotho",
  "branch": "fix-login",
  "head": "a1b2c3d",
  "worktree": {"name": "fix-login", "path": "../clotho-fix"},
  "pr": {"number": 42, "state": "open", "draft": false,
         "url": "https://github.com/ahmad/clotho/pull/42", "title": "Fix the login page"},
  "pr_reason": null,
  "changes": {"uncommitted": {"files": 3, "added": 40, "removed": 2},
              "branch": {"base": "origin/main", "commits": 4, "files": 7, "added": 120, "removed": 30},
              "reason": null},
  "changes_reason": null
}
```

- `repo` is the main worktree's top-level folder name, shared by all its linked worktrees. For
  a bare repository with linked worktrees, it is the bare folder's name without `.git`.
- `root` is this work tree's top level.
- `remote` is origin's `owner/name` when origin is on github.com, else `null`.
- `branch` is `null` when HEAD is detached or unreadable.
- `head` is the 7-character short sha HEAD resolves to (through the branch's loose ref or
  `packed-refs`), or `null` (an unborn branch, or an unreadable ref).
- `worktree` is `null` for a main worktree. For a linked one, `name` is its folder under
  `.git/worktrees` and `path` is its root relative to the main worktree's root (absolute when
  there is none, as with a bare repo).
- `pr` is the pull request for the branch, or `null`:
  - `state` is `"open"`, `"draft"` (an open draft), `"merged"` or `"closed"`, and `draft` says
    the same as a bool.
  - `url` always starts with `https://github.com/`.
  - `title` is one line with no control characters, at most 120 characters.
- `pr_reason` says why `pr` is `null`:
  - `"none"`: gh says the branch has no PR.
  - `"pending"`: the first lookup is still running.
  - `"default_branch"`: main, master or origin/HEAD's target, never looked up.
  - `"detached"`
  - `"no_remote"`: origin isn't on GitHub.
  - `"no_gh"`: gh isn't installed.
  - `"gh_auth"`: gh isn't logged in.
  - `"gh_error"`: offline or any other failure.
  - `"timeout"`

  Treat unknown values as unknown.
- `changes` and `changes_reason` (feature `git.changes`, since 0.1.32) count what changed in
  the work tree: see [Changes](#changes).
- A submodule is its own repo. A cwd inside a bare repository, which has no work tree, gives
  `null`.

**How it is read.** Everything above except `changes` comes from plain file reads only: git is
not run for it, so nothing a repository configures (hooks, fsmonitor, aliases, includes) can
execute. (`changes`, `git.changes`, `git.diff` and worktree creation do run git, in a way that
gives a repository's config nothing to run: see [Changes](#changes) and docs/security.md,
"Running git in a repo the user didn't write".) The daemon walks up
from the cwd to `.git`. A `.git` file's `gitdir:` leads to a linked worktree (its git dir has a
`commondir`) or a submodule's or a separate git dir (one without, read as its own repo). It
reads HEAD, the branch's ref, origin's URL in `config`, and `refs/remotes/origin/HEAD`. The
lookup runs again when a pane's cwd changes: at once with OSC 7, else through the once-a-second
cwd poll. Every work tree that some pane is in is read once a second, shared by all its panes:
a branch switch or a commit, made anywhere, shows within about a second. Branch names, paths and
repo names are untrusted: they have control characters stripped and are capped at 255
characters (paths 4096).

**Pull requests.** The daemon runs
`gh pr view --repo <owner/name> --json number,state,isDraft,url,title -- <branch>`. It finds gh
on its PATH, then in `/opt/homebrew/bin`, `/usr/local/bin` and `~/.local/bin`. The command runs
from `/` (never the repo) with `GH_PROMPT_DISABLED=1`, no stdin and a 5 s timeout. gh uses its
own login, and the daemon never handles a token. Lookups are cached per repo and branch,
failures included, and run at most two at once. A branch is looked up the first time a pane is
on it. After that it is refreshed at most every 5 minutes, and only while a client is
subscribed to a pane on it. Input never triggers a lookup. The default branch, a detached HEAD
and non-GitHub remotes are never looked up.

Changes come as `pane` events, as for any pane field. `git` is not saved in the layout file.

### Changes

Feature `git.changes`, since 0.1.32. A pane's `git` object says how much changed in its work
tree, and two requests list the files and give one file's diff.

**The summary.** `changes` has two groups:

```json
"changes": {
  "uncommitted": {"files": 3, "added": 40, "removed": 2},
  "branch": {"base": "origin/main", "commits": 4, "files": 7, "added": 120, "removed": 30},
  "reason": null,
  "token": "9c1e5b0a77d2f431"
},
"changes_reason": null
```

- `uncommitted` compares the work tree with HEAD: staged and unstaged changes together, and
  untracked files (not ignored ones) as added. `files` is how many files differ, and `added` and
  `removed` are lines.
- `branch` compares HEAD with the commit where it left the base branch (the merge base):
  `commits` on HEAD since then, and the files and lines they changed. `base` is the name to
  show. The base is `origin/<branch>` for the branch `refs/remotes/origin/HEAD` names, when
  that ref is in the repo; else the local `main`; else `master`. `branch` is `null` when the
  pane is on that branch itself (`main` with the base `origin/main` counts), when there is no
  base, when HEAD is unborn, and when the two share no commit. A detached HEAD is compared
  like a branch.
- `added` and `removed` are `null` when the lines were not counted (`files` is still right):
  more than 1,000 changed tracked files, or the count took more than 3 s or 8 MiB of output. A
  binary file adds nothing to them. Untracked files are counted by reading them: at most 200
  files, 1 MiB each and 8 MiB in all per run; the ones past that add nothing.
- `changes.reason` is `null`, or says why `branch` is `null` although there is a base: git
  failed on that part (`timeout`, `too_large`, `partial_clone`, `error`). `uncommitted` stands.
- `changes.token` (feature `git.changes.token`, since 0.1.33) is 16 hex characters that stand for what the
  list and the diffs would show now. It changes whenever any of that changes, also when the
  counts stay the same (a line edited in place, one file renamed to another name). See
  "The change token" below. Absent on a daemon without the feature.
- `changes` is `null` when nothing is known, and `changes_reason` says why:
  - `"pending"`: not read yet (the first run hasn't ended, or no client is subscribed to
    events).
  - `"no_git"`: there is no git on this machine.
  - `"git_unsupported"`: the git here is older than 2.31, or the repository keeps its refs in
    a reftable.
  - `"unsafe"`: git refused the repository (dubious ownership: it belongs to another user).
  - `"timeout"`: git took more than 6 s in all.
  - `"too_large"`: the list of changed files is over 4 MiB.
  - `"partial_clone"`: a partial clone that lacks objects the comparison needs. The daemon
    never fetches them.
  - `"error"`: anything else (a corrupt repository, a config git can't read). The daemon's log
    names the work tree and the reason each time the reason changes.

  Treat unknown values as unknown.

**When it is read.** Git runs for a work tree only while some client is subscribed to events,
once for all the panes in it. Once a second the daemon looks at what it can see without git,
and reads the summary again when HEAD, the commit it is at or the base changed, when
`<git dir>/index` was written (a `git add`, a commit, a checkout), when a pane in the work tree
printed something since the last run (an edit made there usually prints), or when 15 s have
passed. Runs for one work tree start at least 3 s apart, and at least ten times the last run's
duration apart, so a repository where git takes 2 s is read every 20 s. Without a usable git
(`no_git`, `git_unsupported`) the daemon looks again once a minute. At most two git jobs run at
once in the whole daemon, these requests included. So an edit made in a pane shows within a few
seconds, and one made elsewhere (an editor outside Clotho) within 15 s. A new summary comes as
a `pane` event, and only when its numbers or its `token` changed.

**The change token.** Feature `git.changes.token`, since 0.1.33. The counts can't tell a client that its list
or its open diff is stale: editing a changed file again often leaves `files`, `added` and
`removed` as they were. `token` can.

- What it covers: HEAD's commit; the base's commit and name; git's own status listing, whole
  (every changed path with its status letters and the ids of its contents in HEAD and the
  index); the line counts; and the size and modification time (to the nanosecond) of
  `<git dir>/index` and of each changed file in the work tree. So it also moves when a changed
  file is edited again with every count left as it was, when an untracked file is rewritten,
  and when a change is staged without touching the file. It is made from what a summary run
  reads anyway: no git call of its own.
- It does not depend on `limit`, and a clean work tree has one too.
- The cap: file sizes and times are taken for the first 2,000 changed paths of the work tree,
  in path order. In a work tree with more, an edit to a file past them moves the token only
  when it also moves a count or git's status listing.
- It is an opaque string: compare it for equality only. It is not stable across daemon
  versions, and it is not a hash a client can compute.
- The `git.changes` reply carries the same value top-level, as `token`: the token of exactly
  the list in that reply.

What a client does with it:

- **Stop polling.** Against a daemon with `git.changes.token`, don't refresh `git.changes` or
  `git.diff` on a timer. The pane's `changes.token` says when there is something new.
- **Hold the token of what you show.** Keep the `token` of the `git.changes` reply the list
  came from, and for an open diff the token that was current when it was asked for.
- **Reload on a difference.** When a `pane` event brings a `changes.token` that differs from
  the held one, ask `git.changes` again, and `git.diff` again for the open file (it may answer
  `not_changed` now: the file went back to what it was). When the tokens are equal there is
  nothing to do, whatever else in the pane changed.
- A `changes` of `null` (with `changes_reason`) has no token: keep what is shown and show the
  reason, as before.
- Against a daemon without the feature, poll as before.

**`git.changes`** lists the files of both groups for a pane's work tree:

```json
→ {"id": 4, "method": "git.changes", "params": {"pane": 3, "limit": 500}}
← {"id": 4, "result": {
     "root": "/Users/me/Projects/clotho-fix", "branch": "fix-login", "head": "a1b2c3d",
     "uncommitted": {
       "files": [
         {"path": "src/login.rs", "status": "modified", "added": 12, "removed": 2, "binary": false, "diffable": true},
         {"path": "src/auth.rs", "old_path": "src/session.rs", "status": "renamed", "added": 0, "removed": 0, "binary": false, "diffable": true},
         {"path": "notes.txt", "status": "untracked", "added": 28, "removed": 0, "binary": false, "diffable": true}
       ],
       "total": 3, "added": 40, "removed": 2, "truncated": false
     },
     "branch_changes": {
       "base": "origin/main", "base_head": "9f8e7d6", "merge_base": "9f8e7d6", "commits": 4,
       "files": [..], "total": 7, "added": 120, "removed": 30, "truncated": false
     },
     "branch_reason": null,
     "token": "9c1e5b0a77d2f431"
   }}
```

- `limit` is the most files per group: 500 when left out, 2,000 at most (more is read as
  2,000). `files` is sorted by path and cut there, with `truncated: true`; `total`, `added` and
  `removed` are for the whole group, and are the summary's numbers.
- `status` is `"added"`, `"modified"`, `"deleted"`, `"renamed"` (with `old_path`),
  `"untracked"` or `"conflicted"`. Treat unknown values as modified.
- `added` and `removed` are `null` for a file whose lines were not counted (a binary file, and
  the cases under the summary above). `binary` is true for a file git treats as binary, which
  includes any file over 8 MiB.
- `path` is exact when the file's name is valid UTF-8 without control characters. Otherwise it
  is a form to show (invalid bytes replaced, control characters dropped) and `diffable` is
  false: `git.diff` can't be asked for that file.
- `branch_changes` is `null` when there is nothing to compare, and `branch_reason` says why:
  `"no_base"` (on the base branch, no base, or an unborn HEAD), `"no_merge_base"`, or what
  failed (`"timeout"`, `"too_large"`, `"partial_clone"`, `"error"`). `base_head` and
  `merge_base` are 7-character shas.
- The reply also becomes the panes' `changes` summary, so the list a client shows and the
  counts on the pane agree.
- `token` (top-level, feature `git.changes.token`, since 0.1.33) is the change token of this list: the value
  the panes' `changes.token` has while nothing changed since. See "The change token" above.
- Errors: `not_found` (no such pane), `not_a_repo` (the pane's cwd is in no work tree),
  `no_git`, `git_unsupported`, `timeout`, `git_failed` (git's first line as the message; also
  a list of changed files over 4 MiB).

**`git.diff`** gives one file's diff as hunks:

```json
→ {"id": 5, "method": "git.diff", "params": {"pane": 3, "path": "src/login.rs", "group": "uncommitted", "context": 3}}
← {"id": 5, "result": {
     "path": "src/login.rs", "old_path": null, "status": "modified", "binary": false,
     "truncated": false, "added": 2, "removed": 1,
     "hunks": [
       {"old_start": 10, "old_lines": 3, "new_start": 10, "new_lines": 4, "header": "fn login() {",
        "lines": [
          {"t": " ", "old": 10, "new": 10, "text": "    let user = find(name);"},
          {"t": "-", "old": 11, "new": null, "text": "    check(user);"},
          {"t": "+", "old": null, "new": 11, "text": "    let user = user?;"},
          {"t": "+", "old": null, "new": 12, "text": "    check(&user)?;"},
          {"t": " ", "old": 12, "new": 13, "text": "}"}
        ]}
     ]
   }}
```

- `group` is `"uncommitted"` (the work tree against HEAD) or `"branch"` (HEAD against the
  merge base). `path` is a file's `path` from `git.changes`, and for a renamed file `old_path`
  is its `old_path`. `context` is the unchanged lines around each change: 0 to 20, 3 when left
  out.
- Each line has its type `t` (`" "` unchanged, `"+"` added, `"-"` removed), its line number
  in the old file (`old`) and the new one (`new`), `null` on the side it isn't in, and its
  `text` without the line end. That is enough to draw the diff unified or side by side.
  `no_newline: true` marks a last line that has no newline at its end. `header` is what git
  prints after the hunk's `@@` (usually the enclosing function), or empty.
- An untracked file comes as one hunk of added lines.
- **Limits.** A diff is cut at 1 MiB of patch or 20,000 lines, with `truncated: true` (the
  hunks up to there are whole lines, and `added` and `removed` count only what is in the
  reply). A line is cut at 2,000 characters, with `cut: true` on it. A binary file, or one over
  8 MiB, gives `binary: true` and no hunks.
- `text` is always valid UTF-8: bytes that aren't are replaced with U+FFFD. It is the file's
  content and may hold anything else, control characters and escape sequences included: see
  docs/security.md, "For client authors".
- Errors, besides those of `git.changes`: `bad_request` (no `path`, a `group` that is neither
  of the two, `context` over 20), `bad_path` (a path that is absolute, has a `..`, `.` or empty
  component or a control character, or is longer than 4096 bytes; an untracked path that is not
  a regular file) and `not_changed` (the file has no changes in that group).

Both requests are answered when git is done, and other requests on the connection go ahead
meanwhile. Each has 10 s in all, the wait for one of the two git slots included, and 6 s of git;
past that the reply is `timeout` and its git is killed. Nothing is cached between requests.

**How git is run.** The daemon runs the machine's own git (2.31 or later), found on its PATH,
then in `/opt/homebrew/bin` and `/usr/local/bin`, and on macOS in the developer tools
(`/usr/bin/git` itself is never run: without the tools it opens an install dialog). It runs
only these commands: `config --list`, `status --porcelain=v2`, `diff-index`, `diff-tree`,
`merge-base`, `rev-list --count`, `rev-parse`, `hash-object` (of nothing, for the empty tree),
and for a worktree `check-ref-format`, `worktree add --no-checkout`, `read-tree --reset -u HEAD`
in the new worktree (under a config listing made there, so what the config includes only for
that worktree's git dir or branch is overridden too), and `worktree remove` and `update-ref -d`
to take back one that failed. It runs them from `/`, with an
empty environment, without the system and global config, with every setting that could run a
program or reach the network overridden, and with a timeout, an output cap and a process-group
kill on every call. It never writes to the repository for a summary, a list or a diff (the
index included), never fetches, and never looks inside a submodule. It reads untracked files
itself. docs/security.md has the full invocation and what was measured.

## Restore after restart

The holder keeps every shell across serve restarts and upgrades. When the holder itself goes
away (the machine restarts, or it is killed), the shells go with it. For that case the daemon
saves the layout to a file and brings it back on the next start.

- **What is saved.** The model: workspaces (names, order, active tab), tabs (titles, order,
  active pane), split trees (axes, ratios) and focus. For each pane it saves the cwd, the
  command, the size, and the agent: the pane's agent if it is Claude Code or Codex, with its
  session id when one is known (hooks, or Claude Code's own record; see below), or (since
  0.1.38) Antigravity, which is resumed only with a session from its hooks. Before 0.1.25
  only agents with a session were saved. Claude's hooks send `session_id`; Codex's notify payload
  sends `thread-id`; Antigravity's hooks send its conversation id. Since 0.1.22 the session also survives serve restarts and upgrades (see
  `source` under [Agents](#agents)). A serve that adopts a holder keeps the sessions the file
  already had, for panes where an agent of that kind still runs, until the agent's hooks
  report its own. That covers upgrading from 0.1.21, which didn't keep them. Scrollback, screen
  contents and pane titles (set by applications) are not saved.
- **Sessions without hooks (since 0.1.25).** A Claude Code found by detection (no hooks
  installed) has its session read from Claude Code's own record of the process,
  `$CLAUDE_CONFIG_DIR/sessions/<pid>.json` (default `~/.claude/sessions/`), at most every 5 s.
  The daemon only reads it. The record must name that pid and the process's cwd, and the id must
  match the pattern below; otherwise the pane has no session, as before. The session then shows
  in the pane's `agent.session` too. Codex without its notify hook still has none, and neither
  has Antigravity without its hooks (OSC 7501 carries no session).
- **Agents that end before a reboot (since 0.1.25).** A reboot or logout ends the agents first
  (they quit on SIGTERM; an interactive shell ignores it) and the daemon a moment later. So when
  a pane's agent goes away and its shell stays, the file keeps that agent and session for 10 s
  more. An agent the user quits is dropped from the file after that. A restored pane's agent is
  kept the same way while it starts again.
- **Where.** `layout.json` in the state dir: `~/.local/state/clothod/` (or
  `$XDG_STATE_HOME/clothod/`) on Linux, and `~/Library/Application Support/clothod/` on macOS.
  It is written atomically (temp file, fsync, rename) with mode 0600, 0.5 s after the layout
  settles. Writes are held back for 5 s after any pane exits, so a shutdown that ends the shells
  before the daemon can't save an emptied layout. Ephemeral (test) instances never read or write
  one, unless `$CLOTHOD_LAYOUT_FILE` names the file to use.
- **When it is restored.** Only when serve starts a fresh holder: one with no state and no
  panes. A serve that adopts a running holder never restores anything; that covers restarts,
  crashes and in-place upgrades. The file must also belong to this instance: the same host name
  and runtime dir, and a format no newer than the daemon's. A file that doesn't parse is moved
  aside to `layout.json.corrupt-<unix secs>` and nothing is restored. The holder gets a state
  before the first pane is spawned, so a serve started after a crash mid-restore adopts and
  doesn't restore a second time. After a restore, the file follows the new live state.
- **Forgetting.** Closing workspaces, tabs and panes is how a layout is forgotten: the file
  follows. A shutdown (`clothod shutdown`, `daemon.shutdown`) ends every shell but keeps the
  layout, so the next start brings it back (for example after the one-time restart a legacy
  holder needs). `clothod shutdown --forget`, or `daemon.shutdown` with `"forget": true`, also
  deletes the saved layout. The CLI deletes it even when no daemon is running, but only a
  layout the targeted instance owns (since 0.1.27): the file `CLOTHOD_LAYOUT_FILE` names, else
  the user's own layout only when the target is the default runtime dir and the run isn't
  ephemeral. `shutdown --forget` aimed at a test instance never deletes the user's layout.
- **How.** Each saved pane gets a fresh shell in its saved cwd (`$HOME` if that is gone). The
  shell is the saved command if it was a shell, else the user's login shell. Workspace, tab and
  split ids are the saved ones; pane ids are new, and so is `instance`. A pane whose agent had a
  session gets one line typed into the shell once it is up: `claude --resume=<id>`,
  `codex resume -- <id>` or (since 0.1.38) `agy --conversation=<id>`, so the id can only be read
  as the session. Flags from the original run are not carried over.
  A pane whose agent (Claude Code or Codex) had no known session (since 0.1.25) gets
  `claude --continue` or `codex resume --last` instead, which open the latest conversation in
  the shell's folder. That happens only when it is unambiguous: the pane's saved cwd still
  exists, and no other saved pane had an agent of that kind in that cwd, with a session or
  without. Otherwise the pane gets a bare shell, so two panes never open the same
  conversation. **Antigravity is never continued**: it is resumed by id or not at all, so an
  Antigravity pane without a session from its hooks gets a bare shell. The agent runs from the
  shell, so the shell stays when it exits. If the resume fails (unknown session, agent not
  installed), the shell shows the error; nothing is retried. Only session ids matching
  `[A-Za-z0-9][A-Za-z0-9_-]{0,127}` are kept at all: one from `agent.report` or a hook that
  doesn't match (it could read as a flag, say) counts as no session. A pane that fails to spawn is left out.
- **Marking.** A restored pane carries
  `"restored": {"at": <unix secs>, "agent": "claude"|"codex"|"antigravity"|null, "session": <id>|null, "continued": <bool>}`.
  `agent` is set when a line was typed: `session` when it resumed that session, or
  `continued: true` (with `session: null`) when it continued the latest conversation in the
  folder. `continued` is new in 0.1.25; it is false otherwise. `"antigravity"` (since 0.1.38)
  always comes with its `session` and `continued: false`. The field stays, also across
  serve restarts and upgrades, until one of these clears it for every client (a `pane`
  event):
  - `pane.dismiss_restored`;
  - the user types in the pane: INPUT, `pane.input` or `pane.keys`, but not focus or mouse
    reports.

  Clients can show a quiet note such as "Restored after restart" ("· resumed Claude session",
  or "· continued the latest Claude conversation in this folder").

## Commands

`pane`, `tab`, `workspace` and `split` in params are IDs. Spawn options are shared by every
method that creates a pane:

```json
{"command": ["/bin/zsh", "-l"], "cwd": "/path", "env": {"K": "V"}, "cols": 80, "rows": 24,
 "scrollback_lines": 2000}
```

All spawn options are optional. The defaults are the user's `$SHELL` as a login shell, `cwd` in
`$HOME`, and a size of 80×24. `scrollback_lines` (0 to 50,000) is how much history the daemon
keeps for this pane, which is what a reattaching or newly started client can get back. Without
it, the pane follows the machine's setting (see [Settings](#settings)), also when that changes
later; with it, the pane keeps its own value. Either way a pane keeps its value across daemon
restarts. Children get `TERM=xterm-256color`, `COLORTERM=truecolor`,
`TERM_PROGRAM=clotho`, `TERM_PROGRAM_VERSION=<clothod version>`, `CLOTHO_PANE=<id>` and
`CLOTHOD_SOCKET=<daemon socket>` (see [Agents](#agents)), and, when the daemon itself has no
`LANG`, `LC_ALL` or `LC_CTYPE`, a UTF-8 `LANG` (macOS: the user's region, as Terminal sets it, else
`en_US.UTF-8`; Linux: `C.UTF-8`). The spawn's `env` comes after these and wins. **Every pane gets
them, however it starts:** a new tab or split from any client, and a pane brought back after a
restart with its agent resumed ([Restore after restart](#restore-after-restart)), also when the
daemon was started at login by launchd or systemd with a bare environment. Before 0.1.30 restored
panes had none of the terminal variables, so programs in them (Claude Code) ran without color;
`TERM_PROGRAM_VERSION` and the `LANG` default are new in 0.1.30.

| method | params | result |
|---|---|---|
| `hello` | `protocol`, `client`, `features?` (`[string]`), `colors?` | see Handshake |
| `ping` | – | `{}`: cheap liveness check for client heartbeats |
| `state.get` | – | model (above) |
| `events.subscribe` | – | `{}`, then the daemon sends a `state` event right away and events after that |
| `events.unsubscribe` | – | `{}` |
| `workspace.create` | `name?`, spawn options, `worktree?` | `{"workspace", "tab", "pane"}`, plus `"worktree"` when one was asked for; see [Worktree Tabs](#worktree-tabs) |
| `workspace.rename` | `workspace`, `name` | `{}` |
| `workspace.close` | `workspace` | `{}` (hangs up all its panes) |
| `workspace.move` | `workspace`, `index` | `{"index"}`: its final place; see [Moving tabs and workspaces](#moving-tabs-and-workspaces) |
| `tab.create` | `workspace`, spawn options, `worktree?` | `{"tab", "pane"}`, plus `"worktree"` when one was asked for; see [Worktree Tabs](#worktree-tabs) |
| `tab.rename` | `tab`, `title` (null clears it) | `{}` |
| `tab.close` | `tab` | `{}` |
| `tab.move` | `tab`, `index`, `workspace?`, `focus?` | `{"workspace", "index"}`: the tab's final place; see [Moving tabs and workspaces](#moving-tabs-and-workspaces) |
| `pane.move` | `pane`, `to_pane`, `direction?` (default `right`), `ratio?` (default 0.5), `focus?` (default true) | `{"workspace", "tab", "split"}`: moves the live pane beside `to_pane`; see [Moving panes](#moving-panes) |
| `tab.join` | `tab`, `to_pane`, `direction?`, `ratio?`, `focus?` | `{"workspace", "tab", "split"}`: moves all of the tab's panes, its split as it is, beside `to_pane`; the tab closes. See [Moving panes](#moving-panes) |
| `pane.split` | `pane`, `direction` (`right`, `down`, `left`, `up`), `ratio?` (default 0.5), spawn options | `{"pane", "split"}` |
| `pane.close` | `pane` | `{}`: sends SIGHUP to the pane's process group and removes the pane from the layout |
| `split.set_ratio` | `split`, `ratio` | `{}` (emits `layout.delta` to `sync.delta` clients, `state` to others) |
| `focus` | `pane` (or `tab` or `workspace`), `client_only?` (bool, default false) | `{}` when shared (emits `focus.changed` to `sync.delta` clients, `state` to others); with `client_only: true`, updates only this client's per-client focus without touching shared `Model.focus` or notifying other clients and returns `{"workspace", "tab", "pane"}` |
| `pane.subscribe` | `pane`, `have_seq?`, `scrollback?`, `viewport?` | see Pane data |
| `pane.unsubscribe` | `pane` | `{}` |
| `pane.viewport` | `pane`, `cols`, `rows` | `{}` (see Resize) |
| `pane.focus` | `pane` | `{"cols", "rows"}`: this client's viewport sets the size (see Resize; since 0.1.28) |
| `pane.resize` | `pane`, `cols`, `rows` | `{}`: sets the size now, whatever the viewports say |
| `pane.input` | `pane`, `data` (UTF-8 string) | `{}`: same as an INPUT frame, for clients without binary framing |
| `pane.keys` | `pane`, `text?`, `keys?` (list of key names) | `{}`: input encoded for the pane's current modes (see below). Counts as input like an INPUT frame. `question_pending` (since 0.1.40) for a non-empty `text` while the pane's agent is a hook-reported Antigravity with `questions`: nothing is sent |
| `pane.paste` | `pane`, `text` (UTF-8, `<= 2 MiB`), `bracketed?` (bool; defaults to pane's `?2004` mode) | `{"bytes", "bracketed"}`: normalizes `\r\n`/`\n` to `\r`, strips embedded bracketed-paste breakout markers (`ESC[201~`, `ESC[200~`, C1 CSI) to a fixed point when bracketed, and streams asynchronously in paced 4 KiB chunks in per-pane FIFO order without blocking the client loop or starving interactive keystrokes (feature `pane.paste`) |
| `pane.paste_file` | `pane`, `name` (`<= 128` B, strict allowlisted extension, no `/`, `\`, `..`, leading `.`/`-`, or control chars), `data_base64` (`<= 4 MiB` decoded), `paste_path?` (bool, default true) | `{"path", "bytes"}`: atomically writes a `0600` file into `~/.cache/clotho/paste/` (`0700`, refusing symlinks, non-clobbering), prunes files `> 7` days old in the background, and when `paste_path` is true writes the shell-escaped path (bracketed if `?2004` is active) to the pane PTY in one round-trip (feature `pane.paste`) |
| `pane.dismiss_restored` | `pane` | `{}`: clears the pane's `restored` for every client (a `pane` event). Idempotent; `not_found` for an unknown pane. See [Restore after restart](#restore-after-restart) |
| `pane.search` | `pane`, `query`; optional `regex`, `case_sensitive` (both default false), `limit` (1–1000, default 100), `before` (`{line, col}`) | matches in the scrollback and screen, newest first; see [Searching scrollback](#searching-scrollback) |
| `pane.search_all` | `query`; optional `regex`, `case_sensitive` (both default false), `limit` (1–1000, default 100) | `{"matches": [{"pane", "start", "end", "text", "line_text"}], "truncated": bool}`: machine-wide search across all panes within a 200 ms wall-clock budget (feature `search.all`) |
| `pane.commands` | `pane`, `limit?` (1–500, default 50) | `{"pane", "commands": [{"index", "command", "started_at", "ended_at", "exit_code", "row_start", "row_end"}], "max": 500}` (feature `pane.commands`) |
| `pane.command_output` | `pane`, `index?` (defaults to latest completed command) | `{"pane", "index", "command", "exit_code", "output", "truncated", "evicted"}`: plain text of command output capped at 64 KiB (feature `pane.commands`) |
| `pane.text` | `pane` | `{"lines": [..], "cursor": [col, row], "cols", "rows", "seq", "modes": {"kitty_flags", "bracketed_paste", "app_cursor", "app_keypad"}}`: plain text of the visible screen, plus the input modes the application set (debugging and tests) |
| `git.changes` | `pane`, `limit?` | the changed files of the pane's work tree, in two groups; see [Changes](#changes) (since 0.1.32, feature `git.changes`) |
| `git.diff` | `pane`, `path`, `group` (`"uncommitted"` or `"branch"`), `old_path?`, `context?` | one file's diff as hunks; see [Changes](#changes) |
| `git.commits` | `pane`, `limit?` (1–50, default 20) | `{"root", "branch", "head", "base", "merge_base", "branch_only", "commits": [{"sha", "short_sha", "subject", "author", "authored_at"}], "truncated"}` (feature `git.v2`) |
| `worktree.list` | `pane` | `{"worktrees": [{"path", "head", "branch", "detached", "bare", "locked", "prunable", "is_main"}]}` (feature `git.v2`) |
| `worktree.remove` | `pane`, `path` (absolute), `force?` (bool, default false) | `{"removed": true, "path", "branch"}` via hardened `git worktree remove`; refuses `not_a_worktree`, `main_worktree`, `worktree_dirty`, `worktree_unmerged`, `worktree_locked` unless `force: true` (feature `git.v2`) |
| `peek.subscribe` | `panes?` (ids; all panes when left out), `lines?` (1–12, default 2) | `{"peeks": [{"pane", "lines": [..]}]}`, then `peek` events; see [Peek](#peek) (since 0.1.32, feature `peek`; 12-line cap since Phase 2) |
| `peek.unsubscribe` | – | `{}` |
| `client.active` | – | `{}`: backwards-compat alias to `client.presence {state: "focused", focused_panes: []}` for a Mac app (since 0.1.31, feature `alerts`) |
| `client.presence` | `state` (`"focused" \| "present" \| "away"`), `focused_panes?` (`[u64]`), `device_id?` (`string \| null`) | `{}`: explicit cross-device presence from Mac, iOS, and iPad clients (feature `presence`); see [Presence-aware arbitration](#presence-aware-arbitration) |
| `notify.set` | `scope` (`"machine" \| "workspace" \| "pane"`), `id?` (required for workspace/pane), `mode?` (`"smart" \| "action_only" \| "notify_done" \| "muted" \| null`), `watch_once?` (bool), `snooze_until?` (`number \| null`) | `{"scope", "id"?, "notify_mode", "watch_once", "snooze_until"}` (feature `alerts.v2`); see [3-tier alerts and policy](#3-tier-alerts-and-policy) |
| `push.register` | `device`, `handle`, `key`, `label`, `relay`, `env?`, `clear_enabled?` (bool, default false), `done_push?` (`"auto" \| "always" \| "never"`, default `"auto"`) | `{}`: register or update a phone for encrypted push alerts (and optional `/v1/clear` dismissal) |
| `push.log` | `limit?` (1–200, default 50) | `{"entries": [...], "max": 200}`: privacy-safe ring buffer of push decisions (zero plaintext messages/commands; feature `alerts.v2`) |
| `hooks.status` | – | `{"agents": [{"agent", "status", "chained", "installed", "up_to_date", "file", "exists", "dir_exists", "error"?}]}` (feature `hooks`); see [Hooks RPC](#hooks-rpc) |
| `hooks.install` | `agent` (`"claude" \| "codex" \| "antigravity" \| "copilot"`) or `agents` (`[string]`) | `{"results": [{"agent", "file", "changed", "status", "backup", "message"}], "agents": [...]}` (only call after explicit user confirmation; feature `hooks`) |
| `hooks.uninstall` | `agent` (`"claude" \| "codex" \| "antigravity" \| "copilot"`, or the retired `"gemini"`: it removes the Gemini CLI hooks an older clothod installed) or `agents` (`[string]`) | `{"results": [{"agent", "file", "changed", "status", "backup", "message"}], "agents": [...]}` (feature `hooks`) |
| `settings.get` | – | the settings object; see [Settings](#settings) |
| `settings.set` | any settings to change, e.g. `scrollback_lines`, `notification_rewrite`, `min_turn_secs`, `stall_timeout_secs` | the settings object, plus `applied_panes`; see [Settings](#settings) |
| `service.status` | – | the service object; see [Start at login](#start-at-login) |
| `service.install` | – | the service object, after the login unit is written and registered |
| `service.uninstall` | – | the service object, after the login unit is removed (the daemon keeps running) |
| `daemon.health` | – | `{"version", "build_id", "uptime_secs", "panes", "clients", "serve_rss_bytes", "holder_rss_bytes", "push_devices", "rewrite_health": {"state", "at"}}`: privacy-safe machine health telemetry with zero paths, hostnames, CLI stderr/reasons, or device secrets (feature `daemon.health`) |
| `daemon.stop` | – | `{}`, then the logic process exits; shells keep running in the holder |
| `daemon.shutdown` | `forget?` (bool) | `{}`, then all panes are hung up and the holder and daemon exit. The saved layout stays, so the next start restores it; with `forget: true` it is deleted (see [Restore after restart](#restore-after-restart)) |

**`pane.keys`** is for clients that want to say "press Enter" rather than produce bytes:
quick replies, scripted driving, remote controls. `text` is sent first, wrapped in
`ESC[200~`…`ESC[201~` when the application turned on bracketed paste (`?2004`). Then each key
in `keys` is encoded the way a terminal would for the application's current modes: DECCKM
(SS3 cursor keys), the keypad mode, and kitty keyboard flags. For example, Enter is `\r`
normally and `ESC[13u` under kitty "report all keys as escape codes", and Esc becomes
`ESC[27u` under kitty "disambiguate". Key names: `enter`, `tab`, `backspace`, `escape`/`esc`,
`space`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `insert`, `delete`,
`f1`–`f12`, or a single character. Each can take the modifiers `shift+`, `alt+` and `ctrl+`, as
in `ctrl+c` or `shift+tab`. An unknown key name is `bad_request` and nothing is sent. The
daemon doesn't advertise kitty keyboard support, because terminal clients send legacy
encodings, but it tracks flags an application sets anyway, so `pane.keys` stays correct.

**`question_pending`** (since 0.1.40, feature `agent.answer`). While the pane's agent is a
hook-reported Antigravity (not a script's) whose `questions` is non-empty (see
[Answering an Antigravity question](#answering-an-antigravity-question)), a `pane.keys` with a
non-empty `text` is refused with `question_pending` and sends nothing, its `keys` included.
In that picker Enter takes the highlighted option, so text typed with Enter would pick
whichever option is highlighted, not the one typed. The rule is `questions` alone, in any
state and with or without a `question`: from the `PreToolUse` hook's report on (the picker is
drawn before Antigravity's `blocked` arrives, and that `blocked` can be held back by the
pane's rate limit while the agent still reads `running`), for a view-only question, for one
whose call the hook could not offer for answering, and for one `agent.answer` already
answered, until something removes `questions` (the list is under "What ends it" there). A
`pane.keys` with `keys` alone (or an empty `text`) passes.

What a client can send into a pane, and whether this check applies:

| request | checked | why |
|---|---|---|
| `pane.keys` with non-empty `text` | yes: `question_pending` | every reply a client types for an agent goes this way: an option chip (its label and Enter), Quick Reply, and a reply from a notification |
| `agent.answer` | its own guard | the only request that answers the picker |
| `agent.decide` | not applicable | it answers a `requests` entry through the hook and types nothing; Antigravity has no `requests` |
| `pane.keys` with `keys` alone | no | single keys the user presses (an arrow, Escape) |
| INPUT frames, `pane.input` | no | the user typing in the terminal, which always works |
| `pane.paste`, `pane.paste_file` | no | the terminal's own paste, which the user makes in the Pane like typing. A client must not send an agent reply through them |

INPUT frames for a pane that doesn't exist are dropped silently. There is no reply for an INPUT
frame.

| `agent.decide` | `pane`, `request` (an id from the agent's `requests`), `decision` (`"allow"` or `"deny"`), `message?` (for deny: told to the agent, at most 300 chars), `answers?` (object `{"<question>": "<answer>"}`, `<= 8` entries, string values only, `<= 300` char keys, `<= 512` char values; passed back to `AskUserQuestion` hooks on `"allow"` as `updatedInput`) | `{}`. Answers that request only, once: `stale` if it was already answered, retired (answered in the terminal, the turn ended, its hook went away) or never existed. See [Permission requests](#permission-requests) |
| `agent.answer` | `pane`, `question` (the `id` of the agent's `question`), `index?` (which question of the call, from 1: the agent's `question.step.index`; required when `question.count` is more than 1 or the step is multi-select; since 0.1.41), and exactly one of `option` (a number from 1), `options` (a non-empty list of numbers from 1, for a multi-select step; since 0.1.41), `text` (a string) or `skip` (`true`) | `{}`: the keys for that answer went to Antigravity's question picker, as one write. Errors, on any of which nothing is sent: `bad_request` (also an `index` that is 0 or past `question.count`); `not_found`; `stale` (the question is gone or was answered; since 0.1.41 also: `index` is not the question showing, or that question was already answered from a client); `not_showing` (the picker's list page for that question is not provably on the pane's screen, which is also what a request without `index` gets for a call with several questions; since 0.1.41 also: a multi-select step has a box already checked or not all its option lines visible); `unsupported` (not a way this question takes); `busy` (another answer went to the pane less than 500 ms ago; since 0.1.41 also, with or without `index`: input was written to the pane, by anyone, and its screen has not caught up with it yet, for at most 2 s after that input). Since 0.1.40, feature `agent.answer`; `index` and `options` since 0.1.41, feature `agent.answer.steps`. See [Answering an Antigravity question](#answering-an-antigravity-question) |
| `agent.permission` | `pane`, `pid`, `tool`, `tool_input?`, `req_kind?` (`"question" \| "plan" \| "permission"`), `choices?` (`[string]`, at most 6, 80 chars each), `questions?` (`[{question, header?, multi_select, options: [{label, description?}]}]`, at most 4 questions, 6 options each), `key`, `kind?`, `session?`, `at?` (unix seconds when the hook started; since 0.1.42) | Sent by `clothod report --claude-permission` (Claude Code's PermissionRequest hook), not by apps. The reply waits until a client decides: `{"decision": "allow"\|"deny", "message"?, "answers"?}`, or `{"retired": true}`. Since 0.1.42 a request from a turn Claude Code's `Interrupt` already ended (its `at` is no later than the Interrupt's) is refused with the error `ignored` (`the turn was interrupted`), and the hook prints nothing, as for `retired` |
| `agent.report` | `pane`, `state` (or `"clear"`), `kind?`, `message?`, `session?`, `pid?`, `prompt?` (starts a turn; `""` for one the user didn't type), `tool?`, `tool_input?` (`tool: ""` clears both), `tool_event?` (`"pre" \| "post" \| "fail"`), `tool_error?`, `choices?` (`[string]`), `questions?` (structured `AskUserQuestion` array; since 0.1.40 also Antigravity's `ask_question`), `question?` (`{"id", "count", "options", "steps"?}`: the Antigravity `ask_question` call that `questions` belong to; taken only for kind `antigravity` with `tool_event: "pre"`, see [Answering an Antigravity question](#answering-an-antigravity-question); since 0.1.40, feature `agent.answer`; `steps` (`[{"options", "multi"}]`, one per question) since 0.1.41, feature `agent.answer.steps`), `tail?` (the end of the agent's last reply, at most 600 chars; since 0.1.31, feature `alerts`), `full_reply?` (full turn reply, sanitized and capped at 16 KiB; feature `agent.turns`), `needs_user?` (a bool: the reporter's own answer to "does the user have to act"; since 0.1.33, feature `agent.kinds`), `session_start?` (a bool, with `state: "starting"`: this `starting` is the agent's own hook saying a session began, which comes to rest when nothing follows it; see `starting` under [Agents](#agents). `clothod report` sets it; believed only for the kinds `claude`, `copilot`, `antigravity` and `gemini`; since 0.1.41), `interrupted?` (a bool, with `state: "done"`: the turn was cut short, and a tool it was in (its `pre` came, no `post` or `fail`) is recorded as not ok in the closed turn's `tools`. With `needs_user: false`, the agent comes to rest as an OSC 7501 `idle` does: `done` with `idle: true`, no attention, no push and no rewrite; see [OSC 7501](#osc-7501). `clothod report --claude-hook` sends it for Claude Code's `Interrupt`; since 0.1.42), `at?` (unix seconds when the reporter's hook started. `clothod report --claude-hook` sends it on every Claude Code hook report. An `interrupted` report older than the turn the agent is in now, a turn that started after the reporter ran, is ignored; after an `interrupted` report, one from the turn it ended is ignored, see "Late hooks of an interrupted turn" under [Hooks RPC](#hooks-rpc); since 0.1.42). `kind` is any name (since 0.1.33; before, a name other than `claude` or `codex` became `other`): it is lowercased and kept when it is 1 to 32 of `a-z 0-9 . _ -`, and is `other` otherwise | `{}`, or `{"ignored": "nested"}` for a report from an agent the pane's agent runs; see [Agents](#agents); or (since 0.1.42) `{"ignored": "stale"}` for an `interrupted` report whose `at` is older than the turn the agent is in now (Claude Code ran `Interrupt` for the last turn, and it arrived after the next prompt's `UserPromptSubmit`): nothing changes; or (since 0.1.42) `{"ignored": "interrupted"}` for a Claude Code report from a turn its `Interrupt` already ended (see "Late hooks of an interrupted turn" under [Hooks RPC](#hooks-rpc)): nothing changes. With `pid`, the daemon checks that the process runs in that pane (same session as the pane's process, or a descendant) and otherwise answers `wrong_pane` |
| `agent.ack` | `pane` | `{}`: clears the agent's `attention` (the user resolved it; the only way a client clears it). During a settle window (`settling`) it cancels the pending rise instead. Since 0.1.33: a pane-bound agent (every `source: "osc"` agent, and a report from a script) in `waiting`, `done` or `error` is removed by it (the pane's `agent` is `null` after) unless the program that reported it still runs: then it stays, with `attention` false, until that program exits. Every other agent stays after an ack, as before. See [Agents](#agents), Clearing |
| `agent.history` | `pane`; optional `limit` (1–200, default 200), `since` (unix seconds: entries after it), `session` | `{"pane", "entries": [..], "max": 200}`, oldest first; see [Agent history](#agent-history) |
| `agent.turns` | `pane`; optional `limit` (1–50, default 50), `since_turn` (`u64`: turns with `turn_id > since_turn`) | `{"pane", "turns": [..], "max": 50, "active": <in-progress Turn or null>}`, oldest first; see [Structured Turn Timeline](#structured-turn-timeline) (feature `agent.turns`) |
| `agent.mute` | `pane`, `muted` (bool) | `{"agent": <agent>}`: mutes or unmutes the pane's agent; see [Agents](#agents). `not_found` if the pane has no agent |

File access (`fs.*`) is described in [Files](#files).

### Worktree Tabs

Feature `worktree`, since 0.1.32. `tab.create` and `workspace.create` take an optional
`worktree`, which makes a git worktree on a new branch and opens the new Tab (or Workspace) in
it:

```json
→ {"id": 9, "method": "tab.create", "params": {"workspace": 1, "cwd": "/Users/me/Projects/clotho",
     "worktree": {"name": "fix/login", "base": "origin/main"}}}
← {"id": 9, "result": {"tab": 14, "pane": 31,
     "worktree": {"path": "/Users/me/Projects/clotho-fix-login", "branch": "fix/login", "head": "9f8e7d6"}}}
```

- `cwd` is required with `worktree` and names the repository: any folder in one of its work
  trees (a pane's cwd will do).
- `name` is the new branch: 1 to 100 characters from letters, digits, `.`, `_`, `-` and `/`,
  and a valid branch name. The worktree's folder goes beside the repository's main work tree,
  named after it and the branch, with `/` as `-`: `clotho` and `fix/login` give
  `../clotho-fix-login`. This holds from inside a linked worktree too.
- `base` is where the branch starts: a branch, tag or commit, at most 255 characters. Left out,
  it is the HEAD of the work tree `cwd` is in. The new branch tracks nothing.
- The pane starts in the new folder (the worktree's `path`, whatever `cwd` was), and its
  `git.worktree` shows up like any linked worktree's. `head` is the 7-character sha the
  branch starts at. `worktree: null` is the same as leaving it out.
- The request is answered when the checkout is done (git gets up to two minutes), and other
  requests on the connection go ahead meanwhile. One worktree is made at a time.
- The checkout runs none of the repository's hooks (`post-checkout`) and none of its filters,
  so Git LFS files come out as pointer files until the user runs `git lfs pull` there. See
  docs/security.md.
- Errors:
  - `bad_request`: no `cwd`, or `worktree` is not `{name, base?}` with strings.
  - `not_found`: no such workspace (`tab.create`). Nothing is made when it is unknown as the
    request arrives. When the workspace is closed while the checkout runs, see below.
  - `not_a_repo`: `cwd` is in no work tree.
  - `worktree_unsupported`: the repository has no main work tree to go beside (a bare
    repository's worktree).
  - `worktree_name`: `name` is not a branch name of that form.
  - `worktree_exists`: the folder is already there (any file, folder or link at that path).
  - `branch_exists`: so is a branch of that name.
  - `bad_base`: `base` is not a commit in this repository (or the repository has no commit).
  - `no_git`, `git_unsupported`, `timeout`.
  - `git_failed`: git refused; the message is its first error line.
  - `spawn_failed`: the worktree was made but the pane could not be started.

  **Two errors leave the worktree and its branch behind**: `spawn_failed`, and a `tab.create`
  `not_found` whose workspace was closed during the checkout (the worktree was made by then, and
  there is no workspace left to put the Tab in). Nothing the daemon made is deleted behind the
  user's back. In both, the message ends with `(the worktree <path> on the new branch <branch>
  was created and is still there)`: show the message, since the code alone doesn't tell this
  `not_found` from the one where nothing was made.

  After any other error the repository is as it was: no folder and no branch are left. If git
  fails or times out half way, the daemon takes back what it made through git
  (`worktree remove --force --force`, and the branch only if it still points where it was
  created); should something remain, the message names it.
- The daemon's log records which client made which worktree. Removing a worktree is the
  user's to do (`git worktree remove`); there is no request for it.

## Events

| event | data | when |
|---|---|---|
| `state` | full model | right after `events.subscribe`, after any structural change (workspace/tab/pane created or closed, move/join, rename), and on focus/ratio changes for clients that did not opt into `sync.delta` |
| `focus.changed` | `{"rev", "workspace", "tab", "pane"}` | shared `focus` changed (only to clients that opted into `"sync.delta"` in `hello.features`; others receive `state`) |
| `layout.delta` | `{"rev", "workspace", "tab", "layout"}` | a split's ratio changed via `split.set_ratio` (only to clients that opted into `"sync.delta"` in `hello.features`; others receive `state`) |
| `pane` | one pane object, plus `"rev"` | a pane's fields changed (title, cwd, size, exit) |
| `bell` | `{"pane"}` | BEL from the pane |
| `agent` | `{"pane", "agent": <agent or null>, "from": <previous state or null>}` | an agent appeared, changed `state`, rose `attention`, promoted the next queued permission request, or went away (`agent: null`); see [Agents](#agents) |
| `agent.resolved` | `{"pane", "attention_id": <u64 or null>}` | an attention rise was resolved (clear, `agent.ack`, `agent.decide` on head request, `agent.mute`, agent resuming `running`/`starting`, or pane close/exit); clients should remove delivered local notifications for `pane` (feature `alerts.v2`) |
| `agent.turn` | `{"pane", "turn": <lightweight Turn>}` | a hooked agent turn finalized (`done` or `error`); omits `full_reply` and sets `"has_full_reply": true` when available via `agent.turns` (feature `agent.turns`) |
| `pane.resized` | `{"pane", "cols", "rows", "seq"}` | the pane's PTY size changed; see [Resize](#resize) |
| `pane.resync` | `{"pane"}` | the client fell behind on this pane, and a SNAPSHOT follows; see [Output](#output) |
| `pane.clipboard` | `{"pane", "target", "text"}` | the pane's application copied text with OSC 52; see [Clipboard](#clipboard-osc-52) |
| `settings` | the settings object | a client changed a setting (`settings.set` or machine `notify.set`), or `notification_rewrite_health` changed; see [Settings](#settings) |
| `service` | the service object | a client installed or removed the login unit; see [Start at login](#start-at-login) |
| `hooks` | `{"results": [...], "agents": [...]}` (the `hooks.install`/`uninstall` reply object) | a client installed or uninstalled agent hooks (`hooks.install`/`hooks.uninstall`); see [Hooks RPC](#hooks-rpc) |
| `peek` | `{"pane", "lines": [..]}` | the last lines of a pane changed; only to connections with a peek subscription; see [Peek](#peek) |

`state`, `focus.changed`, `layout.delta`, `pane`, `bell`, `agent`, `agent.resolved`, `agent.turn`, `settings`, `service` and `hooks` go only to connections that called `events.subscribe`. `pane.resized`,
`pane.resync` and `pane.clipboard` are part of a pane's data stream: they go to every subscriber of that pane,
whether or not it subscribed to events, in order with that pane's OUTPUT and SNAPSHOT frames.

For clients without `"sync.delta"`, focus and split-ratio changes arrive as a full `state` event.
For clients that opt into `"sync.delta"` in `hello.features`, `focus` arrives as `focus.changed`
(apply by setting `model.focus`, setting `workspace.active_tab = tab` when both are non-null,
setting `tab.active_pane = pane` when both are non-null, and updating `rev`), and `split.set_ratio`
arrives as `layout.delta` (replace that tab's `layout` and update `rev`). Structural changes
(create, close, rename, move, join, pane exit) always emit full `state` to all clients.

Per-client browsing (`client.presence` `focused_panes` or `focus {client_only: true}`) is
decoupled from shared `Model.focus`: a mobile client inspecting another pane never mutates shared
`Model.focus` or hijacks desktop focus, and closed panes are automatically pruned from
`focused_panes`.

A client keeps its model current by replacing everything on `state`, applying `focus.changed` /
`layout.delta` (when negotiated), and replacing one pane on `pane`. If `rev` jumps by more than one
between events the client saw, it missed nothing that matters: a later `state` covers structure,
and `pane` events always carry the whole pane.

### Peek

Feature `peek`, since 0.1.32. A peek is the last few lines of a pane's screen as plain text,
for showing what a pane is doing without subscribing to it (a sidebar row, an overview).

```json
→ {"id": 6, "method": "peek.subscribe", "params": {"panes": [3, 5], "lines": 2}}
← {"id": 6, "result": {"peeks": [{"pane": 3, "lines": ["Compiling clothod v0.1.32", "Finished in 4.2s"]},
                                 {"pane": 5, "lines": []}]}}
← {"event": "peek", "data": {"pane": 3, "lines": ["Finished in 4.2s", "$ cargo test"]}}
```

- `peek.subscribe` sets the connection's one peek subscription, replacing any earlier one.
  `panes` lists the panes wanted; left out (or `null`), it is every pane, also ones created
  later. `lines` is how many lines of each: 1 to 12, 2 when left out. Other values are
  `bad_request`. The reply has each wanted pane's lines as they are now (ids that name no pane
  are skipped), and no `peek` event of the new subscription comes before it.
- `lines` are the last non-empty rows of the visible screen (the alternate screen while an
  application uses it), oldest first, with leading and trailing spaces and all control
  characters removed, at most 200 characters each. There can be fewer than asked for, or none.
- A `peek` event carries a pane's lines again when they differ from what this connection was
  last sent. The daemon looks once a second, and only at wanted panes that got output or were
  resized since it last looked (a resize changes which rows are on the screen): at most one
  event per pane per second, and none while the text stays the same.
- `peek.unsubscribe` ends it, as does the end of the connection. It doesn't depend on
  `events.subscribe` or on `pane.subscribe`.
- Peeks are not part of the model: a `peek` event has no `rev`, changes no `rev`, and nothing
  about peeks is stored. A pane that closes just stops sending.

## Settings

Feature flag: `settings` in `hello.features`. Per-machine settings of the daemon, stored in
`~/.config/clothod/config.toml` (`$XDG_CONFIG_HOME/clothod/config.toml` if set). A client shows
them per machine, like "Start at login".

```json
→ {"id": 7, "method": "settings.get"}
← {"id": 7, "result": {
     "scrollback_lines": 2000,
     "notification_rewrite": true,
     "notification_rewrite_health": {"state": "ok", "reason": null, "at": 1763900000.5},
     "min_turn_secs": 30,
     "stall_timeout_secs": 600,
     "notify_mode": "smart",
     "watch_once": false,
     "snooze_until": null,
     "limits": {
       "scrollback_lines": {"min": 0, "max": 50000, "default": 2000},
       "min_turn_secs": {"min": 0, "max": 3600, "default": 30},
       "stall_timeout_secs": {"min": 0, "max": 86400, "default": 600}
     },
     "config": "/home/me/.config/clothod/config.toml"}}

→ {"id": 8, "method": "settings.set", "params": {"scrollback_lines": 10000}}
← {"id": 8, "result": {"scrollback_lines": 10000, "limits": {…}, "config": "…", "applied_panes": [3, 5]}}
```

- **`scrollback_lines`**: lines of history the daemon keeps per pane, which is what a
  reattaching or newly started client can get back (not the client's own scrollback). Integer,
  `limits.scrollback_lines.min`..`max`; clients take the limits from `settings.get` rather than
  hard-coding them.
  - It applies at once: to every new pane, and to every existing pane that follows the setting
    (spawned without its own `scrollback_lines`). `applied_panes` lists the panes that changed;
    each also gets a `pane` event with its new `scrollback_lines`. Lowering it drops those
    panes' oldest history right away; raising it gives them room, but nothing dropped comes
    back. Panes spawned with their own value keep it.
  - **Memory:** history costs about 24 bytes per column per line once it is used. Measured, one
    full 120-column pane takes 8 MB of daemon memory at 2000 lines, 31 MB at 10,000 and 142 MB at
    50,000, and every pane that fills up costs that much. A client choosing large values should
    say so to the user.
- **`notification_rewrite`** (since 0.1.29, feature `summary`): whether a small model rewrites
  notification text ([Notification text](#notification-text)). Boolean, default `true`. Off,
  agents' `summary` and push records' `sm` are the agent's message cleaned of Markdown, and no
  model runs. Clients show it per machine (a switch such as "Rewrite notification text with
  Claude Haiku"), reading it from `settings.get` and the `settings` event; a daemon without the
  `summary` feature doesn't have it, so the switch is hidden there.
- **`notification_rewrite_health`** (since 0.1.31, feature `alerts`): whether the rewrite works
  on this machine, as `{"state", "reason", "at"}`. It is in the result of `settings.get` and
  `settings.set` and in the `settings` event. **Read-only:** `settings.set` rejects it like any
  key it doesn't know (`bad_request`).

  | `state` | meaning |
  |---|---|
  | `"ok"` | the last rewrite that ran worked |
  | `"failing"` | the last rewrite that ran failed; `reason` says why |
  | `"unknown"` | the rewrite is on, but none has run since the daemon started |
  | `"off"` | `notification_rewrite` is false |
  | `"unavailable"` | there is no `claude` on this machine to run it |

  `off` and `unavailable` are checked first, in that order. A rewrite answered from the cache
  doesn't count as a run.
  - `reason`: for `failing`, one line of at most about 130 characters, else `null`. It is the
    helper's exit code and the first line it printed (`"exit 1: Not logged in · Please run
    /login"`), a fixed phrase when `claude` printed an error as its answer (`"claude said: not
    logged in"`, `api error`, `credit balance`, `invalid api key`, `rate limit`), or the time
    limit (`"no answer within 30s"`). An answer that may be notification text is never put there.
    An answer counts as such an error only in claude's own shapes: its first line begins like
    one (`API Error:`, `Invalid API key`, `Not logged in`, `Please run /login`, `Credit balance
    is too low`, `Rate limit reached` or `exceeded`), or, where a label line was asked for (a
    finished turn) and there is none, it is a single line of at most 200 characters with one
    of those phrases in it. A label line followed by text is always a rewrite, whatever the
    text says ("Added rate limit handling to the API client." is not a failed run).
  - `at`: when that run ended, in unix seconds (a float), for `ok` and `failing`; `null` for the
    other states.
  - When a rewrite changes it, every connection that called `events.subscribe` gets a `settings`
    event with the new object, so a client's settings view stays current. The daemon also writes a line to `clothod.log`
    when it starts failing (once per reason) and when it works again.
  - Clients show it under the rewrite switch: nothing extra for `ok`, `unknown` and `off`; "Not
    working: " and the `reason` for `failing` (for example "Not working: Not logged in"); and
    that Claude Code wasn't found for `unavailable`. While it fails, notifications still arrive,
    with the agent's own words cleaned of Markdown.
- **`min_turn_secs`** (feature `alerts.v2`): minimum turn duration in seconds (`0..=3600`, default
  `30`, persisted in `config.toml`) for a plain `done` turn with `needs_user: false` and zero git
  changes delta to classify as `review` instead of `passive`. Configurable via `settings.set`.
- **`stall_timeout_secs`** (feature `agent.rich`): seconds (`0..=86400`, default `600`, `0`
  disables, persisted in `config.toml`) a hooked agent may stay `running` with no hook/tool event
  and no PTY output before raising a `tier: "action"` stalled alert (`stalled: true` on `Agent`).
  Configurable via `settings.set`.
- **`notify_mode`, `watch_once`, `snooze_until`** (feature `alerts.v2`): machine-level defaults
  for notification policy (read-only in `settings.get` and `settings` events; updated via
  `notify.set {scope: "machine", ...}`). `notify_mode` and `snooze_until` persist in `config.toml`
  and holder state; `watch_once` persists in holder state and auto-disarms after firing once.
- `settings.set` takes only the keys it changes. It checks all of them first, so a bad value
  (`bad_request`: unknown key, wrong type, out of range) changes nothing. Then it writes the
  config file atomically, keeping its comments and other keys, and applies the change. A config
  file that isn't valid TOML is never overwritten: the answer is `config_failed`, and nothing
  changes. The daemon reads the file again when it starts, so edits by hand still work.
- Every connection that called `events.subscribe` gets a `settings` event with the new settings
  object (including the client that made the change).

## Start at login

Feature flag: `service` in `hello.features`. A per-machine "Start at login" toggle: a
LaunchAgent on macOS, a systemd user unit on Linux, managed by the daemon on that machine
(`clothod service install|uninstall|status` does the same from a shell). Clients show it per
machine and turn it on only when the user asks; nothing installs it on its own.

```json
→ {"id": 9, "method": "service.status"}
← {"id": 9, "result": {
     "supported": true, "manager": "systemd", "label": "clothod",
     "file": "/home/me/.config/systemd/user/clothod.service",
     "installed": false, "loaded": false, "up_to_date": false,
     "command": ["/home/me/.local/share/clothod/bin/current/clothod", "start"],
     "linger": false, "needs": ["linger"],
     "message": "Start at login needs lingering on Linux: … `sudo loginctl enable-linger me`, then try again."}}
```

| field | meaning |
|---|---|
| `supported` | a unit can be managed here (Linux: a systemd user manager answers). If false, `message` says why |
| `manager` | `launchd` or `systemd` |
| `installed` | **the toggle's state**: the unit file is there, so the daemon starts at the next login |
| `loaded` | the service manager has it right now (launchd: loaded in the GUI session; systemd: enabled) |
| `up_to_date` | the file is what `install` would write now. If it's false while `installed`, `service.install` again refreshes it |
| `command` | what it runs at login: `<install dir>/current/clothod start` |
| `linger` | Linux: whether lingering is on (`null` on macOS or if unknown) |
| `needs` | what is missing before `install` can work: `["linger"]` or `[]` |
| `message` | a sentence for the user when something is missing, or `null` |

What the unit does:
- At login it runs `clothod start` once. That starts the daemon unless it runs already, in
  which case it changes nothing, so there is never a second instance.
- It never restarts the daemon: there's no `KeepAlive` and no `Restart=`. The in-place upgrade
  stops serve and starts the new build itself, and a restarter would race it.
- It runs `current`, so after an upgrade it starts the new build with no rewrite.
- Removing it leaves the daemon and every shell running.

`service.install`:
- It's idempotent: an installed unit is rewritten and reloaded.
- It writes the unit and registers it with the service manager. On Linux it also starts the
  unit, which finds the running daemon.
- It's all or nothing: on failure, the file is removed again.

`service.uninstall`:
- It unregisters and deletes the unit. Not installed isn't an error.

Both answer with the new service object, and send a `service` event to event subscribers.

Errors:

| code | when |
|---|---|
| `needs_linger` | Linux without lingering; see below |
| `unsupported` | no service manager to talk to |
| `not_installed` | there is no `<install dir>/current/clothod` yet |
| `conflict` | a file that clothod didn't write is where the unit goes; it's left alone |
| `service_failed` | launchctl or systemctl failed; the message has their output |

**Linux and lingering.** Without lingering, the systemd user manager stops when the user's last
session ends, and it kills every process its units started, the daemon and all shells
included. A daemon started on demand by a client survives logout, so a unit would make things
worse. `service.install` therefore refuses with `needs_linger`, and clients should show
`message`. Turning lingering on (`sudo loginctl enable-linger <user>`) usually needs an admin, so
it's the user's step; clients don't run it. With lingering, the user manager starts at boot, so
the daemon is up before anyone logs in.

## Agents

The daemon tracks coding agents (Claude Code, Codex, ...) running in panes, so every client
shows the same thing. Any other program can say that its pane needs the user too, with a
terminal notification or `clothod report`
([Notifications from any program](#notifications-from-any-program),
[Reporting from your own scripts](#reporting-from-your-own-scripts)): it shows as an agent like
the others. A pane object has an `agent` field. It is `null` when no agent is known, and
otherwise:

```json
{"kind": "claude", "state": "waiting", "source": "hook", "message": "Claude needs your permission to use Bash",
 "since": 1761512345.123, "attention": true, "needs_user": true, "settling": false, "muted": false,
 "session": "3f1c..."}
```

| field | |
|---|---|
| `kind` | which agent it is: `"claude"`, `"codex"`, `"antigravity"` (since 0.1.38), `"opencode"`, `"gemini"`, `"copilot"`, `"aider"`, `"amp"`, `"cursor"`, `"other"`, **or any name a reporter gave** (`clothod report --kind deploy`, OSC 7501's `app`): lowercase, 1 to 32 of `a-z 0-9 . _ -`, anything else becomes `"other"`. `"other"` is also a program that only sent a notification. **Clients show a kind they don't know by its name** (as text, with a generic icon), never hide it or fail on it. Before the `agent.kinds` feature (since 0.1.33) only `claude`, `codex` and `other` occur |
| `state` | `"starting"`, `"running"`, `"waiting"` (needs the user: a permission prompt, a question, idle after being asked something), `"done"` (the turn finished), `"error"`. Clients treat unknown values as unknown. **`starting` is short-lived for an agent's own session start** (since 0.1.41): see [A session that starts and is asked nothing](#a-session-that-starts-and-is-asked-nothing) |
| `source` | `"hook"` (the agent reports through `clothod report`), `"detected"` (inferred from the pane's processes and output) or `"osc"` (a program in the pane sent a terminal notification or status sequence: OSC 9, 99, 777 or 7501; since 0.1.33, feature `agent.osc`, see [Notifications from any program](#notifications-from-any-program)). Since 0.1.22 a hook-reported agent, with its session, state and turn, is kept across serve restarts and upgrades while its process lives, without new events; before, it reappeared only with its next hook report. Its `requests` are not kept: their hooks were connected to the previous process |
| `idle` | `true` when the agent is idle: its program runs, has nothing going on and has nothing to tell (an OSC 7501 `idle`, or a `done` read as one; see [OSC 7501](#osc-7501); since 0.1.41 also a hook-reported agent whose session started and was asked nothing, see [A session that starts and is asked nothing](#a-session-that-starts-and-is-asked-nothing); since 0.1.42 also a Claude Code whose turn was interrupted, by the user or another session, through its `Interrupt` hook: see the Claude Code hook mapping under [Hooks RPC](#hooks-rpc)). `state` is `"done"` and `attention` is false then. **Left out when false.** Clients draw such an agent as idle: never as "is done", no Resolve, no badge. Without the key (and on older daemons) a `done` is a finished turn, as before. Since 0.1.39 |
| `plain_text` | `true` when `message` and `summary` are the pane's output and are drawn as typed: no Markdown, no links, whatever `source` and `kind` are (every `osc` agent's text, and text a hook-reported or detected agent took from the pane's output: the wait of a hook-reported Antigravity that came from OSC 7501, a detected agent's notification). **Left out when false.** Clients draw the text plain when `plain_text == true || source == "osc"`; the second half is for daemons before 0.1.39, which have no key. Since 0.1.39 |
| `message` | what the agent says, or `null`. For `waiting`, the prompt it shows ("Claude needs your permission to use Bash"); for `done`, the start of the reply its turn ended with (Claude Code's `last_assistant_message`, Codex's `last-assistant-message`: whitespace collapsed to one line, at most 300 chars); for `error`, the error |
| `prompt` | the first line of the prompt the user typed for the current turn (at most 120 chars), or `null`: no prompt yet, or a turn the user didn't type (started by another agent's message or a finished background task; the wrapper text is never shown) |
| `tool`, `tool_input` | the last tool the agent used in this turn (`"Bash"`) and its key input (`"npm test"`, at most 160 chars: Bash's command; for `Edit` `<path> +N -M` when both `old_string` and `new_string` are given; for `Write` `<path> (N lines)`; for `MultiEdit` `<path> (N edits)`; for `AskUserQuestion` the question text; for `ExitPlanMode` the plan summary/title; the file of Read, the pattern of Glob/Grep, the URL, the query, a task's description, else the first text field), or `null`. While `waiting` with queued `requests`, reflects the oldest queued request (`requests[0]`, FIFO). Cleared by a new turn and by a wait that isn't a permission prompt |
| `choices` | optional array of up to 6 short option labels (at most 80 chars each) extracted from `AskUserQuestion` (omitted when empty). Also carried on the corresponding entry in `requests` and in encrypted push records (`choices`). Kept populated alongside `questions` for backwards compatibility. **Never present on an Antigravity agent** (`choices` in a report of kind `antigravity` are dropped): clients answer a choice by typing its label and Enter, and in Antigravity's picker Enter takes the highlighted option, whichever label was typed. Feature flag: `agent.rich` |
| `questions` | optional array of up to 4 structured questions extracted from `AskUserQuestion` (omitted when empty): `[{"question": string (<=300 chars), "header"?: string (<=48 chars), "multi_select": bool, "options": [{"label": string (<=120 chars), "description"?: string (<=200 chars)}] (<=6)}]`. Also carried on the corresponding entry in `requests` and compactly in encrypted push records (`qs`). Since 0.1.40 (feature `agent.answer`) also what a hook-reported Antigravity asks with its `ask_question` tool, from its `PreToolUse` hook: same shape and caps, labels as Antigravity gives them (the recommended option first, with its `(Recommended) ` prefix). There they are on the agent only (Antigravity has no `requests`), from the hook on, so possibly a moment before the agent is `waiting`; see `question`. Feature flag: `agent.questions` |
| `question` | optional object `{"id": string, "answer": [string], "options": number, "count": number, "step"?: {"index": number, "multi": bool, "options": number, "answer": [string]}}`, on a hook-reported Antigravity only: the `ask_question` call that `questions` belong to. **Present only while its picker is believed to be up and no answer was sent for it**: the agent is `waiting` on its own OSC 7501 `blocked`, and `agent.answer` has not sent keys for this `id`. Left out otherwise (before the `blocked`, after an answer, and when the hook could not name the call or its listed options would not line up with the picker's lines). `id` is what `agent.answer` takes as `question` (1 to 64 of `A-Z a-z 0-9 _ -`). `answer` lists the ways `agent.answer` can answer it, from `"option"`, `"text"` (Write-in; it can still be refused with `unsupported` when the application has bracketed paste off) and `"skip"`; **`[]` means view-only** (multi-select, or more than one question): show it and send the user to the terminal. `options` is how many options the first question has in the picker, **uncut**: more than `questions[0].options` holds when that list was capped at 6. Since 0.1.40. Feature flag: `agent.answer`. **Since 0.1.41 (feature `agent.answer.steps`)**: `count` is how many questions the call has, uncut (more than `questions` holds when that list was capped at 4). `step` is the question the picker shows now, read from the page marker on the pane's screen: `index` (from 1; the question is `questions[index - 1]` when `index` is at most 4), `multi` (it is multi-select), `options` (how many options that question has in the picker, uncut) and `answer`, the ways `agent.answer` can answer **that step**, from `"option"` (single-select), `"options"` (multi-select), `"text"` and `"skip"`. **No `step`, or a `step` with `answer: []`, means view-only right now.** A call with one question always has a `step` (index 1); a call with several has one only while the screen proves which question is up. `step` changes while `id` stays: each change arrives as an `agent` event whose `from` equals the state. A call with several questions keeps its `question` for the whole wait, through the answers sent for it (only a one-question call's `question` leaves once its answer was sent, as in 0.1.40). `answer` and `options` are unchanged by all this and still speak of a call with one single-select question only: `answer` stays `[]` for a call with several questions and for multi-select, whatever `step` offers, because the apps released before 0.1.41 read only that key and draw the first question's buttons whenever it is non-empty. A client that knows `agent.answer.steps` reads `step` and ignores `answer` |
| `requests` | permission requests the agent is waiting on, strictly **FIFO** (oldest first): `[{"id", "tool", "summary", "req_kind", "choices"?, "questions"?}]` (`"Bash"`, `"npm test"` or `null`). `req_kind` is `"question"` (`AskUserQuestion`), `"plan"` (`ExitPlanMode` / `EnterPlanMode`), or `"permission"` (all other tools). A client can answer one with `agent.decide` (Allow/Deny, or `answers` for `AskUserQuestion`). Answering the head request while another remains queued promotes the next request, stamps a fresh `attention_id`, and re-triggers push/attention. Empty when none. While `requests` is non-empty, redundant `"Claude needs your permission..."` boilerplate from `Notification` hooks is suppressed from `message`, `summary`, and push alerts. See [Permission requests](#permission-requests). Feature flags: `agent.decide`, `agent.questions` |
| `turn_started` | unix seconds (float) when the current turn started (its prompt, or work resuming after the turn ended), or `null`. For `done` and `error`, `since - turn_started` is how long the turn took |
| `since` | when `state` last changed, in **unix seconds as a float** |
| `attention` | the agent needs the user, or has finished and the user should know. **Raised** only by exact signals: a hook-reported transition into `waiting` or `error`, at once; a hook-reported `done`, after the settle window (about 30 s; see `settling`), and not at all if the agent works again first or if the turn classifies as `passive` (`< min_turn_secs` with 0 git changes delta and `needs_user: false`, `action_only`, `muted`, or `snoozed`); a terminal bell (BEL) from a detected agent; or an OSC notification (9, 99, 777) or an OSC 7501 `blocked` or `error` from a pane whose agent is not hook-reported, at once and rate-limited (an OSC 7501 `done` settles like a hook's; see [Notifications from any program](#notifications-from-any-program)). A hook report that takes over from detection in the same state counts as a transition (detection guessed `waiting` and then the hook reports `waiting`; a `done` taken over this way settles like any other). **Every rise arrives as an `agent` event.** A rise in the same state (a takeover, or the end of the settle window, when `state` has been `done` all along) is an `agent` event whose `from` equals the state. Before 0.1.31 (no `alerts` feature) a hook `done` raised it at once. **Cleared** only when the agent works again (a transition into `running` or `starting` reported by a hook, or shown by Claude Code's title spinner), by `agent.ack` (the user resolved it), by `agent.mute`, by an OSC 7501 `idle` that follows the program's own `blocked` (since 0.1.39: the user answered at the program, so the wait is over; it comes with `agent.resolved`), by Claude Code's `Interrupt` while the agent is `waiting` with `source` other than `system` (since 0.1.42: the user denied the prompt or stopped the turn in the terminal; the same way, with `agent.resolved`), or when the agent goes away. **Presence, viewing, focusing, or typing never clears `attention`** (hard guardrail): opening or focusing a pane drops held remote pushes without clearing `attention`. That `idle` is the program's own report that its wait ended, not the typing, and it ends only that wait: neither it nor typing ever clears a raised `done` or `error`. Detection's guesses from output alone (busy read as `running`, quiet as `waiting`) neither raise nor clear it, since an app's redraw after a resize would read as work. Owned by the daemon: acknowledging on one device clears it everywhere. **Clients should notify and badge on `attention` becoming true, not on state transitions**, unless `quiet` is true. Pushes (`push`) follow the same rises, except quiet ones |
| `tier` | canonical 3-tier classification (feature `alerts.v2`): `"action"` (permission ask, `AskUserQuestion`, `waiting`/blocking question, `error`, or `done` with `needs_user: true`), `"review"` (`done` with `needs_user: false` passing the significance gate: turn duration `>= min_turn_secs`, or git `changes.token` delta `> 0`, or pane/workspace/machine in `notify_done` or `watch_once` mode), or `"passive"` (trivial `< min_turn_secs` `done` with 0 git delta and `needs_user: false`, `running`/`starting`, `settling`, `muted`, `snoozed`, `silent`, or `action_only` panes on plain `done` — skips Haiku rewrite and skips push/banner). See [3-tier alerts and policy](#3-tier-alerts-and-policy) |
| `attention_id` | monotonic unsigned integer stamped on each `attention` rise (and when a queued FIFO permission request becomes head after `agent.decide`); `null` when `attention` is false. Referenced by `agent.resolved` events. Persisted across daemon restarts. Feature flag: `alerts.v2` |
| `needs_user` | whether the user has to do something (`true`) or the agent only finished (`false`); `null` when not known: while the agent works, and possibly while a finished turn is still `settling`. Always `true` for `waiting` and `error`. For `done` it is decided from how the reply ends: a question to the user or a blocked turn is `true`, a plain finished turn `false`. The small model that writes `summary` decides it in the same call; until it answers, and when it can't, a text heuristic does. **Never `null` while `attention` is true on a hook-reported agent.** It may change together with `summary` while `summary_pending` is true (a `pane` event brings both) and is final after. Clients word the notification by it ("Needs you" or "Done") and play no sound for `false`; see [Fewer, clearer alerts](#fewer-clearer-alerts). Absent (older daemons) means not known: word the notification by `state`, with its sound, as before. Feature flag: `alerts` |
| `settling` | a hook reported `done` and the settle window is running: `attention` has not risen for this turn yet. It turns false when the window ends (and `attention` rises, unless the agent is muted or the turn classifies as `passive`), when the agent works again or goes away, or on `agent.ack`. Clients show the agent as `done` meanwhile, without a badge or notification. Absent (older daemons) means false. Feature flag: `alerts` |
| `quiet` | the last rise of `attention` was quiet: a Tier-2 `review` turn ended (`done` with `needs_user: false`) while the user was actively viewing the pane (`client.presence` `focused` containing the pane, or legacy pane input within 60 s). For a rise after the settle window, that is decided when the window ends, and it is quiet if the user was at the pane when `done` was reported **or** is at the rise. The user sees that turn end, so `attention` is raised (show it in the pane) but the daemon sends no push, and **clients must not post a notification for it** either. Kept until the next rise (through `agent.ack`). Always false for Tier-1 `action` (`waiting`, `error`, or `done` with `needs_user: true`): on a focused Mac pane those alert locally and hold remote iOS push for 20 s before escalating. Absent (older daemons) means false |
| `muted` | the user muted this agent (`agent.mute`). While muted, nothing raises its `attention` (hook `waiting`/`done`/`error`, BEL, the end of a settle window), so it never notifies or pushes; its `state` still updates as usual. Muting clears `attention`. It lasts for this agent: through restarts and upgrades of the daemon while the agent's process lives, and until `agent.mute` with `muted: false`. It is gone when the agent goes away (session end, exit), and a new agent in the pane starts unmuted. Owned by the daemon, like `attention`: muting on one device mutes it everywhere. Absent (older daemons) means false. Feature flag: `agent.mute` |
| `session` | the agent's own session id, if it reports one |
| `summary` | what a notification about this agent should say: `message` as one or two plain sentences (at most 200 chars, no Markdown, one line), or `null` when there is no `message`. A small model's rewrite once it's ready, before that (and when there is none) `message` cleaned of Markdown — **except** for untrusted pane output (`source: "osc"` or `message_from_output`), where `summary` is the trimmed message verbatim without Markdown parsing (docs/security.md). **Clients show `summary` in notifications and the Agents list, and fall back to `message` when it is absent** (older daemons). See [Notification text](#notification-text). Feature flag: `summary` |
| `summary_pending` | a rewrite of this rise's text is under way, so `summary` may still change (a `pane` event brings it). Absent (older daemons) means false |

Changes reach clients in two ways. Every change to the field comes as a `pane` event, because
the pane object changed. State transitions (including an agent appearing or going away) also
come as an `agent` event, `{"pane", "agent", "from"}`, with the full new object (or `null`) and
the previous state (or `null`), so clients can notify without diffing. A rise of `attention` with
no change of state (the end of the settle window, a hook taking over from detection) is an `agent`
event too, with `from` equal to the state.

**Clearing:** the field goes back to `null` when the agent reports that its session ended, when
the agent's process exits (it's watched by pid), or when the pane closes.

**Pane-bound agents** (since 0.1.33, feature `agent.osc` or `agent.kinds`) are the exception to "watched by
pid". A notification usually comes from a program that is about to exit: a build script prints
"Build finished" and ends, and the alert must outlive it. So these agents belong to the pane,
not to a process:

- Which ones: every agent with `source: "osc"`, and an agent reported with `clothod report`
  (`agent.report`) under a kind that is not one of the known agents' (`other`, or a name of
  its own), by something that is not a known agent: none is the pane's foreground process
  group or an ancestor of the reporter (so: a script, or a job typed at the shell). A report
  that names a known kind (`claude`, `codex`, the other kinds above) is that agent's, through
  its hooks, and is watched by pid as before; so is one that continues a live agent's reports.
- `waiting`, `done` and `error` stay when the program that reported them exits.
- `running` and `starting` end with the program that reported them: nothing is working any
  more. So do an OSC 7501 `blocked` and `idle`, a `waiting`, `done` or `error` the user has
  acknowledged while its program still ran (below), and a pane's `progress`.
- **Who it ends with** (the owner). One rule, for every one of those:
  1. **The owner is a process group, not a process.** It is alive while any process in it is
     there and has not exited. A process that has exited but was not collected by its parent
     yet (a zombie) has exited. A stopped job (Ctrl-Z) is alive: its status and its progress
     stay until it is continued and ends, or is killed. The group's first process may exit
     before the rest (`true | worker`, a wrapper that starts a child and exits): that ends
     nothing while another process of the group runs.
  2. **An interactive shell is never an owner, and never a job.** It sits at its prompt for as
     long as the user stays in it, so nothing it owned would ever end. A process is an
     interactive shell when all three hold:
     - its executable, or its `argv[0]`, is a known shell (`sh`, `bash`, `zsh`, `fish`,
       `dash`, `ksh`, `mksh`, `tcsh`, `csh`, `nu`, `elvish`, `xonsh`; a leading `-` is a login
       shell);
     - its argv has no script operand and no `-c` (or `--command`). Login and interactive
       flags and other options are fine (`bash --norc`, `zsh -il`, `bash --rcfile FILE`);
     - it was started as that: it has called exec. A subshell (`( … )`, a function or a `{ … }`
       in a pipeline or in the background) is a forked copy of its shell with the same argv:
       it is a job, not an interactive shell.

     This holds at any depth: the pane's own shell, a `bash` typed in it (`nix-shell`, a
     virtualenv shell), a shell typed in that. The **foreground job** below is the terminal's
     foreground process group, unless an interactive shell leads it: then that shell is at
     its prompt and there is no foreground job. A shell running a script or `-c` is a program
     like any other.
  3. **Which group**, decided when the report arrives:
     - for `clothod report`: the foreground job when the reporter is part of it (in that
       group, or started by its first process), else the reporter's own process group (a
       script in the background, `deploy.sh &`, also under `nohup` or after `disown`, also
       started from a shell typed in the pane's shell: its status ends with it, whatever runs
       in the foreground);
     - for an OSC sequence, and for an `agent.report` without a `pid`: the foreground job when
       it arrived. Output does not say who wrote it. With no foreground job, a report that
       updates the pane's status (or its progress) keeps the owner that already has; a new
       one has no owner;
     - a reporter whose process group is the pane's own (the group of the pane's first
       process), or is led by an interactive shell, leaves the status without an owner: a
       command substitution (`echo $(clothod report …)`), a prompt hook, a shell script that
       is the pane's command.
  4. **Without an owner**, the daemon looks once a second:
     - there is a foreground job: it becomes the owner (a shell that reports `working` before
       it starts a command has that command as its program);
     - else, when the pane's first process is in the foreground and is not an interactive
       shell (a program, or a shell running a script or `-c`), the pane runs its program
       directly and that program reported: the status lasts with it, until the pane closes.
       What the program does meanwhile is not asked: a script may wait in `read` for hours;
     - else an interactive shell is at its prompt, and the status lasts only while something
       that could have reported it still runs: when the reporter ran in a shell's own group,
       another process in the group of the shell now at its prompt (the rest of the command
       substitution); when nothing says who reported (output with no foreground job), any
       process of the pane's session other than that shell and the processes waiting for it
       (its parents, up to the pane's first process), so a background job that prints
       `working` or a progress keeps it while it runs. At the second look in a row that
       finds none it is removed: 1 to 2 s after the report, or after the last such process
       exited.
  - When a process cannot be read, it is taken for a program, not for an interactive shell:
    its argv on macOS when it runs as another user, and anything once it has exited. That
    fails toward keeping: such a status may last as long as that process stays in the
    foreground, and is not removed while it runs.
  - What follows from it: a status or progress is not removed while its program runs, and is
    gone at most about 2 s after the last process that owned it exited (the daemon looks
    once a second; twice for one without an owner). The limits below are where "its program"
    cannot be told.
  - **Limits.** Cases the rule cannot tell apart, and what happens in each:
    - Output carries no sender. A background job that prints while another job is in the
      foreground is taken for that job: its status ends with the foreground job, and comes
      back with its next report.
    - A status printed with no foreground job, in a shell that has other processes in its
      session (an unrelated background job, a prompt helper), lasts until they exit, or
      until the next foreground job takes it and ends.
    - A shell under a program that stays in front of it is not seen as a shell at its
      prompt, because that program is the foreground job: a shell on a terminal of its own
      (`ssh`, `tmux`, `script`, `poetry shell`, a `sudo -s` that gives it one), or a shell
      without job control that stays in that program's process group. A status reported at
      that inner prompt lasts as long as that program runs.
    - At an interactive prompt, what the shell does itself is not a job: after
      `printf '…working…'; read x`, or in a function that only uses builtins, the status is
      removed 1 to 2 s after the report although the line still runs. (Run it as a script or
      in a subshell, or use `clothod report` from a job.) The same holds for a shell that
      reads its script from its input (`sh < build.sh`): its argv is an interactive shell's.
    - A `clothod report` typed at an interactive prompt, or run by a script sourced into it
      (`. ./build.sh`), is a foreground job of its own, and that job is the reporter. What
      ends with its owner ends with the reporter: a `running` status goes within about a
      second. Report from a job or a script that goes on running (`./build.sh`).
    - A shell with an option whose value this rule does not know (the value reads as a script
      operand), or whose argv cannot be read (on macOS, a shell running as another user:
      `su`, `sudo -s`), counts as a program: a status at its prompt lasts while it is in the
      foreground, or until the pane closes when it is the pane's first process.
    - A shell started with an option this rule misreads is taken for the wrong one of the
      two, with that one's lifetime. `bash -C script`: `-C` is read as taking a value (it
      does in fish), so the script reads as that value and the shell as one at its prompt,
      and a status from that script can be removed after 1 to 2 s although the script
      runs. `elvish -norc`: a single-dash word with a `c` in it reads as `-c`, so the shell
      counts as a program, and a status at its prompt lasts while it is in the foreground.
    - In a pane that runs its program directly, a status with no owner lasts until the pane
      closes, the program reports again or clears it: also when a short helper reported it
      and the program has long moved on to something else.
  - A process that left the pane's session (`setsid`) is not the pane's: its `clothod report`
    is refused (`wrong_pane`), and what it prints has no owner (step 4).
- They go away through **`agent.ack`** on a `waiting`, `done` or `error` one:
  - When the program that reported it is gone, or not known (no owner, unless the pane runs
    its program directly: step 4), the agent is removed: the pane's `agent` is `null` after
    it, and an `agent` event with `agent: null` says so. With the user's answer nothing is
    left to show.
  - When that program still runs (its owner is alive, or it is the pane's own program in a
    pane that runs it directly), the agent **stays** as it is with `attention` false (and
    `settling` false): the ack's `pane` event carries it, as for any other agent, and no
    `agent` event with `null` follows it. It is removed when that program exits (an `agent`
    event with `agent: null`, within about a second).
    Until then it is over as a status: the next report in that pane, the same alert again
    included, replaces it like a first report (an `agent` event with `agent: null`, then the
    new agent's, whose `from` is `null`; `attention` rises again by the usual rules).
  - A muted one always stays, with its mute, so that the next notification from that pane
    stays quiet too.
- Also through `clothod report clear` or OSC 7501 `clear`; when another agent replaces them (a
  hook report, a known agent appearing in the pane's foreground); or when the pane closes.
- They are saved and come back after a daemon restart or upgrade as they were, owner included:
  what ends with its owner is checked against it again from then on.
- Clients need nothing special: acknowledge as for any agent, and show what the events after
  it carry. That is `null` when the reporting program is gone (the usual case: a script that
  printed and exited), and the same agent with `attention` false while it still runs; a
  client must not assume `null`, or remove the row itself. There is no flag for it on the
  agent object.

### A session that starts and is asked nothing

Since 0.1.41. **The rule: a hook-reported agent whose `starting` is its own hook's session
start comes to rest (`done` with `idle: true`) when no other report has followed it for about
5 s, unless its attention is up, a permission request is open, or (Claude Code) the pane's
title shows its spinner.** The hooks say when a session starts, when a prompt or a tool does,
and when a turn ends, but none says "at the prompt, with nothing asked": a local slash command
(`/mcp`, `/config`) fires no hook, and nor does sitting there. Before 0.1.41 such an agent
read `starting` until it exited, which clients draw as working.

- **What starts a session**, and so may rest: Claude Code's `SessionStart` (`startup`,
  `resume`, `clear`; `compact` is not a start and reports nothing), Antigravity's
  `SessionStart`, Copilot CLI's `sessionStart`, and the retired Gemini hook's
  `SessionStart`. `clothod report` sends these with `session_start: true` (see
  `agent.report`), in the hooks' forms only (`--claude-hook`, `--antigravity-hook`,
  `--gemini-hook`, a bare `starting`). The daemon believes it only for the kinds `claude`,
  `copilot`, `antigravity` and `gemini`.
- **What never rests here:** `clothod report --state starting` (the form for people and
  scripts, whatever `--kind` it names), an `agent.report` without `session_start`, a
  `starting` under a kind that is not a known agent's (it ends with its program, as
  [Reporting from your own scripts](#reporting-from-your-own-scripts) says), a detected
  agent, and an agent in any other state.
- **At rest it is the idle shape:** `state: "done"`, `idle: true`, `attention` false,
  `settling` false, `needs_user` false, `tier` `"passive"`, `message` null, the same
  `session`. It arrives as an `agent` event with `from: "starting"`. Nothing rises, nothing
  is pushed (no push decision at all), no text is rewritten and no turn is recorded.
- **The next report starts a turn as from any `done`:** a prompt or a tool makes it
  `running`, with no `idle` left on it, and that turn ends, settles and rises as ever.
  `/clear` (`SessionEnd`, then `SessionStart` with `clear`) clears the agent and starts
  another, which rests in its turn.
- **A prompt within the time** (`claude "fix it"`, a resumed session with a turn queued) is
  an ordinary turn: it never rests.
- **Across a restart or upgrade** the mark is stored with the agent, and a `starting` that
  nothing followed gets the whole time again from the restart. A `starting` stored by 0.1.40
  (no mark) of one of the four kinds is taken for a session start.
- **Claude Code's title.** While its title shows the spinner (`⠋`..., Claude at work, whatever
  the hooks did not say), it does not rest; it does once the title stops spinning.

### Notifications from any program

Feature `agent.osc`, since 0.1.33. Terminals have long had escape sequences with which a program says "tell
the user": a finished build, a prompt that waits. The daemon reads four of them from every
pane's output, and the pane shows as an agent that needs the user. Nothing is installed, and the
program doesn't have to know Clotho. Each ends with BEL or ST, like any OSC.

**What is read.**

| sequence | read as |
|---|---|
| `OSC 9 ; <text>` | a notification with that text (iTerm2's form). The text may hold `;` |
| `OSC 9 ; 4 ; <st> [; <percent>]` | progress (ConEmu's form): `st` 1 running, 2 error, 3 indeterminate, 4 paused, each with the percent when given (0 to 100, more reads as 100; never for 3); `st` 0 clears it. It sets the pane's `progress` (see the pane fields under [Model](#model)), not an agent |
| `OSC 777 ; notify ; <title> ; <body>` | a notification (rxvt-unicode's form). The body may hold `;` |
| `OSC 99 ; <metadata> ; <payload>` | a notification (kitty's form), see below |
| `OSC 7501 ; <fields>` | a status report (the Program Status Protocol), see [OSC 7501](#osc-7501) |

The exact rules:

- **All four:** the sequence must end with BEL or ST and be at most 4,096 bytes (number and
  text together). A longer one is ignored whole, not cut.
- **`OSC 9`:** when the first field is one or two digits making a number from 1 to 12, it is a
  ConEmu command: `4` is progress, and the others (`9;1;…` sleep, `9;2;…` message box, `9;9;…`
  cwd and the rest) are ignored, and so is a text that is only such a number. Everything
  else is a notification, `;` included: "3 tests failed" and "2024 is over" are text.
- **Progress:** an `st` that isn't 0 to 4 is ignored. A percent that isn't a number is no
  percent.
- **`OSC 777`:** only `notify`. The title is the text up to the next `;`, the body all the
  rest.
- **`OSC 99`:** the metadata is `key=value` pairs joined with `:`. Four keys are read:
  - `p`, the payload's type: `title` (also when `p` is missing) and `body` are text. `icon`
    and `buttons` carry nothing that is shown. `close` forgets the unfinished notification of
    that `i`. `?`, `alive` and any other type are ignored.
  - `e=1`: the payload is base64 (RFC 4648, padded or not) and is decoded. A payload that
    doesn't decode discards the whole notification it belongs to. An `e` other than `0` or `1`
    makes the sequence ignored.
  - `d=0`: more pieces follow under the same `i`. Title pieces are joined, and body pieces;
    the notification is read when a piece without `d=0` arrives.
  - `i`, the identifier (at most 64 of letters, digits and `_-+.`).
  - Unfinished notifications are held per pane: at most 8 identifiers and 4,096 bytes
    together. Past either, the oldest are dropped. A terminal reset drops them all.
  - Every other key (`a`, `o`, `u`, `c`, `w`, `f`, `t`, `g`, `n`, `s`) has no effect: no
    action on click, no "only when unfocused", no urgency, no sound, no icon. The daemon's own
    rules decide whether and how the user is told.
  - **Nothing is ever written back**: not the answer to the `p=?` query, and no activation or
    close report (`a=report`, `c=1`).
- A notification whose title and body are both empty after cleaning is ignored.
- Any of them in **replayed** output: what the daemon reads again after a restart or an upgrade
  (the holder's buffer) never notifies a second time, like OSC 52 copies.

**The text.** A title is cleaned and cut at 100 characters and a body at 300: control
characters removed (C0, DEL, C1) as for a pane title, invalid UTF-8 replaced, spaces trimmed.
The message is `<title>: <body>` when both are there, else the one that is, and is at most 300
characters in all. It is plain text: no Markdown, no markup, no links, whatever it looks like.
`summary` is that same cleaned message. **No model rewrites text with source `osc`**, and
`summary_pending` is never true for it: the text is any program's output and is not sent to
Claude.

**What happens**, by what the pane's agent is when the notification arrives:

| the pane's agent | a notification (9, 99, 777) | OSC 7501 state |
|---|---|---|
| none | a new agent: `kind: "other"`, `source: "osc"`, `state: "waiting"`, `needs_user: true`, the message; `attention` rises at once | a new `osc` agent in that state, `kind` from `app` |
| `source: "osc"` | its state becomes `waiting` with the new message; `attention` rises if it was down. **Ignored whole** for an agent that reports through OSC 7501 as a kind clothod answers (below), while the program that reported runs | applied |
| `source: "detected"` | as a BEL, with words: `state: "waiting"`, the message, `attention` raised, no longer a guess. `kind` and `source` stay | only `blocked` is taken, like a notification (its `msg`, or the wording for its `kind`); every other state is ignored, and detection goes on guessing. **A kind clothod answers** (since 0.1.38): a report whose `app` is the agent's own kind is applied whole, and the agent becomes `source: "osc"` with that kind |
| `source: "hook"` | **ignored whole**: no state, no message, no event, no push | **ignored whole**. **A kind clothod answers** (since 0.1.38): from a report whose `app` is the agent's own kind, `blocked` is taken, and so is the `working` or (since 0.1.39) the `idle` that ends it; every other report is ignored. `source` stays `"hook"` |

**A kind clothod answers** is one whose `OSC 7501 ; ?` query the daemon answers (see
[OSC 7501](#osc-7501), "The query"): today only `antigravity`. Such an agent has been told
that the terminal speaks the protocol, so its 7501 reports are its own exact status, not a
stray sequence, and they are read as that:

- **Detected.** Antigravity found by its process name starts as a guess. Its first 7501 report
  that names itself (`app=antigravity`) turns it into an `osc` agent of kind `antigravity`,
  and from then on every state it reports is applied. A report with another `app`, or none,
  gets the row's first rule.
- **Hook-reported.** Antigravity's hooks have no event for "waiting for the user's
  permission", and 7501 has: so a `blocked` that names itself (`app=antigravity`) raises
  `waiting` on the hook-reported agent, within the rate limits below, and the `working` that
  follows that `blocked` puts it back to `running` and clears `attention`. Since 0.1.39 the
  `idle` that follows that `blocked` ends the wait too (the user answered and no turn
  started, as with a trust or sign-in prompt): `attention` clears with `agent.resolved` and
  the agent is idle (`state: "done"`, `idle: true`). The turn it waited in is over: `prompt`,
  `tool` and `tool_input` are null, and an open turn is closed as a `done` of tier `passive`
  (an `agent.turn` event, with no summary, reply or `diff_delta`). A later `blocked` is a wait again: it
  rises as any other, with a new `attention_id`, and `idle` is gone. The wait's
  `message` is the report's text, which is the pane's output: plain text
  (`plain_text: true`), never sent to a model, as for any `osc` text. Since 0.1.40 the
  `working` or `idle` that ends the wait also removes `questions` and `question` (what it
  asked was answered or skipped). OSC 7501 itself brings nothing more than before: its
  `blocked` for a question carries the first question's text and no options, so without the
  hooks an Antigravity agent has no `questions`. Everything else (`done`,
  `error`, `clear`, a `working` or `idle` at any other time) comes from the hooks alone, which
  have the prompt, the tool and the full reply.
- **Its notifications are ignored.** Whatever OSC 9, 99 or 777 such an agent prints for the
  same moment is dropped, as for a hooked agent: the 7501 report has the state and the text.
  That holds only while the program that reported runs (since 0.1.39). Once it has exited,
  a notification in the pane comes from another program: whatever the exited one left (a
  `done` or `error`, acknowledged or not) is removed, and the notification makes a new agent
  of `kind: "other"`, as in a pane with none.

`progress` (OSC 9;4, OSC 7501 `progress`) is not in this table: it is taken in every pane and
sets the pane's `progress`, never an agent (see the pane fields under
[Model](#model)).

The rule in the last row is "the hook wins". An agent that reports through hooks says exactly
what it does, and Claude Code and others also print a notification sequence for the same
moment: taking both would alert twice, with worse text. (The `blocked` taken from a
hook-reported Antigravity is the one narrow exception: there the hooks say nothing for that
moment.) Two more cases follow from it:

- **A hook report takes over an `osc` agent.** The agent becomes the hook's (`source: "hook"`,
  its `kind`, its `session`). When `attention` is already up and the hook reports the same
  state, it stays up as it is: no second rise, no `agent` event, no second push (a `pane` event
  brings the new fields). Otherwise the usual rules for that report apply.
- **A known agent appears in the pane's foreground** (detection finds `claude`, `codex`, …)
  while the pane has a pane-bound agent (an `osc` agent, or a script's report: see Clearing
  above): the detected agent replaces it and keeps its `attention`, `needs_user` and
  `message`, so an alert the user has not seen is not lost when the agent's own name shows
  up, and a script's report left in a pane does not hide the agent started there next. An
  `osc` agent that already names itself as that kind (OSC 7501 `app`) stays: its own reports
  are exact, where detection would only guess.

A rise from here is a rise like any other: an `agent` event, the mute, `quiet`, the hold while
the user is at the Mac, the per-pane push interval and the decision log
([Fewer, clearer alerts](#fewer-clearer-alerts)) all apply. The push carries `k` (the kind),
`s` and the cleaned text as both `msg` and `sm`.

**How long it stays.** An `osc` agent is pane-bound (see Clearing above): the alert stays after
the program exits, and `agent.ack` removes it (while the program still runs, the agent stays
listed without `attention` until it exits).

**Rate limits**, per pane, for these sequences only (hook reports are not limited). A program
in a loop, or `cat` of a file full of them, must not flood the phone or the event stream:

- **Rises:** a bucket of 3, refilled with one every 20 s. A notification (9, 99, 777) that
  would raise `attention` with the bucket empty is dropped whole. An OSC 7501 state whose
  rise the bucket refuses is **held, not dropped** (since 0.1.38): the daemon keeps the latest
  such report of the pane and applies it when the bucket refills, so a program's last word
  (a second `done`, a `blocked`) is shown and told in the end. A later report replaces the
  held one, and a held `working`, `blocked` or `idle` whose program has exited by then is
  dropped (see [OSC 7501](#osc-7501)). Before 0.1.38 it was dropped whole like a notification.
- **The same text again** while `attention` is up: nothing at all.
- **Other text** while `attention` is up: the message changes, as a `pane` event only (no
  `agent` event, no notification, no new push; a push for this rise that has not gone out yet
  goes with the latest text), at most 3 in 30 s. More are dropped.
- **OSC 7501 state changes that raise nothing** (`working`, `idle`, back and forth): at most
  10 in 10 s per pane. Past that the daemon keeps only the latest and applies it within a
  second, so the state shown is right in the end and the events are few.
- **`progress`** (the pane's): `pane` events at most one a second per pane; the latest value wins, and a
  clear is always delivered.
- What was dropped is logged as one line per pane and refill period, `osc dropped pane=<id>
  count=<n>`: a count, never the text.
- **Test timing:** `CLOTHOD_TEST_OSC_REFILL_MS` (default 20000) is the refill time of the rise
  bucket, for test suites that raise more than three times in one pane.

#### OSC 7501

The Program Status Protocol (revision 0.4, as published at control-codes.page/proposals/osc-7501): a program says what it does, as `OSC 7501 ;` followed by
`key=value` pairs joined with `:`, for example `OSC 7501 ; state=blocked:kind=permission:app=mytool`.
The keys that are read:

| key | |
|---|---|
| `state` | `idle`, `working`, `done`, `blocked`, `error` or `clear`. Any other value discards the whole report |
| `kind` | why it is blocked: `permission`, `question` or `auth`. Another value is ignored (the report stands) |
| `app` | the program's name. It becomes the agent's `kind`, normalised like any reported kind (lowercase, 1 to 32 of `a-z 0-9 . _ -`, else `other`) |
| `msg` | the message, **base64** of UTF-8; at most 300 characters are kept |
| `title` | a title, base64 of UTF-8; at most 100 characters are kept |
| `progress` | a whole number from 0 to 100. Another value is ignored (the report stands) |

Unknown keys are ignored. The whole report is discarded when `msg` or `title` is not base64 of
valid UTF-8, or when `app`, `msg` or `title` holds a control character. A report without a
`state` is ignored (`progress` alone says nothing), and so is one with an `id`: that is a
sub-task's record, and only the program's own (root) record is kept.

What a report becomes:

| reported | agent `state` | |
|---|---|---|
| `working` | `running` | clears `attention`, like any agent working again |
| `blocked` | `waiting` | `message` is `msg`; without one it is worded from `kind`: `permission`, `question` or `auth` ("Needs your permission", "Has a question for you", "Needs you to sign in"; no message when there is neither). Unlike a notification's alert it ends when the program that reported it exits, as the protocol asks. `attention` rises at once |
| `done` | `done` | settles like a hook's `done` (the settle window, then the rise). `needs_user` comes from the text heuristic on `msg`; no model is asked. A script whose only report is `done` alerts this way: no `working` is needed first. **The one exception is a kind clothod answers** (today only `antigravity`; since 0.1.39), by the report's `app`, or the pane's `osc` agent's kind when the report names none: its `done` is a turn's end **only after a `working` in that agent's life**. Before one it finished nothing (Antigravity prints `done` as it starts) and is read as `idle` |
| `error` | `error` | `message` is `msg`. `attention` rises at once |
| `idle` | `done`, with `idle: true` | `needs_user: false` and **no rise**: the program has nothing going on, which is not news. It ends when the program that reported it exits (there is no alert to acknowledge it away with). Since 0.1.39: after the program's own `blocked` it ends that wait, and `attention` clears with `agent.resolved`; it is **ignored while a `done` or `error` has `attention`** (what the user has not seen stays); and it cancels a `done` that is still `settling`, which then never rises |
| `clear` | – | removes the pane's `osc` agent. It never removes a detected or hook-reported one |
| `progress=<n>` | – | only with `working` or `blocked`: sets the pane's `progress` to `{"state": "running", "percent": <n>}`. A `working` or `blocked` report without it leaves the progress as it is (OSC 9;4 may be setting it); a report of any other state clears it, and so does the reporting program's exit |

- `title` is read and not used: the message is `msg` alone.
- `running` (from `working`), `blocked` and `idle` end with the program that reported them
  (its process group: see "Who it ends with" under Clearing above, also for a report the
  shell itself printed); `done` and `error` stay, like a notification's alert. A `working`,
  `blocked` or `idle` report the rate limit held back belongs to the owner it had when it
  arrived: if that process group has ended by the time the report would be applied, the
  report is dropped (the pane's agent is left as it is then).
- The table under "What happens" applies: for a pane whose agent is hook-reported only
  `progress` is taken (it is the pane's), and for a hook-reported Antigravity also `blocked`
  and the `working` or `idle` that ends it.
- **The query is answered only when the pane's foreground program is Antigravity** (`agy` /
  `antigravity`, kind `antigravity` by the names detection uses; since 0.1.38). A program asks
  `OSC 7501 ; ?` to learn whether the terminal speaks the protocol, and starts reporting when
  it does. Antigravity asks, and reports nothing without an answer, so the daemon writes
  `OSC 7501 ; ?:states=idle,working,done,blocked,error:kinds=permission,question,auth ST` to
  that pane's input. For every other program clothod stays silent, as before 0.1.38 it did
  for all: an answer would make Claude Code and Codex report here as well as through their
  hooks, and what they do after an answer has not been verified. **Clients that answer
  terminal queries themselves must not answer this one**, in any pane: the daemon's answer is
  the only one. Programs that report without asking are read all the same. A daemon started
  with `CLOTHOD_TEST_PSP_ANSWER=1` answers every pane's query; that is for trying it out in
  an ephemeral instance, not something a client can rely on.

### Reporting from your own scripts

Feature `agent.kinds`, since 0.1.33. A script, a deploy, a long test run can put itself in the Agents list and
on the phone, in two ways. Both work in any Clotho pane, on any machine, with nothing installed.

With `clothod report`, when the script should say exactly what it means (the binary is on the
machine wherever a pane is: `<install base>/current/clothod`):

```sh
# Stop and ask: shows as "Needs you", with a sound and a push to the phone.
clothod report --state waiting --message "Deploy needs approval"

# Say it finished, as a plain "Done": shown and pushed without a sound.
clothod report --state done --message "Backup finished" --needs-user no
```

With a terminal notification, when the script can only print (it runs over ssh on a machine
without clothod, in a container, or is a tool that already does this):

```sh
printf '\033]9;Build finished\007'
```

That one always reads as "Needs you" ([Notifications from any program](#notifications-from-any-program)).
A `done` is told about 30 s after it was reported, like an agent's finished turn (the settle
window); `waiting` and `error` at once.

More that `report` takes: `--state running` while it works (shown without an alert) and
`--state error --message …` when it fails; `--kind deploy` to give it a name of its own in the
list (lowercase letters, digits, `.`, `_` and `-`, at most 32); `clothod report --state clear`
to take it away. With `--state` it prints what went wrong and exits non-zero (2 for a mistyped
command, 1 when it isn't in a Clotho pane or reached no daemon), so a script can tell.

**How long it stays.** The status belongs to the pane, not to the script:

- `waiting`, `done` and `error` stay after the script exits, until the user acknowledges the
  alert in an app (then it is gone from the list; acknowledged while the script still runs,
  it stays listed without the alert until the script exits), until `clothod report --state
  clear`, until something else reports in that pane, or until the pane closes. They also
  survive a restart of the daemon.
- `running` and `starting` go away by themselves when the script that reported has ended
  (within about a second), so a script that crashes doesn't stay "running". "The script" is
  its whole process group: a pipeline (`true | deploy.sh`), or a script whose first process
  exits and leaves a child working, counts as running until the last of them exits. That
  holds for a script in the background too (`deploy.sh &`, `nohup deploy.sh &`): its status
  ends with it, not with whatever is in the foreground. A stopped script (Ctrl-Z) is still
  running. Reported from a command substitution (`echo $(clothod report --state running)`),
  where the reporter runs inside the shell itself, it goes 1 to 2 s after the substitution
  has ended. The exact rule: "Who it ends with" under [Agents](#agents), Clearing.
- In a pane where a hooked agent (Claude Code, Codex) is the pane's agent, a printed
  notification is ignored: the agent's own report wins.
- `--kind` with the name of a known agent (`claude`, `codex`, `antigravity`, …) is taken as that
  agent's own hook, not as a script's: such a status ends when the reporting job exits and
  is not removed by an acknowledgement. Use a name of your own.

### Notification text

Since 0.1.29 (feature `summary`). Agents write Markdown and long replies; a lock screen wants one
or two plain sentences. So when an agent's `attention` rises and the rise isn't quiet, the daemon
has a small model rewrite the agent's words, and every client and phone shows the same text
(PLAN.md, "Notification text"). Since 0.1.31 (feature `alerts`) the same call also says whether
the user is needed (`needs_user`), and for a hook-reported `done` it starts when `done` is
reported, so the answer is usually there when the settle window ends
([Fewer, clearer alerts](#fewer-clearer-alerts)).

- **Who writes it:** Claude Haiku, run through the machine's own `claude` login
  (`claude -p --model haiku`), no API key. It gets the agent kind, the state (finished, error,
  a question, or a permission ask), `message`, `prompt`, for a wait the tool and its input, and
  (since 0.1.31) the end of the reply (`agent.report`'s `tail`, its last 600 characters), and
  answers with at most about 160 characters of plain text. A permission ask says plainly
  what the agent wants to do. **Clients still show the exact tool and command** (`tool`/
  `tool_input`, `requests`) next to it, so what Allow approves is never only the model's words.
- **One call, summary and label** (since 0.1.31, feature `alerts`): for a finished turn (`done`)
  the same call also decides `needs_user`. The model is asked to start its answer with a line
  that is exactly `NEEDS_USER` (the reply ends by asking the user something, waits on their
  decision, or says it is blocked) or `DONE`, and to put the notification text on the next line:
  ```
  NEEDS_USER
  Tests pass. Should I push the branch?
  ```
  The daemon reads the first non-empty line, in any case and with `*` or `` ` `` around it
  ignored. If it is one of the two words, that is the label and the rest is the text. If not,
  the whole answer is the text and the label comes from the heuristic. `waiting` and `error`
  ask for no label: they always need the user.
- **The heuristic** decides `needs_user` for `done` until the model answers, and for good when
  it doesn't (the rewrite is off, fails, or gives no label). It looks only at the end of the
  reply: `tail`, else `message` when that is under 300 characters (a longer one was cut, so its
  end isn't known, and the answer is false). It is true when that text, with trailing spaces,
  quote marks and Markdown marks dropped, ends with `?`, or when its last 200 characters hold one
  of these as whole words, in any case: "let me know", "should I", "do you want", "would you
  like", "which option", "please confirm", "waiting for your", "need your", "I need you to",
  "blocked", "can't proceed", "cannot proceed", "unable to proceed". Otherwise false. It leans
  towards false: a wrong "Done" is silent but still shown, a wrong "Needs you" is noise.
- **Where it goes:** the agent's `summary`, and the push record's `sm` (docs/push.md). `message`
  and the record's `msg` stay exactly as the agent said them.
- **Timing:** a push waits up to about 6 s for the rewrite. Without it by then it goes with the
  cleaned original in `sm`, and the rewrite still reaches the model if it finishes (within 30 s):
  `summary` changes in a `pane` event and `summary_pending` turns false. A client notifying on the
  rise can wait for that event while `summary_pending` is true (up to about 6 s, like the push),
  or notify at once with the current `summary`. `needs_user` may change in that same `pane` event,
  from the heuristic's answer to the model's, and is final once `summary_pending` is false. For a
  hook-reported `done` the call starts when `done` is reported, not at the rise, so after the
  settle window both are normally final already.
- **Failures:** no `claude`, not logged in, out of quota, a timeout, an empty answer: `summary`
  stays the cleaned original and `needs_user` the heuristic's. Nothing is ever held back or
  dropped for it. The `notification_rewrite_health` setting says whether it works and why not
  (see [Settings](#settings)).
- **Cost:** at most two rewrites run at once. The same input is rewritten once (cached).
- **Cleaning** (also applied to the model's answer): no `**`, `_`, `` ` `` or `~~` marks, no
  code fences, headings, quote marks or rules, link and image syntax replaced by their text,
  list items as `• item`, whitespace collapsed to single spaces.
- **Safety:** the helper runs in a fresh empty private directory with `--safe-mode
  --setting-sources user` (since 0.1.31), `--tools ""`, `--strict-mcp-config`,
  `--no-session-persistence` (nothing in the user's Claude history) and a clean environment (no
  `CLOTHO_*` pane variables, no API keys or `ANTHROPIC_*` from the daemon's own environment).
  - Why the user settings: a machine's Claude login can live in the `env` block of the user
    settings (`~/.claude/settings.json`), not only in the credentials file or keychain. Before
    0.1.31 the helper ran with `--setting-sources project,local`, which skipped that file, so on
    such a machine every rewrite failed with "Not logged in".
  - Why safe mode: it keeps what the user settings would otherwise bring in turned off. Hooks,
    plugins, MCP servers, skills and CLAUDE.md don't load, so the user's hooks never see the
    helper's traffic; the login works as usual.
  - A Claude Code too old to know `--safe-mode` refuses it ("unknown option"). The daemon then
    runs that rewrite again with the earlier arguments (`--setting-sources project,local`, no
    `--safe-mode`) and uses those until it restarts. Hooks, plugins and MCP servers stay off that
    way too, but a login from the settings' `env` block isn't found: the health then says so.
  - It isn't in any pane, so agent detection never sees it. An ephemeral (test) instance never runs
    the real `claude`, only a program named by `$CLOTHOD_SUMMARIZER` (tests point it at a fake);
    set on a normal instance, that variable replaces `claude` too.
- **Off switch:** the `notification_rewrite` setting (see [Settings](#settings)). Off, `summary`
  is the cleaned original, `needs_user` is the heuristic's, and nothing runs.
- **Never for text from a pane's output** (since 0.1.33): text from a terminal notification or OSC 7501 is
  not sent to the model. That is every agent with `source: "osc"`, and a `detected` agent
  whose `message` is a notification's text (one it took, or one it kept from the `osc` agent
  it replaced), until a guess or a hook report replaces that message. `summary` is the cleaned
  message and `needs_user` comes from the state and the heuristic
  ([Notifications from any program](#notifications-from-any-program)).
- **A reporter's own label** (since 0.1.33, feature `agent.kinds`): an `agent.report` with `needs_user` (`clothod report --needs-user
  yes|no`) fixes the label of a `done`: neither the model's label nor the heuristic replaces
  it. It holds until the next report that has other text and doesn't send `needs_user`; then
  the label is decided as usual. The rewrite of the text still runs for a hook-sourced report.
  It has no effect on `waiting` and `error`, which always need the user.
- **By hand:** `echo '{"state": "done", "message": "...", "tail": "..."}' | clothod summarize`
  prints the cleaned text and the rewrite (or why there is none) as this machine's daemon would
  make them, with the model's label (`needs_user`) and the heuristic's (`needs_user_guess`).

### Fewer, clearer alerts

Since 0.1.31 (feature `alerts`; PLAN.md, "Fewer, clearer alerts"). The daemon decides when an
agent is worth an alert and what kind, so every client and the phone agree. Everything here is
additive: a client that knows nothing of it keeps working and simply gets fewer rises.

The rules:

- **Settle.** A hook-reported `done` (also a hook taking over from detection in `done`) doesn't
  raise `attention` at once when it wasn't raised already. The agent shows `state: "done"`,
  `settling: true`, and a timer runs (30 s).
  - The agent works again in the window (`running` or `starting`): the timer is cancelled and
    `attention` never rises for that turn.
  - `agent.ack` in the window cancels it too. A muted agent never raises.
  - A second `done` report in the window keeps the same timer.
  - Otherwise `attention` rises when the window ends: a `pane` event and an `agent` event whose
    `from` is `"done"`, with `settling` false and `quiet` decided then (see `quiet`).
  - `waiting` and `error` never settle. They raise at once, also during a window.
  - The window survives a daemon restart or upgrade: it is re-armed from the saved `settling` and
    `since`, and raises at once if it is already past. Entering and leaving the window are both
    stored at once, so a daemon that dies right after the agent worked again, or right after the
    rise, comes back without a window: it doesn't raise for a working agent or raise twice.
- **Label.** `needs_user` says whether the user has to act: always for `waiting` and `error`; for
  `done`, when the reply ends by asking the user something or says it is blocked. To judge that
  on a long reply, hooks send its end as `agent.report`'s `tail`: the last 600 characters, on one
  line, of a reply longer than the 300 that `message` keeps. The `clothod report` binary adds it
  from the payload the installed hooks already pass, so hooks need no reinstall. `tail` is only
  input for the label and the summary: it is not in the agent object.
  The label belongs to the text. A second `done` report keeps it only when `message` and `tail`
  are what they were (a `tail` that isn't sent again counts as unchanged while `message` is).
  With other text the label is decided anew, and a `tail` from the earlier message is not used:
  while the turn still settles `needs_user` is `null` again and the rise decides (the rewrite of
  the new text, or the heuristic); once `attention` is up the heuristic labels the new text at
  once (no second rewrite, no second push), in a `pane` event; with `attention` down and
  nothing settling (after `agent.ack`) it stays `null`. So "All tests pass." followed by
  "Should I push?" never stays a plain Done.
  The rewrite belongs to the same text: another `tail` under the same `message` drops it like
  another `message` does (`summary` is the cleaned `message` again, and a rewrite still under
  way for the earlier text is not used).
  A push for the rise that has not gone out yet follows the text too. While it waits for the
  rewrite (up to 6 s), for the per-pane interval, or is held at the Mac (below), a report that
  changes `state`, `message`, `tail` or the label with `attention` still up replaces what it
  will carry: it goes out with the latest text and label, and without the earlier text's
  rewrite. A push that already went is not sent again.
- **At the Mac.** While the user is at the Mac app, the daemon holds pushes to the phone for up
  to 2 minutes, from the rise. This applies to every state, `waiting` and `error` included; the
  Mac app shows the alert itself. A held push is dropped when the pane's `attention` clears (the
  agent works again, `agent.ack`, the agent goes away), when any client focuses that pane
  (`pane.focus`) or types in it, or when the pane closes (`pane.close`, its Tab or Workspace
  closing, or its process ending): no push is sent for a pane that no longer exists, held or
  still waiting for its rewrite or the per-pane interval. Otherwise it is sent when the 2 minutes end, with the latest
  text and label: a rewrite that finishes at any time during the hold is in it, and so is a
  `message` or `tail` the agent reported during the hold in place of the one that rose (then
  without the earlier text's rewrite).
  A hold survives a restart of the daemon (an in-place upgrade): when it ends is stored with
  the pane as it begins, and removed as it ends (sent or dropped). The daemon that comes back
  holds the push again for the time that was left, logged as `held` with `reason=restored`,
  and sends it at once if the hold ended while it was down; seeing the pane or `attention`
  clearing drops it as before. That push carries the cleaned original text and the stored
  label (a rewrite is not stored). A push that was sent or dropped before the restart is not
  sent again. The one pane
  that is not held is the one the user is at (see `quiet`: input from a client showing it within
  the last 60 s). There the earlier rule stands: a finished turn rises quietly and is never held
  or sent, and `waiting` and `error` push at once. After those 60 s the pane the user typed in
  last is held like every other pane, for as long as they count as at the Mac.
  The daemon knows the user is at the Mac from exactly three things, each from a client whose
  hello `client` starts with `clotho-mac`: typed input in one of its panes (INPUT, `pane.input` or
  `pane.keys` that is not a terminal report), the focus-in report (`ESC [ I`) sent as pane
  input when the app gains focus, and `client.active`. Nothing else counts: not the focus-out
  report (`ESC [ O`), and not mouse reports (`ESC [ <` …, `ESC [ M` …), which a pointer
  drifting over a pane with mouse reporting on sends without the user being there. (Whether
  the user is at one pane, `quiet`, is unchanged: any input there counts.)
  For the other machines the Mac app says so with
  **`client.active`**: no params, result `{}`. It means "the user is at this app now" and counts
  for 2 minutes, while that connection stays open. A Mac app sends it to each connected machine
  whose panes the user isn't typing in, while the user is using the app (again at least every
  2 minutes; once a minute is enough), and not when it is idle or in the background. It changes no state and sends no event. From a client
  that isn't a Mac app it is answered `{}` and ignored.

- **Push.** The push record gets `nu` (the agent's `needs_user` as a bool, left out when not
  known), inside the ciphertext. The `/v1/push` body gets `"silent": true`, in the clear, only
  for state `done` with `needs_user` false, so the relay can leave the sound out; it is never
  sent as false. docs/push.md has the record and the relay's side.
  Since 0.1.33 the record's `tb` is the Tab's title **as the apps show it**, and is always there: the
  name the user gave the Tab; else its active pane's title, without a leading status glyph
  (Claude Code's ✳, a spinner) and with a bare "Claude Code" replaced by the folder's name;
  else the name of the pane's folder; else "Shell". It is cut to the record's cap for names
  (96 bytes). Earlier daemons sent `tb` only for a Tab the user had named, so a phone's title
  lacked the Tab where the app's own banner had it. Since 0.1.33 `k` may be any kind name.
- **Decision log.** Every push decision is one line in `clothod.log`:
  `push <sent|held|dropped> pane=<id> agent=<kind> state=<state>
  label=<needs-you|done|unknown> [silent] [devices=<n>] [reason=<why>]`. `<kind>` may be a
  name a reporter chose; it is normalised before it gets here (lowercase `a-z 0-9 . _ -`, at
  most 32, else `other`), so it can hold no space and can't forge another field. `held` has
  `reason=restored` when it is a hold taken back after a restart. The reasons for
  `dropped` are `quiet` (the user was at the pane), `seen at the Mac`, `attention cleared`
  (while held), `pane closed` (the pane was closed or its process ended before the push went
  out: while held, waiting for the rewrite, or for the per-pane interval), `settled away` (the agent worked again within the settle window),
  `acknowledged` (`agent.ack` within the settle window), `muted` (also `agent.mute` within the
  settle window), and `rate limited`. `sent` and `held` are logged only when a phone is registered. The log never
  carries a message, summary, prompt, tool input, or a Workspace, Tab or machine name.
- **Test timings**, like `CLOTHOD_TEST_PRESENCE_MS`: `CLOTHOD_TEST_SETTLE_MS` (default 30000;
  0 means no settle, the behaviour before 0.1.31), `CLOTHOD_TEST_AT_MAC_MS` (legacy fallback for
  all Mac holds; 0 turns holds off), `CLOTHOD_TEST_FOCUSED_HOLD_MS` (default 20000),
  `CLOTHOD_TEST_ACTION_HOLD_MS` (default 45000), `CLOTHOD_TEST_REVIEW_HOLD_MS` (default 120000),
  `CLOTHOD_TEST_PRESENCE_TTL_MS` (default 120000), `CLOTHOD_TEST_MIN_TURN_MS` (overrides
  `min_turn_secs` at startup until `settings.set`), `CLOTHOD_TEST_CLEAR_DEBOUNCE_MS` (default
  4000; 150 under `CLOTHOD_TEST_PUSH_FAST`), and `CLOTHOD_TEST_COALESCE_MS` (default 5000; 0
  under `CLOTHOD_TEST_PUSH_FAST`). Client test suites that wait for the rise after a `done`
  report set `CLOTHOD_TEST_SETTLE_MS=0` and `CLOTHOD_TEST_MIN_TURN_MS=0` on their dev daemons.

### Presence-aware arbitration

Feature flag: `presence`. Replaces the older all-or-nothing Mac hold with explicit presence
reported by Mac, iOS, and iPad clients:

```json
→ {"id": 12, "method": "client.presence",
   "params": {"state": "focused", "focused_panes": [3, 5], "device_id": "iphone-uuid"}}
← {"id": 12, "result": {}}
```

- `state`: `"focused"` (app frontmost and interactive), `"present"` (another app frontmost,
  screen unlocked), or `"away"` (screen locked / idle / backgrounded).
- `focused_panes` (optional, default `[]`): pane IDs currently visible and focused in this
  client.
- `device_id` (optional, nullable): the registered push device ID (`push.register`'s `device`).
  When an iOS/iPad client reports `state: "focused"` with its `device_id`, APNs alert and clear
  pushes to that `device_id` are suppressed while connected and focused (cleared when state leaves
  `focused` or the connection drops).
- **`client.active`** remains as a backwards-compatible alias to `focused` (with no
  `focused_panes`) for Mac clients.
- **Escalation rules:**
  - **Pane in `focused_panes` of a `focused` Mac client** (or legacy Mac with `user_present` on
    that pane): `review` is `quiet` (no banner, no push); `action` alerts locally and holds
    remote iOS push for **20 s** (`CLOTHOD_TEST_FOCUSED_HOLD_MS`) then escalates to iOS if
    unanswered. Periodic presence heartbeats for an already-focused pane do not drop an active
    same-pane escalation hold.
  - **Mac is `focused` (on another pane) or `present`**: Mac alerts immediately; remote iOS push
    is held **45 s** (`CLOTHOD_TEST_ACTION_HOLD_MS`) for `action` and **120 s**
    (`CLOTHOD_TEST_REVIEW_HOLD_MS`) for `review`. Held pushes drop immediately on `pane.focus`,
    typing, newly focusing that pane in `client.presence`, `agent.ack`, `agent.decide`, or the
    agent resuming `running`/`starting`.
  - **Mac is `away` or absent**: **0 s** hold (pushes immediately).
- **Hard guardrail:** Presence, viewing, focusing, or typing **never** clears `agent.attention`.
  Only the agent resuming (`running`/`starting`), explicit `agent.ack`, `agent.mute`, or agent
  exit clears `attention`.

### 3-tier alerts and policy

Feature flag: `alerts.v2`.

- **Canonical `tier` on `agent`:**
  - `"action"`: permission ask, `AskUserQuestion`, `waiting`/blocking question, `error`, or `done`
    with `needs_user: true`.
  - `"review"`: `done` with `needs_user: false` AND (`turn_duration >= min_turn_secs` [default
    30 s, configurable in `config.toml` and `settings.set`] OR git `changes.token` delta between
    turn start and `done` OR pane/workspace/machine in `notify_done` or `watch_once` mode). When
    `turn_started` is `null` (e.g. Codex `notify`-only), duration is unknown and passes the gate.
  - `"passive"`: trivial `< min_turn_secs` `done` with 0 diff delta and `needs_user: false`,
    routine exits, `running`/`starting`, `settling`, `muted`, `snoozed`, `silent`, or
    `action_only` panes on plain `done` — skips Haiku rewrite and skips push/banner.
- **Policy RPC (`notify.set`):**
  ```json
  → {"id": 13, "method": "notify.set",
     "params": {"scope": "pane", "id": 3, "mode": "action_only", "watch_once": true, "snooze_until": null}}
  ← {"id": 13, "result": {"scope": "pane", "id": 3, "notify_mode": "action_only", "watch_once": true, "snooze_until": null}}
  ```
  - `scope`: `"machine"`, `"workspace"`, or `"pane"` (`id` required for `workspace` and `pane`).
  - `mode`: `"smart"`, `"action_only"`, `"notify_done"`, `"muted"`, or `null` (clears override to
    inherit; resets `machine` to `"smart"`). Inheritance order: pane → workspace → machine.
  - `watch_once`: boolean; elevates the next finished turn to an active `review` alert (even on
    `< 30 s` or `action_only` panes) and **auto-disarms** back to `false` after firing once.
  - `snooze_until`: unix seconds float or `null`; while `now < snooze_until` at pane, workspace,
    or machine scope, new rises classify as `passive` (`reason=snoozed`).
  - Persisted in holder meta, `layout.json`, and `config.toml` (survives agent exit and restarts).
- **Cross-device resolution (`attention_id`, `agent.resolved`, `/v1/clear`):**
  - Each `attention` rise stamps a monotonic `attention_id: u64` on `agent`.
  - When attention resolves (clear, `agent.ack`, `agent.decide` on head request, `agent.mute`,
    resume `running`/`starting`, or pane close/exit), the daemon emits
    `{"event": "agent.resolved", "data": {"pane": <id>, "attention_id": <u64|null>}}` to all
    `events.subscribe` clients, AND schedules a debounced (4 s, capped at 15/hr/handle)
    HPKE-encrypted `POST /v1/clear` (`{handle, ciphertext, collapse_id}` where `collapse_id` is
    `SHA-256(label + "/clear")[..16]` hex and plaintext is `{"v": 2, "op": "clear", "m": <label>,
    "cleared": [<pane>...], "ny": [<tier1-pane>...], "pad": "..."}` padded to 1024 bytes, arrays
    capped at 16 IDs each) for every registered device with `clear_enabled: true`.
- **Upgraded `/v1/push` and Live Activities:**
  - `push.register` accepts optional `clear_enabled?: bool` (default `false`) and
    `done_push?: "auto" | "always" | "never"` (default `"auto"`). Both are echoed in `push.list`.
  - Outer `/v1/push` JSON sends `tier: "action" | "review"` alongside legacy `silent: true` when
    `tier == "review"` and not elevated by `watch_once`/`notify_done` (and not `done_push: "always"`).
  - Encrypted `/v1/push` plaintext (preserving 1024/2048-byte HPKE padding and all v1 keys) adds
    optional `tr` (`"a"` | `"r"`), `src` (`"hook" | "detected" | "osc"`), `replyable` (bool),
    `gc` (compact git diff summary e.g. `"+128 -32 · 6f"`, <= 32 chars), `choices` (`[String]`),
    `ny` (`[u64]`, <= 16 current Tier-1 pane IDs on this machine), and `batch` (`[{p, tb, k, sm}]`,
    <= 4 entries for 5 s workspace coalescing of >= 2 plain Tier-2 `review` turns).
  - Live Activity `POST /v1/activity` `content` adds optional `src` and `replyable`.
- **Privacy-safe decision log (`push.log`):**
  - `push.log {limit?}` returns the daemon's in-memory ring buffer (up to 200 entries) of push
    decisions: `{at, decision, pane, agent, state, tier, label, silent?, devices?, reason?}` —
    zero plaintext messages, summaries, commands, prompts, or workspace/tab/machine names.

### Hooks RPC

Feature flag: `hooks`. Mirrors the `service.*` trust model so Mac and iOS clients can inspect and
install agent hooks remotely (only after explicit user confirmation):

- `hooks.status`: returns `{"agents": [{"agent": "claude"|"codex"|"antigravity"|"copilot", "status": "installed"|"outdated"|"not_installed"|"conflict"|"invalid", "chained": bool, "installed": bool, "up_to_date": bool, "file": "<path>", "exists": bool, "dir_exists": bool, "error"?: "<msg>"}]}`.
  For `claude`, `installed` means what `hooks.install` would write now on this machine, which
  depends on its Claude Code's version (since 0.1.42; see "Which Claude Code events are
  installed" below).
- `hooks.install {agent | agents}` / `hooks.uninstall {agent | agents}`: atomically updates the
  named agent config file(s) preserving file mode, writes a mode-preserving
  `<file>.clotho-backup-<unix>.bak` backup first, broadcasts a `hooks` event to `events.subscribe`
  clients when any file changed, and returns `{"results": [{"agent", "file", "changed", "status",
  "backup": "<path>"|null, "message"}], "agents": [...]}`.
- **The agents** are `claude`, `codex`, `antigravity` and `copilot`, in that order (since
  0.1.38; before, `gemini` stood where `antigravity` does, and there was no `antigravity`).
  Gemini CLI's hooks are retired: `hooks.status` no longer lists `gemini`, and `hooks.install`
  refuses it with `bad_request`. `hooks.uninstall` still takes `gemini`, to remove the hooks an
  older clothod wrote into `~/.gemini/settings.json`; its `agents` reply is the current list.
  **Clients must accept a `gemini` entry from an older daemon** (and any entry they have no
  name for): show it or leave it out, never fail on it, and never offer to install it.
- Errors: `bad_request` (missing/unknown agent), `conflict` (foreign `copilot` `clotho.json`, or a `clotho` key in Antigravity's `hooks.json` that isn't clotho's),
  `hooks_failed` (I/O or parse error). Ephemeral test daemons refuse hook writes unless
  `CLOTHOD_HOOKS_HOME` is set so tests never touch `~/.claude` or `~/.codex`.

What a client does:

- **Notify on the `attention` rise, as before** (the `agent` event, unless `quiet`). Nothing new
  to wait for: the settle window has already passed when the rise arrives. Don't notify on
  `state` becoming `done`, and don't badge an agent that is `settling`.
- **Word it by `needs_user`:** "Needs you" for true, "Done" for false, with `summary` as the
  text. A permission ask keeps its exact tool and command, as before.
- **Play no sound for a plain Done** (`needs_user` false). Needs you keeps its sound.
- `needs_user` and `summary` may change once while `summary_pending` is true. A client that
  waits for the summary (up to about 6 s) gets the final label with it; one that notified at
  once may replace the notification in place.
- Against a daemon without `alerts`, `needs_user` and `settling` are absent: notify by `state`
  as before.

**Hooks and detection:**

- Hooks are exact. The hook command runs `<install base>/current/clothod report ...`.
  `clothod install` keeps the `current` symlink pointing at the newest installed build, so
  hooks keep working across upgrades and in shells that are older than agent support. The
  command does nothing unless `CLOTHO_PANE` is set (every pane has it) and that binary exists.
  `report` tries `CLOTHOD_SOCKET` (set in panes by newer holders), then the default socket,
  then every running daemon in the per-user registry (`<state>/clothod/instances/<pid>`, which
  holds the socket path). It sends its `pid`, and only the daemon whose pane really contains that
  process accepts, so a pane id that exists in several daemons is never reported to the wrong
  one. It makes one round trip and always exits 0 silently,
  including outside clotho and with no daemon, so a hook never disturbs the agent.
  `$CLOTHOD_REPORT` overrides the binary, for tests and dev builds.
- Without hooks, the daemon detects agents by looking at the pane's foreground process group (the
  terminal's `tpgid`, with the process name and argv from `/proc` or `libproc`): a process of a
  known agent (`claude`, `codex`, and with `agent.kinds`, since 0.1.33, `opencode`, `gemini`, `copilot`,
  `aider`, `amp`, `cursor`, and since 0.1.38 `antigravity`; see the table below) means an agent of that `kind` with
  `source: "detected"`. `claude` and `codex` match on any of the process's names (the
  executable, the process name, the first arguments). The others match the process's own name
  exactly (`cursor-agent` for Cursor; its other name, `agent`, is too generic; `agy` and
  `antigravity` for Antigravity). The script an
  interpreter runs counts too, but only when the process itself is the interpreter: its
  executable is `node`, `bun`, `deno`, `python*`, `sh`, `bash`, `dash` or `zsh`, and the name
  is its process name, argv[0] or first argument. So `node …/gemini`, `python …/aider` and a
  wrapper script called `gemini` are agents; `vim gemini`, `cat node gemini` and
  `sudo bash amp` are not (an interpreter's name among another program's arguments unlocks
  nothing). `agy` is Antigravity's terminal agent; where it is a shell wrapper, the
  interpreter rule finds it before it execs. The name `antigravity` is also the Antigravity
  desktop app's launcher: started in a pane's foreground it is found as this kind too, as a
  guess that never alerts, and it is never resumed without a session from the hooks. The state is inferred:
  recent output means `running`, quiet after activity means `waiting`, and a BEL or a terminal
  notification means `waiting`.
- Once a pane gets a hook report, detection no longer changes its state. It only clears the field
  when the agent process is gone.

**Which agent has what.** Hooks where the agent has a hook system that says when it waits and
when a turn ends; detection only where it has none that does, or none that could be verified:

| agent (`kind`) | status from | why |
|---|---|---|
| Claude Code (`claude`) | hooks | `clothod hooks install claude` |
| Codex (`codex`) | hooks | `clothod hooks install codex` (its `notify` program: turn ends only) |
| Antigravity (`antigravity`, the `agy` program) | its own OSC 7501, and hooks | With nothing installed, clothod answers its `OSC 7501 ; ?` query and it reports running, waiting (with its text) and done ([OSC 7501](#osc-7501)). `clothod hooks install antigravity` adds the prompt, the tool and its command, the full reply (and its `tail`), and the session id for resume; waiting still comes from OSC 7501 `blocked`, since its hooks have no permission event. Since 0.1.40 the hooks also bring what its `ask_question` asks (`questions`), which a client can answer with `agent.answer` |
| GitHub Copilot CLI (`copilot`) | hooks | `clothod hooks install copilot` |
| Gemini CLI (`gemini`) | detection only | its hooks are retired (since 0.1.38): Antigravity replaced it. `clothod hooks uninstall gemini` removes the ones an older clothod installed |
| OpenCode (`opencode`) | detection only | it is extended through plugins, which are code to write and load, not a config file to merge a command into |
| Amp (`amp`) | detection only | the same: plugins, no hook commands in a config file |
| Cursor Agent (`cursor`, the `cursor-agent` program) | detection only | Cursor's docs don't say that its terminal agent runs the hooks of `hooks.json`, so none are installed |
| Aider (`aider`) | detection only | it has no hooks. Its `--notifications` rings the terminal bell only on a machine without a desktop notifier, so the bell is not reliable. `aider --notifications-command 'clothod report done --agent aider'` reports the end of each turn exactly |
| anything else | its own notification (OSC 9, 99, 777, 7501) or `clothod report` | no install; see [Notifications from any program](#notifications-from-any-program) |

A detection-only agent shows as `running` or `waiting` by its output (a guess, which never
alerts) and alerts when it rings the bell or prints a notification. Only Claude Code, Codex
and (with a session from its hooks) Antigravity sessions are resumed after a restart
([Restore after restart](#restore-after-restart)): the other kinds, and an Antigravity without
its hooks, come back as a shell in their folder.

`clothod report` usage:

```
clothod report --state <starting|running|waiting|done|error|clear> [--kind NAME] [--message TEXT]
               [--needs-user yes|no] [--tail TEXT] [--session ID]     # for people and scripts
clothod report <state> [the same options]   # the hooks' form: silent, always exit 0
clothod report --claude-hook       # reads Claude Code's hook JSON on stdin and maps the event
clothod report --antigravity-hook  # the same for Antigravity's hook JSON
clothod report --gemini-hook       # retired: Gemini CLI's hook JSON, for hooks an older clothod installed
clothod report --codex-notify JSON # Codex's notify payload (agent-turn-complete -> done)
```

- Options come in any order. `--kind` names the agent (`--agent` is the earlier spelling and
  still works). The daemon normalises it: lowercase, 1 to 32 of `a-z 0-9 . _ -`, and anything
  else becomes `other`. Without one the kind is that of the
  pane's current hook-reported agent, else `other`.
- `--needs-user yes|no` (since 0.1.33) is the report's `needs_user` (see `agent.report` and
  [Notification text](#notification-text)): for a `done`, whether it shows as "Needs you" or
  as a plain "Done". `--tail` is `agent.report`'s `tail`.
- **Hooks never fail an agent.** Without `--state` (a bare state word, `--claude-hook`,
  `--antigravity-hook`, the retired `--gemini-hook`, `--codex-notify`, `--claude-permission`) it prints nothing and exits 0
  whatever happens, as before, and skips what it can't read: an installed hook must keep
  working whatever a newer agent passes it.
- **With `--state` (since 0.1.33) it says what went wrong.** That is the form to type or to put in a script.
  It prints nothing and exits 0 when the pane's daemon took the report. Otherwise it prints
  `clothod report: <why>` on stderr and exits:
  - **2** for a usage error, with the usage line after it: `unknown state `<word>``,
    `unexpected argument `<word>``, `<flag> needs a value`, `--needs-user takes yes or no, not
    `<word>``.
  - **1** when the report didn't arrive: `not in a Clotho pane (CLOTHO_PANE is not set)`,
    `CLOTHO_PANE is not a pane id`, `no clothod reachable`, or the daemon's own message when it
    refused the report (for example `wrong_pane`'s, when no daemon has this process in that
    pane).
- **A report that is ahead of its pane is sent again (since 0.1.41).** A program that reports
  as it starts can reach the daemon before the daemon has registered the pane it runs in,
  and is told `not_found`. While no daemon takes the report and at least one answers
  `not_found`, `report` asks them all again after 25 ms, up to 4 rounds in all, in every
  form (a hook's too), and only then gives up as above. Another daemon's `wrong_pane` does
  not end the rounds: with two daemons on one machine the other can have a pane of the same
  id with other processes in it, while the right one has not registered its own yet. When
  `wrong_pane` is all that was said, or no daemon answers, nothing is waited for.

Claude Code hook mapping. The installed hooks are 11 events: `SessionStart`,
`UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `PermissionRequest`,
`Notification`, `Stop`, `StopFailure` (since 0.1.42), `Interrupt` (since 0.1.42, and only for
a Claude Code that has it: see "Which Claude Code events are installed" below) and
`SessionEnd`. Each maps to:

- `PermissionRequest` → a permission request (see [Permission requests](#permission-requests)).
- `SessionStart` → starting (a session start: it rests when nothing follows; see
  [A session that starts and is asked nothing](#a-session-that-starts-and-is-asked-nothing)).
- `UserPromptSubmit`, `PreToolUse`, `PostToolUse` and `PostToolUseFailure` → running.
  `PostToolUseFailure` is the tool's end with its error: the tool is `ok: false` in the turn's
  `tools` (see [Structured Turn Timeline](#structured-turn-timeline)).
- `Notification` → waiting (with its message).
- `Stop` → done.
- `StopFailure` (since 0.1.42) → error. Claude Code runs it instead of `Stop` when the turn
  ended on an API error (a rate limit, an overloaded or failed request, a billing or sign-in
  problem). The `message` is the error's text: `last_assistant_message`, else
  `error_details`, else `API error: <error>` (the `error` type), else `API error`, made one
  printable line of at most 300 characters. An `error`
  raises `attention` at once and is pushed, as any `error`. It retires the agent's open
  permission requests, as `Stop` does.
- `Interrupt` (since 0.1.42) → the turn was cut short. Claude Code runs it when the user
  presses Esc or Ctrl+C mid-turn, when a stop is requested, when a permission prompt is
  denied, and on a rewind; its `source` says who stopped the turn and its `reason` why.
  `clothod report` sends it as a `done` with `interrupted: true` (see `agent.report`), and it
  retires the agent's open permission requests. By `source`:
  - `user` (the user stopped it, by any `reason`, `permission_denied` and `rewind` included),
    `session` (another Claude session, a lead or an orchestrator, stopped it on purpose; its
    own turn's end does the alerting), and a missing or unknown `source` → the agent **comes
    to rest**: `done` with `idle: true`, `needs_user` false, no `attention`, no push (no push
    decision at all), no rewrite, and no `message`, `tool`, `tool_input`, `choices` or
    `questions` left on it, as an OSC 7501 `idle` does. While the agent was
    `waiting` (a permission prompt the user denied in the terminal), that ends the wait:
    `attention` clears with `agent.resolved`. The open turn is closed as a `done` of tier
    `passive`, with a tool it was in recorded as `ok: false`. The daemon logs one line.
  - `system` (a hook, a plugin, a permission check or a service stopped the turn, not the
    user) → a `done` that needs the user (`needs_user: true`), with the message
    `Claude Code stopped this turn`, followed by ` (permission denied)`, ` (rewind)` or
    ` (other)` for a `reason` other than `stop`. It settles and rises like any `done` that needs the user.
    A tool it was in is recorded as `ok: false` here too. A denied permission
    (`reason: permission_denied`) from `system` is this, not a rest: only the user's own
    denial is something the user already knows about.
  - `via` is not used.
  - `Stop` does not run on an interrupt, so without this hook an interrupted turn read
    `running` until the stall alert (`stall_timeout_secs`, 600 s by default). Claude Code
    does not run `Interrupt` while it exits (`SessionEnd` clears the agent then), nor when
    queued messages are sent with Ctrl+Enter (the turn goes on with them).
  - **A late `Interrupt` is dropped.** The reporter sends `at`, when it ran; one that
    arrives after the next prompt's `UserPromptSubmit` started a new turn is older than that
    turn, and the daemon answers `{"ignored": "stale"}` and changes nothing.
  - **Late hooks of an interrupted turn** (since 0.1.42). Each hook is a process of its own,
    so hooks of the turn an `Interrupt` stopped can reach the daemon after the Interrupt's
    report: the stopped tool's `PostToolUse` or `PostToolUseFailure` (with `is_interrupt:
    true` or not), a permission prompt's `Notification` or `PermissionRequest`. Taken as they
    came, the first would make the agent `running` again, and it would read so until the
    stall alert. So every Claude Code hook report carries `at` (when its hook started), and
    the daemon keeps the Interrupt's `at` (or, without one, when it took the Interrupt) on
    the agent while it is that `done`, at rest or needing the user. Until the next report it
    applies, Claude Code's reports go by event:
    - `SessionStart`, `SessionEnd`: applied, whenever they came.
    - `UserPromptSubmit`: applied, whenever it came: the next prompt starts a turn.
    - `PostToolUse`, `PostToolUseFailure`: always dropped. They end a call that began before
      the Interrupt; work after it begins with a `PreToolUse`, which moves the agent first.
      `is_interrupt` and `tool_use_id` are not needed for this, and are not sent.
    - `PreToolUse`, `Notification`, `PermissionRequest`, `Stop`, `StopFailure` and another
      `Interrupt`: dropped when their `at` is no later than the Interrupt's (the stopped
      turn's own); applied when it is later. A later `PreToolUse` is Claude carrying on by
      itself, with no prompt (a background task it waited on, say): a new turn, `running`.
      A report with no `at` (by hand, or a reporter older than 0.1.42) is applied.
    - `PreCompact`, `SubagentStop`, `Notification` `idle_prompt` and `auth_success`, and
      `SessionStart` from a compaction send nothing (below), as always.
    A dropped report answers `{"ignored": "interrupted"}` (a `PermissionRequest`, the error
    `ignored`, and its hook prints nothing) and changes nothing: not the state, the turns,
    the requests or the stall timer. The daemon logs one line for each. Reports of other
    kinds than `claude` are never held back this way.
- `SessionEnd` → clear.

The events are documented in Claude Code's hooks reference
(<https://code.claude.com/docs/en/hooks.md>): `Interrupt` since Claude Code 2.1.335,
`StopFailure` since 2.1.78.

Events that say nothing new about whether the agent needs the user are
ignored (the state and `attention` stay as they are), decided by `clothod report` from the hook's
payload, so the installed hooks don't change:
- `Notification` with `notification_type` `idle_prompt` (Claude Code's "Claude is waiting for
  your input", a minute after a turn ends: a reminder of a `done` the user was already told about)
  or `auth_success`. Without a `notification_type` (older Claude Code), that idle message is
  ignored too. Every other type (`permission_prompt`, `elicitation_dialog`, newer ones) is
  `waiting`.
- `SessionStart` with `source` `"compact"`: compaction, auto or `/compact`, carries on the same
  session. It is not a start, and must not clear a raised `attention`.
- `PreCompact`, `SubagentStop` and anything else.

The turn's context comes from the same payloads: `UserPromptSubmit`'s `prompt` (its first line;
`""` when it is a wrapper Claude Code injected, such as `<cross-session-message>` or
`<task-notification>`), `PreToolUse`'s `tool_name` and `tool_input`, and `Stop`'s
`last_assistant_message` as the `message`. A `Notification` other than a permission prompt clears
the tool. For Codex, `agent-turn-complete`'s last `input-messages` entry is the prompt.

**Nested agents:** an agent that the pane's agent runs (an SDK app it is testing, `claude -p` from
a tool, `codex exec`) has the same hooks, and they report into the same pane. With `pid`, the daemon
looks at the reporter's ancestors up to the pane's process: if two agent processes (`claude`,
`codex`, by the names detection uses) are among them with another process between them, the
report comes from a nested agent and is ignored: `agent.report` answers `{"ignored": "nested"}`
and the pane's agent, its `attention` and pushes are untouched. Agent processes that directly
chain (`node .../codex` running the native `codex-<target>`) count as one agent.

Installing hooks edits the user's agent configuration, so clients run it only after the user
confirms:

```
clothod hooks print claude|codex|antigravity|copilot              # show the snippet
clothod hooks install claude|codex|antigravity|copilot            # merge into the agent's own config file
clothod hooks uninstall claude|codex|antigravity|copilot|gemini   # remove exactly what install added
clothod hooks status                                              # installed or not, per agent
```

| agent | file |
|---|---|
| `claude` | `~/.claude/settings.json` |
| `codex` | `~/.codex/config.toml` (`notify`) |
| `antigravity` | `~/.gemini/config/hooks.json` (one `clotho` key of clotho's own) |
| `copilot` | `$COPILOT_HOME/hooks/clotho.json`, by default `~/.copilot/hooks/clotho.json`: a file of clotho's own, since Copilot CLI loads every `*.json` there |

**Which Claude Code events are installed** (since 0.1.42). `Interrupt` is written only when
the machine's Claude Code is 2.1.335 or newer. An older Claude Code shows a blocking
"Settings Warning" dialog on every interactive start for an event it does not know (from
2.1.101 on it then drops only that entry, so the user's other hooks keep working, but the
dialog is there each time). `StopFailure` exists since 2.1.78 and is always written. So the
snippet has 11 events on a Claude Code from 2.1.335 on, 10 on an older one, and, when the
version can't be found, as many as clothod's hooks in the settings file have now (see
"An unknown version decides nothing" below; 10 when none are there).

- **How the version is found.** clothod looks for the `claude` program at fixed places
  first, then on the `PATH`: `$HOME/.local/bin/claude`, `$HOME/.claude/local/claude`,
  `/opt/homebrew/bin/claude`, `/usr/local/bin/claude`, then `claude` on the `PATH`; the first
  that exists is used. The fixed places come first so that the daemon (started by launchd
  or systemd, with a bare `PATH`), the CLI over SSH and the app's local clothod find the
  same program. When it is a symlink whose target's file name is a version (`X.Y.Z`, as
  Claude Code's native installer lays it out), that is the version and nothing is run.
  Otherwise clothod runs `<program> --version`, with a 2 s timeout, and reads the version
  from the start of its output (`2.1.347 (Claude Code)`). That run's `PATH` is the caller's
  with the program's own directory, `/opt/homebrew/bin` and `/usr/local/bin` after it, so an
  npm install's `claude` (a `#!/usr/bin/env node` script) finds the node installed beside
  it. A version can still be found by one process and not by another (an npm install whose
  node is only on the user's shell `PATH`, as with nvm: a terminal finds it, the daemon does
  not). When no version is found (no program, a timeout, output it can't read), see the
  next point. `CLOTHOD_CLAUDE_VERSION` overrides the detection, for tests: its value is the
  version, and a value that is not `X.Y.Z` counts as not found.
- **An unknown version decides nothing.** Only a found version adds `Interrupt` (from
  2.1.335) or takes clothod's out (before it). When the version is not found, `hooks
  install claude` keeps clothod's `Interrupt` entry exactly when the settings file has one
  (refreshing its command like the others) and adds none otherwise, and `hooks status` reads
  clothod's set as `installed` with `Interrupt` or without it. So a process that finds the
  version and one that doesn't never undo each other's install or read it as `outdated`.
- **Everything follows these rules:** `hooks print claude`, `hooks install claude`,
  `hooks status`, and the RPCs `hooks.status` and `hooks.install`. All of them build the
  snippet from the version they find and the settings file as it is, so in one process
  status and install agree: right after an install, status reads `installed`. Two processes
  that find different versions (both known) can disagree; one that finds none agrees with
  either.
- **The install says what it did with `Interrupt`** when it didn't add it for a found
  version, in its output and in `hooks.install`'s `message`, in brackets after what was done:
  `(Interrupt left out: Claude Code 2.1.317 is older than 2.1.335; run this again after
  updating it)`; with no version found, `(Interrupt left out: Claude Code's version was not
  found)` when there was none of clothod's, or `(Interrupt kept as it was: Claude Code's
  version was not found)` when there was. `hooks print claude` prints the snippet `install`
  would write now and the same note on stderr, so its stdout stays the JSON alone.
- **`outdated`.** Claude hooks installed by 0.1.41 or earlier read `outdated` (they have
  neither `StopFailure` nor `Interrupt`) until `hooks install claude` (or `hooks.install`)
  runs again. So does an install made while the machine's Claude Code was older than
  2.1.335, once Claude Code is updated past it: running `install` again then adds
  `Interrupt`.

Antigravity (since 0.1.38) and Copilot CLI (feature `agent.kinds`, since 0.1.33):

- **Antigravity.** Its user-level hooks file, `~/.gemini/config/hooks.json`, is an object of
  named hooks. `install` sets one key there, `clotho`, and leaves every other named hook as
  and where it was; `uninstall` removes that key (and the file, when nothing else was in
  it). A `clotho` key that isn't clotho's is left alone: `install` refuses, and
  `hooks.status` says `conflict` (`hooks status` prints `not installed`). `hooks print
  antigravity` shows `{"clotho": {...}}`. Each hook runs `clothod report
  --antigravity-hook` with a 5 s timeout (the hooks block the agent's loop) and prints
  nothing, which Antigravity reads as "go on". It reads Antigravity's hook JSON on stdin
  and goes by its `hookEventName`:
  - `SessionStart` → starting (a session start: it rests when nothing follows; see [A session that starts and is asked nothing](#a-session-that-starts-and-is-asked-nothing));
  - `PreInvocation` → running. It fires before every model call: only the first of a turn
    (`invocationNum` 0 or absent) starts the turn, with `lastUserInput` as the `prompt`;
  - `PreToolUse` → running, with the tool (`toolCall.name`) and its input (for
    `run_command`, the command line; for `ask_question`, the first question's text);
    `PostToolUse` → running, as the tool's end, with its `error` when it failed. Both are
    installed with the matcher `*`;
  - `PreToolUse` for `ask_question` (since 0.1.40) also reports what it asks. It fires
    before the picker is drawn, with the call's id (`toolCall.id`) and its
    `args.questions` (each with `question`, `options` and `is_multi_select`). They go out
    as `questions`, cut to the usual caps (4 questions, 6 options each), with `question`:
    `{"id", "count", "options", "steps"}`, where `count` is how many questions the call
    has and `options` how many the first one has, both uncut. `steps` (since 0.1.41,
    feature `agent.answer.steps`) has one `{"options": number, "multi": bool}` per question
    of the call, in the call's order: how many options that question has, uncut, and
    whether it is multi-select (`is_multi_select`). A call of more than 16 questions is
    reported without `steps`. `question` is left out, and the
    questions are then for viewing only, when the id is missing or is not 1 to 64 of
    `A-Z a-z 0-9 _ -`, or when any question of the call, or any option of any of its
    questions (before 0.1.41: of its first question), is unusable (no text left once it is
    made one printable line). That is
    counted over the whole arrays as Antigravity sent them, past the caps too: an unusable
    entry is dropped from what is listed, so every button after it would be one line off
    the picker's numbers.
    `choices` is never sent. Every other event sends neither `questions` nor `question`,
    which clears them, except another tool's `PreToolUse` and `PostToolUse` while the
    question is open: the daemon keeps them through those (see "What ends it" under
    [Answering an Antigravity question](#answering-an-antigravity-question)). `PostToolUse`'s result strings (what was picked, or that it was
    skipped) are not used: the event only ends the question;
  - `Stop` → done, or error (with its `error`) when `terminationReason` is `ERROR`, or
    still running when `fullyIdle` is false (background tasks go on). A `USER_CANCELED`
    stop is a done without a message.
  - Other events are ignored. There is no session-end event: the agent goes away when its
    process does.

  **The reply is read from the transcript.** `Stop` carries no reply, so `report` reads the
  file `transcriptPath` names (JSON lines; at most its last 1 MiB) for the last
  `PLANNER_RESPONSE` after the turn's `USER_INPUT`: its `content` becomes the `message`, the
  `tail` and the `full_reply`. No such line, or a file it can't read, is a done without a
  message. **The session** is `conversationId` (kept only when it matches the pattern under
  [Restore after restart](#restore-after-restart)); it is what `agy --conversation=<id>`
  resumes. Events of a subagent (a `rootConversationId` other than its `conversationId`)
  are ignored, so its `Stop` doesn't end the root's turn. **There are no permission
  requests and no hook-reported wait**: Antigravity's hooks have no permission event, and
  `PreToolUse` fires for every tool whether or not it will ask. `waiting` comes from its
  OSC 7501 `blocked` (see "What happens" under
  [Notifications from any program](#notifications-from-any-program)). The one tool that
  always waits for the user is `ask_question`, and since 0.1.40 its `PreToolUse` reports
  the questions; the wait itself still starts with the `blocked`, and the question is
  answered through the picker's keys, not through a hook reply (see
  [Answering an Antigravity question](#answering-an-antigravity-question)). Checked against agy
  1.5.27 (payloads and transcript captured from its terminal UI) and its bundled hooks
  documentation. Not seen in a captured payload: `fullyIdle: false`, `USER_CANCELED`,
  `ERROR`, and a subagent's events (the root's own carry `rootConversationId` equal to
  `conversationId`).
- **Gemini CLI (retired in 0.1.38).** `print` and `install` refuse `gemini` and say to
  install `antigravity`. `uninstall gemini` still removes clotho's entries from
  `~/.gemini/settings.json`, and `clothod report --gemini-hook` still reads Gemini's hook
  JSON, so entries left by an older clothod keep working until they are removed.
- **Copilot CLI.** Each hook runs `clothod report <state> --agent copilot` and reads nothing
  from stdin: `sessionStart` → starting (a session start: it rests when nothing follows; see [A session that starts and is asked nothing](#a-session-that-starts-and-is-asked-nothing)); `userPromptSubmitted`, `preToolUse` and `postToolUse`
  → running; `notification` of type `permission_prompt` or `elicitation_dialog` → waiting;
  `agentStop` → done; `sessionEnd` → clear. `errorOccurred` is not installed: nothing says the
  error ended the turn. So a Copilot agent has no `message`, `prompt` or `tool`. Each command
  ends in `true` (Copilot denies a tool call whose `preToolUse` hook fails) and has 5 s.
  `install` writes clotho's own file and never reads or changes the user's other hook files; a
  `clotho.json` there that isn't clotho's is refused and left alone. `uninstall` deletes the
  file. The file's format (`version: 1`, the event names, `type`/`bash`/`timeoutSec`, the
  `matcher` on a notification's `notification_type`, the user-level directory) was checked
  against GitHub's hooks reference (docs.github.com, "Hooks configuration", 2026-11-25); it
  has not been run against a real Copilot CLI yet.
- None of them has permission requests: only Claude Code agents have `requests`.
- The other kinds have no hooks to install (see the table above), and `clothod hooks` refuses
  their names with its usage line.

`install` also installs the running binary (and `current`) if needed. It is idempotent and keeps
the user's existing hooks. It backs the file up atomically (preserving permissions) to
`<file>.clotho-backup-<unix time>.bak` before changing it. For Codex, which allows only one `notify`
program, an existing one is kept and called after clotho's. `uninstall` puts it back.

`hooks status` prints one `<agent>: <status>` line per agent (`claude`, `codex`, `antigravity`,
`copilot`, in that order; clients must accept more lines, and a `gemini` line from a daemon
before 0.1.38). The status is `installed`,
`outdated` (an older clothod's hooks, which `install` replaces in place) or `not installed`.
For Claude Code, `installed` means the hooks `install` would write now for the machine's
Claude Code version (since 0.1.42; see "Which Claude Code events are installed" above).
For Codex, `installed (chained)` and `outdated (chained)` (since 0.1.17) mean that another
program took over `notify` and calls clotho's as its `--previous-notify <JSON>`, as Codex
Computer Use does. Clotho's hook still runs, so count it as installed. `install` then updates
clotho's command inside the JSON rather than wrapping the other program (which would call
clotho's twice), and `uninstall` removes it from there.

### Permission requests

Claude Code asks before it runs a tool, in a dialog in the terminal. With the hooks installed,
its PermissionRequest hook (`clothod report --claude-permission`) also tells the daemon, so a
client can answer from anywhere:

1. The hook sends `agent.permission` with the tool, its key input, `req_kind` (`"question"` for
   `AskUserQuestion`, `"plan"` for `ExitPlanMode`/`EnterPlanMode`, `"permission"` otherwise),
   optional `choices` and structured `questions` (for `AskUserQuestion`), and `key` (a hash of the
   tool call: name and input). When `tool_name == "AskUserQuestion"`, the hook also preserves the
   exact original `tool_input.questions` JSON array locally so it can return Claude Code's
   `updatedInput` intact. The agent becomes `waiting` and the request is appended to `requests`
   (strictly FIFO, oldest first) with a fresh `id`. While `waiting` with queued requests, `tool`,
   `tool_input`, `choices`, `questions`, Live Activity detail, and the push record (`rq`, `rk`,
   `tool`, `cmd`, `choices`, `qs`) all represent the oldest queued request (`requests[0]`).
   Redundant `"Claude needs your permission..."` / `"Claude needs your input"` boilerplate emitted
   by a concurrent `Notification` hook is suppressed while `requests` is non-empty so notifications
   never concatenate redundant boilerplate onto the tool or question ask. Attention and pushes
   follow the usual rules (a permission wait is Tier-1 `action`, never `quiet`). A second request
   while the agent already waits stays queued behind the head in `requests`.
2. A client calls `agent.decide` with that id (and optional `answers: {"<question>": "<answer>"}`
   when allowing an `AskUserQuestion`; bounded to `<= 8` entries, string values only, `<= 300` char
   keys, `<= 512` char values). The daemon drops any held remote push for the pane, emits
   `agent.resolved` for the answered head request's `attention_id`, passes the decision to the
   waiting hook (`allow`, `allow` + `answers` for `AskUserQuestion`, or `deny` with `message`), and
   removes the request from `requests`. When `try_permission` receives `decision: "allow"` with a
   non-empty `answers` object for `AskUserQuestion`, it prints Claude Code's `updatedInput` hook
   JSON:
   `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedInput":{"questions":<original_questions>,"answers":<answers>}}}}`
   (otherwise keeping `{"behavior": b}` unchanged for backwards compatibility).
   - If the head request was answered and **another queued request remains** in `requests`, the
     next FIFO request is promoted to head (`tool`, `tool_input`, `choices`, `questions`), stamped
     with a fresh `attention_id`, broadcast as `pane` + `agent` events, and pushed immediately via
     a fresh push trigger (respecting presence holds).
   - If `requests` is now empty, `agent.attention` stays up until the agent resumes `running` or
     the user calls `agent.ack` (hard guardrail), and `/v1/clear` is scheduled for registered
     `clear_enabled` devices.
   - A second `agent.decide` for the same id answers `stale`; an id only ever names its own
     request, so a decision can never reach another one.
3. Claude's own dialog shows the whole time, and the user can answer it in the terminal first.
   Claude does not stop the hook then, so the daemon retires requests itself. The hook prints
   nothing and exits, and a later `agent.decide` answers `stale`:
   - a `PostToolUse` for the same call (same tool name and input) retires that request only,
     so a subagent's or a parallel call's other tool leaves it alone;
   - `UserPromptSubmit` and `Stop` (the turn moved on or ended) retire all of the agent's
     requests, and so do `StopFailure` and `Interrupt` (since 0.1.42), `SessionEnd` and the
     agent going away;
   - the hook's connection closing retires its request: Claude ends the hook at its timeout
     (3600 s in the installed hook), and its dialog stays.
   A call the user denied in the terminal has no `PostToolUse`. Since 0.1.42, where the
   `Interrupt` hook is installed, the denial runs it, which retires the request and puts the
   agent at rest. Without it the request stays until the turn moves on, and answering it from
   the phone then prints a decision Claude no longer reads.

Codex has no such hook: its agents never have `requests`.

### Answering an Antigravity question

Feature `agent.answer`, since 0.1.40; several questions and multi-select with feature
`agent.answer.steps`, since 0.1.41. Antigravity (`agy`) asks the user with its `ask_question`
tool. One call asks one question or several, and its picker shows them one page at a time
under a heading `Question i/N:`. A page lists that question's options numbered from 1, then a
Write-in line numbered one past the last option:

- **Single-select.** A digit picks that line at once and the picker moves on to the next
  question. The Write-in line's digit opens a text field that Enter submits.
- **Multi-select.** Each option line has a box, `[ ]` or `[x]`. A digit toggles the box of
  its line, and Enter submits the checked ones and moves on.
- **Escape skips that question only** and moves on like an answer does (Antigravity records
  `User Skipped` for it).
- **The last question's answer or skip submits the whole call.** There is no review page and
  nothing to confirm.
- **`←` goes back** to an earlier question, where the answer given shows (a `✓` on the picked
  line, `[x]` on the checked ones) and can be changed, until the last question is submitted.

Its hooks have no reply that answers a question (there is no `requests` entry and no
`agent.decide`), so the daemon answers with the picker's own keys, one question at a time,
and only while it can show which question is up.

**What the daemon knows.** The `PreToolUse` hook for `ask_question` reports `questions` and
`question {id, count, options, steps}` in `agent.report` (see the Antigravity hook rules
under [Hooks RPC](#hooks-rpc)). The daemon takes `question` only from a report of
kind `antigravity` that is not a script's, with `tool_event: "pre"`, a tool and non-empty
`questions`, and only when `id` is 1 to 64 of `A-Z a-z 0-9 _ -` and `count` and `options` are
numbers. `steps` says, for each question of the call, how many options it has and whether it
is multi-select; it counts only when it describes every question of the call (a call of
more than 16 questions is reported without it). The options themselves always come from the
hook, never from the screen.

**Nothing reports the move from one question to the next.** Between the call's `PreToolUse`
and its `PostToolUse` Antigravity runs no hook and sends no OSC 7501, however many questions
are answered in between (checked against agy 1.5.27 with calls of 2, 3 and 4 questions). So
which question is up is read from the pane's screen, and from nothing else.

**What is read from the screen**, all of it: the page marker, the footer's first words, and
on a multi-select page the boxes. Never an option's text, never the question's.

- **The page.** The screen shows the list page of question `i` when exactly one line starts,
  at its first column, with `Question i/N:` (`N` must be the call's `count`); a line below it
  starts, after its indent, with `↑/↓ Navigate` (the list's footer); and no line on the
  screen starts with `Your answer:` or `enter Submit` or has `esc Back` (the Write-in field,
  where a digit would be typed into the answer). Anything else (no heading, two of them, a
  heading quoted further into a line, another `N`, no footer) is "not provable": nothing is
  sent.
- **The boxes**, for the lines below the heading: an option line with a box is `N. [ ]` or
  `N. [x]` after the two-column highlight mark (`> ` or two spaces). A page with no such line
  is a single-select page. On a multi-select page the boxes are clear when every option of
  the question, 1 to its option count, has exactly one line and none is checked. One `[x]`,
  or an option line missing from the screen (a pane too short for the list), and `options`
  is not offered.

The footers of agy 1.5.27, for reference. The daemon reads only how they start:

| page | footer |
|---|---|
| single-select, the only question | `↑/↓ Navigate · enter Select · esc Skip` |
| single-select, first of several | `↑/↓ Navigate · → Next · enter Select · esc Skip` |
| single-select, a middle one | `↑/↓ Navigate · ← Back · → Next · enter Select · esc Skip` |
| single-select, last of several | `↑/↓ Navigate · ← Back · enter Submit All · esc Skip` |
| any list, highlight on the Write-in line | the same with `enter Write-in` in place of `enter Select` or `enter Submit` |
| multi-select, the only question | `↑/↓ Navigate · space Toggle · enter Submit · esc Skip` |
| multi-select, a middle one | `↑/↓ Navigate · ← Back · → Next · space Toggle · enter Submit · esc Skip` |
| multi-select, last of several | `↑/↓ Navigate · ← Back · space Toggle · enter Submit All · esc Skip` |
| the Write-in field | `Your answer:` above, and `enter Submit · esc Back` (`enter Submit All · esc Back` on the last question) |

0.1.40 asked for `esc Skip` on the screen. That is the footer's end, which a narrow pane cuts
off: depending on the page the footer is 49 to 73 columns wide, so most phone-sized panes
never qualified. The footer's start, the heading, `Your answer:`, `enter Submit` and
`esc Back` were all checked intact at 48 columns, so since 0.1.41 the list page is known by
those and works in narrow panes, for 0.1.40's request without `index` too. `← Back` in a
list's footer is not `esc Back`.

**When it is offered.** The agent has `questions` from the hook's report on. Its `question`
(see the agent fields under [Agents](#agents)) appears when Antigravity's own OSC 7501
`blocked` has made the agent `waiting`. Since 0.1.41 it carries `count` and `step`, the
question the screen shows. For a call with several questions `step` is there only while the
page is provable; for a call with one question it is always there, as question 1:

```json
"question": {"id": "cd497527-e640-477f-904b-3d0e9842ba33", "answer": [], "options": 3,
             "count": 2,
             "step": {"index": 1, "multi": false, "options": 3,
                      "answer": ["option", "text", "skip"]}}
```

`step.answer` lists the ways that step can be answered now:

| step | `step.answer` |
|---|---|
| single-select | `"option"` when it has options; `"text"` when the Write-in line's number (options plus 1) is at most 9; `"skip"` |
| multi-select, every option line on screen with `[ ]` | `"options"` and `"skip"`. No `"text"`: Write-in on a multi-select page stays in the terminal |
| multi-select with a box already checked, or an option line off screen | `"skip"` only |
| multi-select whose page was not read yet (a one-question call, just offered) | `[]`, until the screen has settled |
| a question already answered from a client (the user went back to it with `←`) | `[]` |
| a question past the ones listed in `questions` (the fifth and later) | `[]` |
| a call without `steps`, unless it is one single-select question | `[]` |
| the page's lines do not fit the question (boxes on a single-select, none on a multi-select) | `[]` |
| several questions, and the page is not provable or the Write-in field is open | no `step` |

`question.answer` and `question.options` are what they were in 0.1.40 and speak of a call
with one single-select question only: for a call with several questions and for multi-select
`answer` stays `[]`, whatever `step` offers. The apps released before 0.1.41 read only that
key, and draw the first question's buttons whenever it is non-empty: with a non-empty
`answer` on a several-question call they would send answers for question 1 while another
page is up. So the step lives under its own key, and those apps stay view-only for these
calls.

**How a new step is noticed.** While an agent's question is offered, any output of the pane
marks its page to be read again. In its periodic tick the daemon reads the screen once that
output has rested for 80 ms (or after 300 ms at the latest, so an animating screen can't
starve it), and compares the page (which question, and its boxes) with the one it read
before. When it has changed (the picker moved on after an answer, the user pressed `←` or
opened Write-in in the terminal, a box was checked there), it sends an `agent` event whose
`from` equals the state, with the new `question`. The page is read the same way when the
question is first offered and after a serve restart or upgrade; which page was showing is
never stored. The same check is made again at the moment of sending (below), so an answer
never relies on that event being fresh. A change of `question` alone always arrives this
way: an `agent` event with `from` equal to the state.

A change of `step` alone (a page turned, a box toggled) is that `agent` event and nothing
else: no `pane` event is sent for it and no entry is added to the agent's history
(`agent.history` has no `update` per page). The pane's `agent` in `state.get` has the step as
last read.

A reading that offers less than the step clients have is not taken on one read's word: when
the screen shows no provable page, or the same question's multi-select page with an option
line missing, where the read before it gave a step, the daemon reads the screen once more
after another 80 ms of rest, and only when that read says the same does the `step` go (or
lose `"options"`). A frame caught half-drawn would otherwise take the step away and the next
read bring it back. Every other reading counts at once: the same question with a checked box
or with its boxes read in full, and another question whatever was read of its boxes. Its
heading proves the page turned, so the step clients had is over either way; a multi-select
page caught with an option line missing is then offered with `answer: ["skip"]`, and gains
`"options"` at the read that follows the rest of the frame. The check at the moment of
sending is not softened by this: it reads the screen as it is.

The order of the hook's report and the `blocked` does not matter. Usually the report comes
first and the `blocked` then offers `question`. An `ask_question` `PreToolUse` that arrives
while the agent already waits on its own `blocked` keeps that wait and offers `question`
with it, as an `agent` event whose `from` equals the state. And a `blocked` that the pane's
rise limit still holds (see "Rate limits" under
[Notifications from any program](#notifications-from-any-program)) is not dropped by
`ask_question`'s own `PreToolUse`: it is applied when the bucket refills and offers
`question` then. Any other hook report drops a held `blocked`, as before.

Antigravity 1.5.27 runs its `PreToolUse` hook before it draws the picker and waits for it (a
hook slowed by 1.5 s delayed the `blocked` by as much), so there the report comes first. The
other order is handled because nothing in the hook contract promises that.

The rule, since 0.1.41: a hook-reported Antigravity that waits on its own `blocked` keeps
that wait (`state`, `message` and `attention`) through a hook report with a `tool_event` and
no `prompt` that is either `ask_question`'s own `PreToolUse`, or another tool's `pre`, `post`
or `fail` while the agent holds `questions`. Before 0.1.41 both made the agent `running`, and
`question` was then not offered until the next `blocked`.

**What ends it.** `questions` and `question` are removed by:

- `ask_question`'s own `PostToolUse` (picked, skipped or failed), or a new `ask_question`
  call's `PreToolUse`, which replaces them with its own;
- any hook report that names no tool: the next model call, a new turn's prompt, the turn's
  end (`Stop`). Only a `waiting` report that names no tool keeps them, and Antigravity's
  hooks send none;
- Antigravity's own `working` or `idle` that ends the wait its `blocked` began;
- the agent going away (its process exits).

**Another tool's events do not end it.** Antigravity can call `ask_question` together with
other tools in one model turn. While the agent holds `questions`, a report with `tool_event`
`pre`, `post` or `fail` for a tool other than `ask_question` (and no `prompt`) leaves
`questions` and the stored `question` exactly as they were, the answers already sent included;
the agent's `tool` and `tool_input` become that tool's, so `tool` is not always
`ask_question` while `questions` is there. The picker is still up, and
`question_pending` (under `pane.keys`) still refuses text. When such a report comes after
Antigravity's `blocked`, the agent keeps the wait (since 0.1.41): it stays `waiting` with its
`message` and `attention`, and `question` stays offered (or stays gone, when a one-question
call's answer was already sent). When it comes before the `blocked`, it makes the agent `running` like any
hook report, and the `blocked` offers `question` as usual.
The question cannot outlive its turn: the next model call comes only after every tool call
of the turn has returned, and it, the turn's `Stop`, the next prompt and the process's exit
each remove it whatever came before.

A hook-reported agent's question, with its `steps` and which of its questions were answered,
is kept across serve restarts and in-place upgrades with the rest of the agent. A question
that 0.1.40 stored has no `steps`: after the upgrade it is offered as before when it is one
single-select question, and is view-only (`step.answer` is `[]`) when it has several
questions or is multi-select.

**`agent.answer {pane, question, index?, option | options | text | skip}`** returns `{}` once
the keys were written. `question` is the `id` from the agent's `question`. `index` is the
question of the call being answered, from 1: the `step.index` the client drew its buttons
from. It is required when `question.count` is more than 1 or the step is multi-select.
Without it the request is 0.1.40's and is taken as 0.1.40 took it: an answer to a call's
only, single-select question. Exactly one of:

- `option`: a number from 1, the option's place in `questions[index - 1].options` (and on
  the picker's page). Single-select only;
- `options`: a non-empty list of such numbers, each once, in any order. Multi-select only;
- `text`: a Write-in answer. Single-select only;
- `skip`: `true`. It skips that question only.

```json
{"id": 31, "method": "agent.answer", "params": {"pane": 7, "question": "cd497527-e640-477f-904b-3d0e9842ba33", "index": 1, "option": 2}}
{"id": 32, "method": "agent.answer", "params": {"pane": 7, "question": "cd497527-e640-477f-904b-3d0e9842ba33", "index": 2, "options": [1, 3]}}
```

**The guard.** Every check below is made under the pane's lock at the moment of sending, in
this order, and a failed check sends nothing:

1. `bad_request`: `pane` or `question` is missing, not exactly one of `option`, `options`,
   `text` and `skip` is given (a `null` field is one not given), `option` is not a
   non-negative integer, `options` is not a list of non-negative integers, `text` is not a
   string, `skip` is not `true`, or `index` is given and is not a non-negative integer.
2. `not_found`: no such pane, or it has exited or is closing.
3. `stale`: the pane's agent is not a hook-reported Antigravity, or `question` is not the id
   of the question it holds.
4. `bad_request`: `index` is 0 or more than the call's `count`.
5. `stale`: an answer was already sent for question `index` of this call (without `index`:
   for its question 1).
6. `not_showing`: Antigravity's `blocked` has arrived but is still held back by the pane's
   rate limit, so the picker may not be drawn.
7. `stale`: the agent is not `waiting` on its own `blocked` (not yet, or no longer).
8. `not_showing`: Antigravity is not the terminal's foreground program (the foreground process
   group must be the agent's own, named `agy` or `antigravity`).
9. `busy`, with or without `index`: input was written to the pane and its screen has not
   caught up with it. Input is anything any client sent to the pane (keys typed in the
   terminal as `INPUT` frames, `pane.input`, `pane.keys`, `pane.paste`, a mouse button's
   or the wheel's report while the program has mouse reporting on) and
   the keys of an earlier `agent.answer`; the two focus reports (`ESC[I`, `ESC[O`) and
   mouse motion reports, which a client sends by itself, are not (see "The race with a key
   typed in the terminal" below). The screen has caught up when the pane has produced
   output after the last such input and that output has rested for 80 ms (the same rest
   the step check waits for). A key Antigravity has no use for draws nothing, so 2 s after
   the last input the screen is taken as it stands, output or not. This check comes before
   anything is read from the screen: while it holds, the heading could be the page before
   the key, so neither `not_showing` nor the `stale` of another page is said. The pane's
   screen is read after it, for the checks below alone.
10. Without `index`:
   - `not_showing`: the screen does not show the list page under `Question 1/1:`. **That is
     what a request without `index` gets for a call with several questions**, whose heading
     is `Question i/N:`;
   - `unsupported`: the way is not in `question.answer` (a one-question multi-select, or
     Write-in with 9 or more options).
11. With `index`:
    - `unsupported`: the call has several questions and was reported without `steps`;
    - `not_showing`: the page is not provable (see "What is read from the screen": no list
      page, the Write-in field, a heading for another `count`);
    - `stale`: the page showing is not question `index`: the picker moved on, or the user
      went back in the terminal. The next `agent` event brings the step that is showing;
    - `not_showing`: for `options` on a multi-select step, a box is already checked or not
      every option line of the question is on the screen (`skip` still goes then);
    - `unsupported`: the way is not one the step takes: `option` or `text` on a multi-select
      step, `options` on a single-select one, Write-in with 9 or more options, a question
      past the ones listed in `questions`, a multi-select kept from 0.1.40 without `steps`,
      or a page whose lines do not fit the question.
12. `unsupported`: the answer can't be keyed: `option` or a number in `options` is 0, past
    the number of options or past 9; `options` is empty (send `skip`: Enter with no box
    checked would submit an empty answer) or names an option twice; `text` is empty or
    longer than 512 characters after cleaning, or is given while the application has
    bracketed paste (`?2004`) off.
13. `busy`: another `agent.answer` sent keys to this pane less than 500 ms ago.

After `busy` the same answer can be sent again 500 ms later: by then Antigravity has
usually redrawn (it took 26 to 34 ms after a key on the build machine), and the answer is
then judged against the page that is up (`stale` when the picker moved on: the next `agent`
event has the step). After a key that drew nothing it stays `busy` until 2 s after that
key. After any other refusal the answer should not be repeated as it is.

**The highlight does not matter.** Checked against agy 1.5.27: a digit acts on its own line
wherever the highlight is, and takes the highlight to that line. With the highlight on the
Write-in line (moved there with the arrow keys, or back from the Write-in field with
Escape) the footer reads `enter Write-in`, and it is the list page all the same:

- single-select: the digit `2` there selected option 2 at once and the picker moved on
  (`A1: Light`);
- multi-select, nothing checked: `2`, `4` and Enter as one write submitted exactly those
  (`A1: Swift, Python`): the first digit checks its box and moves the highlight to its
  line, where the footer reads `enter Submit` again, so the Enter that follows submits and
  does not open the Write-in field. The same on the last question of a call (`13`, Enter:
  `A2: Rust, Go`), and through `agent.answer {index: 1, options: [3, 1]}` (`A1: Rust, Go`).

So `"options"` is offered on a multi-select page with the highlight on the Write-in line
like on any other whose boxes are all there and empty.

**The keys**, exactly, as one write to the pane:

| answer | bytes |
|---|---|
| `option: N` | the digit key `N` (1 to 9) as `pane.keys` encodes it for the application's modes: the ASCII digit, or `ESC[<code>u` (`ESC[50u` for 2) under kitty "report all keys as escape codes". No Enter: the digit picks the line |
| `options: [..]` | the digit key of each number, once each, in ascending order whatever order they came in, then Enter, each key as `pane.keys` encodes it. `[3, 1]` is `13` and CR |
| `skip: true` | Escape as `pane.keys` encodes it for the application's modes (`ESC`, or `ESC[27u` under kitty "disambiguate") |
| `text` | the digit key of the Write-in line (the number of options plus 1), then the text wrapped in `ESC[200~`…`ESC[201~`, then Enter, each key as `pane.keys` encodes it. The text has bracketed-paste markers stripped, every control character turned into a space and its ends trimmed |

Nothing else is ever sent: no arrow keys, no Space, no retry, no second write. Antigravity
1.5.27 sets kitty flags 5 (disambiguate, alternate keys) and bracketed paste: there a digit
is its ASCII byte, Enter is CR and Escape is `ESC[27u`.

**The last step submits the call.** An `option`, `options`, `text` or `skip` for step
`count` of `count` ends the picker and hands every answer to the agent, the earlier ones as
they stand. There is no review page, so `agent.answer` has no `confirm` way, and a client
says on that step that its button submits all answers.

**Write-in needs bracketed paste.** Only the pasted form was checked against Antigravity
itself, so a `text` answer is never typed key by key: when the application has bracketed
paste off at the moment of sending, `text` is refused with `unsupported` and nothing is sent
(`option` and `skip` still go). `step.answer` cannot say this ahead of time: the pane's modes
are not part of the agent, and no `agent` event follows a change of mode. So `"text"` there
means "Write-in has a line a digit reaches", and a client must still handle `unsupported`
for it.

**One answer per question of a call.** The step is marked answered before the keys go, by
the call's id and the step's index, so whatever happens next no second answer is sent for
it: a second `agent.answer` with that `index` gets `stale`. That holds when the user goes
back to it with `←` in the terminal too: it shows as a `step` with `answer: []`. In the
terminal the user can still change it, as Antigravity allows until the last question is
submitted; from a client it was answered once. After the answer to a one-question call,
`question` leaves the agent (an `agent` event), as in 0.1.40. After an answer to one
question of several, `question` stays and `step` leaves it (the same `agent` event) until
the daemon has read the next page, which brings another `agent` event; after the last one
no page shows any more, and `question` stays without a `step` until the call's `PostToolUse`
removes it. `questions` stay until Antigravity says the call is over. If it asks again (a new call, with a new id), that one is offered
anew. A refusal marks nothing: the step stays to be answered.

**The log.** Each request is one line in the daemon's log, with who sent it:
`<client> answered pane 7 question <id> option 2`, or `<client> could not answer pane 7
question <id> skip: not_showing`. With `index` it reads `question <id> index 2 option 1`. A
multi-select answer is logged as how many options it has (`options (2)`) and a Write-in as
its length (`text (12 chars)`), never its text, and an id that is not a well-formed one is printed as `?`. The answer is
logged as the request was read (a `null` field is one not given, so `{option: 2, text: null}`
is `option 2`); a request that is not one answer is logged as `?`.

**The race with a key typed in the terminal.** The user can press a key in the terminal
(answer, go back, open Write-in) a moment before a client's answer arrives. Between that
key reaching Antigravity and its redraw reaching the daemon the screen still shows the page
before the key, and an answer checked against it would land on whatever Antigravity shows
next: a digit picking a line of the next question (and, on the last question, submitting
the call), or typed into the Write-in field. Every key into a pane goes through the daemon,
so it knows when one is unanswered by the screen: from any input written to the pane until
the pane's output has followed it and rested for 80 ms, `agent.answer` is refused with
`busy` and reads nothing (check 9).

Input here is what the program can act on. A client's focus reports (`ESC[I`, `ESC[O`) are
not, and neither is mouse motion (a report with 32 added to its button, with or without a
button held): with any-motion reporting on, a pointer drifting over the Pane on its way to
an answer button writes a report per cell, and would make every answer `busy`. A mouse
button's press or release, and the wheel, count while the pane's program has mouse
reporting on (mode 1000, 1002 or 1003), and not at all while it has not.

What bounds the wait is a key that draws nothing: Antigravity ignores a letter or a digit
past the lines on its list page and sends no output at all (measured on 1.5.27), so after 2
s without output the screen is taken as it stands. What is left is therefore a key that
Antigravity does act on and takes more than 2 s to draw anything for; and output that
followed the key without being its redraw (none was seen on the picker, which is still
between keys) while the real redraw comes more than 80 ms later. Everything else fails
closed. A client retries only after `busy`, and never on its own after anything else.

**View-only.** These are shown and not answered from a client; the user answers in the
terminal. Each is a missing `step`, a `step` with `answer: []`, or a way missing from
`step.answer`:

- the page can't be told from the screen (the list scrolled off a short pane, another
  program's output over it, a heading that does not match the call), or the Write-in field
  is open: no `step` for a call with several questions, and `not_showing` at the moment of
  sending for any call. Nothing but the screen says which question is up, so there is nothing
  to send keys by;
- a question already answered from a client, when the user goes back to it: `answer: []`.
  One answer per question is the rule that keeps a repeated tap from landing on the next
  page;
- a multi-select question with a box already checked in the terminal, or with an option
  line off screen: only `"skip"`. A digit toggles, so the keys for "these options" are right
  only when every box is known to be empty;
- Write-in on a multi-select question: never offered. It was checked against agy only
  together with a checked option, never as the only answer;
- a multi-select answer with no option: refused (`unsupported`). Enter with nothing checked
  submits an empty answer, which is not a skip; `skip` is offered for that;
- options past the 9th: a single digit can't reach them (`unsupported`). Options 7 to 9 can
  be picked by number, but their labels are not in `questions` (the list is capped at 6;
  `step.options` says how many there are);
- Write-in when there are 9 or more options: its line would be 10 or more, so no `"text"`;
- questions past the fourth: `questions` lists 4, so a client has nothing to draw for the
  fifth and later: `answer: []`;
- a call of more than 16 questions (the hook reports no `steps` for it), and a question held
  across the upgrade from 0.1.40 that has several questions or is multi-select:
  `answer: []`;
- a question whose call the hook could not name, or where some option of any of its
  questions was unusable and dropped (its listed options would not line up with the
  picker's lines): there is no `question` at all.

**`pane.keys` while the agent has `questions`.** A non-empty `text` is refused with
`question_pending`, whatever the agent's state and whether or not it has a `question`; see
`pane.keys` under [Commands](#commands), which also lists every request that can type into a
pane and whether it is checked. Together with the rule above this is the whole promise:
while an Antigravity agent holds `questions`, no reply text from a client reaches its picker,
and button N is line N of the page that is showing or there is no button to press.

**Without the hooks** nothing changes: OSC 7501's `blocked` carries only the first question's
text, so the agent waits with that text as its `message`, with no `questions`, no `question`,
and `agent.answer` answers `stale`.

**Checked against agy 1.5.27**, in a hand run with its hooks installed and every hook
payload and screen captured:

- calls of one, two, three and four questions, with a multi-select question first, in the
  middle and last, each answered through to its `PostToolUse`;
- no hook and no OSC 7501 between the questions of a call;
- a digit on a single-select page picks and moves on; digits then Enter on a multi-select
  page submit exactly those options; Escape skips one question and the rest are still asked;
  the last question's answer or skip submits the call, with no page after it;
- Write-in on a single-select page of a call with several questions; Write-in on a
  multi-select page together with a checked option;
- Enter on a multi-select page with nothing checked submits an empty answer;
- `←` back to an answered question shows its answer, which can be changed there;
- the heading, the footer's start and the Write-in field's lines at 48 columns;
- answered through `agent.answer` alone, with this build: a single-select then a
  multi-select question (`A1: Light`, `A2: Swift, Python` in the `PostToolUse`), the same in
  a 48-column pane, a one-question multi-select, a Write-in on question 1 of 2 with a skip
  on question 2, and a three-question call whose first question was answered in the
  terminal (the step moved to 2 by the `agent` event alone);
- about 40 ms from a key to the redrawn page (26, 29 and 34 ms in a later run);
- with the highlight on the Write-in line, digits act on their own lines (see "The highlight
  does not matter" above);
- a key the list page has no use for (`x`, space on a single-select, Tab, `9` with four
  lines, `←` on question 1) produced no output at all.

Not checked: a multi-select Write-in as the only answer; a question with more than 9
options, or a call with more than 4 questions, in the picker itself; a list longer than the
pane is tall; any Antigravity version other than 1.5.27. Where the screen does not match
what was seen there, the page is not provable and the question is view-only.

### Agent history

`agent.history {pane}` returns what the pane's agents did, oldest first: at most the last 200
entries per pane (`max`), kept across serve restarts and upgrades like the agent's mute (in the
holder's pane state), and gone with the pane.

```json
{"pane": 7, "max": 200, "entries": [
  {"at": 1761512345.5, "event": "state", "kind": "claude", "state": "waiting", "from": "running",
   "message": "Allow rm -rf build?", "session": "6c1f…", "pid": 4242, "source": "hook",
   "guess": false, "attention": true, "muted": false},
  {"at": 1761512351.0, "event": "attention", "kind": "claude", "state": "waiting", "from": "waiting",
   "message": "Allow rm -rf build?", "session": "6c1f…", "pid": 4242, "source": "hook",
   "guess": false, "attention": false, "muted": false},
  {"at": 1761512360.2, "event": "gone", "kind": "claude", "state": null, "from": "done", …}
]}
```

- Each entry is the agent as it was after the change, with the agent fields as in the `agent`
  object, plus `at` (unix seconds), `from` (the state before), `pid` and `event`. `event` is one
  of `state` (a new state, including an agent's arrival), `attention` (raised or cleared in the
  same state, e.g. `agent.ack`), `update` (another field changed: message, session, source),
  `mute`, `unmute`, and `gone` (the agent left; `state` is null).
- Since 0.1.40 an entry also has the agent's `idle` and `plain_text`, each **left out when
  false**, as on the agent: `idle: true` when the agent was idle after the change (a `done`
  entry with it is not a finished turn; a `gone` entry never has it), and `plain_text: true`
  when `message` is the pane's output and is drawn as typed (a `gone` entry never has it
  either: its `message` is null). Either one changing is a new
  entry. On older daemons, and in entries recorded before the upgrade, neither key is there:
  draw the text plain when `plain_text == true || source == "osc"`, as for the agent.
- An entry is only added when something other than `at` and `event` differs from the last one.
  Detection's output-only guesses (`guess`, see above) are logged when a detected agent appears,
  not each time they flip.
- `message` is cut to 300 characters.
- Filters: `since` (only entries with `at` greater than it, to fetch what's new), `session` (one
  agent's entries), `limit` (the newest that many).
- Live updates come from the `agent` events, as before; history is for what happened while a
  client wasn't watching. Feature flag: `agent.history`.

## Pane data

### seq

Every pane has a byte counter. `seq` is the number of bytes the pane has output since it was
spawned, so an OUTPUT frame with `seq = s` carrying `n` bytes covers `[s, s+n)`. After processing
that frame the client "has up to `s+n`". A SNAPSHOT with `seq = s` is the terminal state after
exactly `s` bytes.

### Subscribing

```json
→ {"id": 5, "method": "pane.subscribe",
   "params": {"pane": 3, "have_seq": 183000, "scrollback": 1000, "viewport": {"cols": 120, "rows": 40}}}
← {"id": 5, "result": {"mode": "replay", "seq": 183000, "cols": 120, "rows": 40}}
← OUTPUT pane=3 seq=183000 (230 bytes)
← OUTPUT ... (live from here)
```

The daemon picks one of three modes, and the reply always comes before the pane's first frame:

- `live`: `have_seq` equals the pane's current seq. No catch-up is needed and live OUTPUT
  follows.
- `replay`: the daemon still buffers everything after `have_seq`, and the gap is at most
  `limits.replay_limit_bytes` (default **2 MiB**, configurable in `config.toml` under `[limits]`,
  `0..=4 MiB` capped at the 4 MiB holder ring). OUTPUT frames starting at `have_seq` follow, then
  live output.
- `snapshot`: there is no `have_seq`, the bytes are no longer buffered, the gap is larger, or
  `have_seq` is in the future (stale cache). One SNAPSHOT (type `4`) — or `SNAPSHOT_ZSTD` (type
  `6`) when the client opted into `"snapshot.zstd"` in `hello.features` and zstd compression
  shrinks the payload — follows at the current seq, then live OUTPUT from that seq. Clients
  advertising `"snapshot.zstd"` must accept both types `4` and `6` and enforce bounded streaming
  decompression `<= 16 MiB` (`MAX_FRAME`, window log `<= 24`).

`seq` in the reply is where the stream continues from, and `cols`/`rows` is the pane's current
size. The default `scrollback` is 1000 lines of history in a snapshot (0 means none, and the cap is
the pane's `scrollback_lines`, 2000 by default; clients keep deeper history themselves while
connected). A connection whose
queue is already full when it subscribes (a reconnect resubscribing many panes) gets the reply
with mode `snapshot` at once, and the snapshot after `pane.resync` once its queue has drained.

Subscribing again to a pane that is already subscribed restarts its stream the same way, which is
how a client asks for a fresh snapshot.

### Snapshot contents

A SNAPSHOT body is a VT byte stream (xterm-compatible escape sequences, UTF-8). To apply it,
**resize the local terminal to the frame's `cols`×`rows`, then feed it the bytes.** The stream
starts with a full reset (`ESC c`, `CSI H`, `CSI 2 J`, `CSI 3 J`), so earlier state doesn't
matter. It then recreates the following, in this order:

1. palette overrides (OSC 4/10/11/12)
2. scrollback (up to `scrollback` lines) and the primary screen, with all SGR attributes (bold,
   dim, italic, underline styles, inverse, hidden, strikethrough, 16/256/RGB colors, underline
   color), wide and combining characters, soft wraps, and OSC 8 hyperlinks
3. if the alternate screen is active: the primary cursor, then `CSI ?1049h` and the alternate
   screen's contents
4. the saved cursor (DECSC)
5. modes: DECCKM (`?1`), keypad (`ESC =`), mouse reporting (`?1000/1002/1003/1005/1006`), focus
   events (`?1004`), bracketed paste (`?2004`), alternate scroll (`?1007`), cursor visibility
   (`?25`), LNM, kitty keyboard flags
6. cursor style (DECSCUSR) and the window title (OSC 2)
7. scroll region (DECSTBM), origin mode (`?6`), cursor position (including a pending wrap at the
   right margin), current SGR pen and hyperlink, autowrap off (`?7l`) and insert mode (`CSI 4 h`)
   when set

Not carried: G0–G3 charset designations, custom tab stops and the title stack. Applications
rarely depend on these across a reattach.

Known issue (TODO): randomized testing found one rare case where a wide character that an
insert-character (ICH) pushed toward the right margin does not round-trip. Its row can come back
misaligned. About 1 in 100k random sequences hits it, and no real application has been seen to.
It is tracked in `clothod/crates/vt` (`randomized_roundtrips`, seed 7).

### Searching scrollback

`pane.search {pane, query}` searches the daemon's copy of the pane, scrollback and screen, from
the newest line up.

```json
→ {"id": 9, "method": "pane.search", "params": {"pane": 7, "query": "error", "limit": 2}}
← {"id": 9, "result": {"seq": 183230, "cols": 120, "rows": 40, "history": 2000, "matches": [
    {"start": {"line": 31, "col": 4}, "end": {"line": 31, "col": 8}, "text": "Error",
     "line_text": "npm Error: missing script"},
    {"start": {"line": -12, "col": 0}, "end": {"line": -12, "col": 4}, "text": "error",
     "line_text": "error[E0308]: mismatched types"}],
   "next": {"line": -12, "col": 0}}}
```

- **Positions** are the coordinates of a snapshot taken at `seq`. `line` 0 is the screen's top
  row, `rows - 1` its bottom, and negative lines are scrollback (-1 the newest, `-history` the
  oldest the daemon keeps). `col` counts cells, so a wide character takes two. `start` and `end`
  are both inclusive. A client that has applied output up to `seq` at the same `cols` has the same
  layout, and its own deeper history continues upward from `-history`. Once more output arrives
  the lines move up, so search again after a new `seq` rather than reusing old positions.
- **Lines:** a match lies within one logical line: soft-wrapped rows joined, trailing blanks
  dropped. So `^` and `$` are the ends of the text on that line, and a match may start on one
  row and end on the next (`end.line` = `start.line + 1`). `line_text` is the whole logical line
  (at most 512 characters) and `text` the match (at most 256).
- **Matching:** literal by default, case-insensitive unless `case_sensitive: true`. With `regex:
  true`, `query` is a Rust regex (the `regex` crate's syntax), e.g. `^error\[E[0-9]+\]`. An
  invalid regex, an empty query or one over 1000 characters is `bad_request`. Empty matches are
  skipped.
- **Paging:** at most `limit` matches (default 100, at most 1000). If there may be more, `next`
  is set: pass it as `before` to continue (only matches starting before it are returned), while
  `seq` hasn't changed. `next` is null when the search reached the oldest line. A search also
  stops after 200 ms with a `next`, since the pane's output waits while it runs. Measured: a
  full scan of 50,000 scrollback rows at 120 columns takes 56 ms (release build, the Linux x86_64 dev box), and a
  page of 100 matches near the bottom 0.6 ms.
- It searches what the daemon keeps (`history` lines: the pane's `scrollback_lines`). Clients
  with deeper local history search the rest themselves. Feature flag: `pane.search`.

### Output

OUTPUT frames for a subscribed pane arrive in seq order with no gaps. If a client stops reading
and the daemon's queue for it fills up (about 8 MiB), the daemon stops sending that pane's output.
Once the queue drains, it sends `{"event": "pane.resync", "data": {"pane": 3}}` and then a fresh
SNAPSHOT, and the stream continues from there. The connection is never dropped for being slow.

When a pane exits, its subscribers get the remaining output, then a `pane` event with `exited`
set. The subscription ends when the pane is removed.

### Terminal replies

The daemon's own terminal emulator answers the application's queries: DA, DSR/cursor position,
OSC 10/11 color queries, XTWINOPS size and so on. That way apps get exactly one answer even when
no client or several clients are attached. **Clients must not forward their emulator's
auto-generated responses as input.** Send only user input such as keys, paste, and mouse and focus
reports. (With SwiftTerm, that means filtering what the terminal delegate's `send` emits for
query responses.)

Color queries (OSC 10/11/12, and OSC 4 for entries the application hasn't set) are answered from
the colors of the client the user is using the pane from, if it sent any (see
[Client colors](#client-colors)), and otherwise from xterm's palette with a dark background:
foreground `#d8d8d8`, background `#1e1e1e`.

#### Client colors

Feature flag: `client.colors` in `hello.features`. A client tells the daemon its terminal colors
so that applications that ask for them (Claude Code's "auto" theme asks for the background) see
the ones the user sees, light or dark. Send them only to a daemon that lists the flag.

```json
→ {"id": 2, "method": "client.colors", "params": {"colors": {
     "foreground": "#1d1d1f", "background": "#ffffff", "cursor": "#0a84ff",
     "ansi": ["#000000", "#c41a16", …16 colors]}}}
← {"id": 2, "result": {}}
```

- `colors` can also go in `hello`'s params. `client.colors` replaces them (send it whenever the
  appearance changes, e.g. light to dark), and `{"colors": null}` clears them.
- `foreground` and `background` are required. `cursor` is optional (default: the foreground),
  and so is `ansi`, which must then hold exactly 16 colors, for ANSI 0–15 (default: xterm's).
  Each color is `#rrggbb` (hex digits in either case). Anything else, or another key, is
  `bad_request`.
- Which client's colors a pane uses: the connected client that last typed in the pane (keys,
  paste, mouse and focus reports: INPUT frames, `pane.input`, `pane.keys`) or subscribed to it,
  if that client sent colors. Otherwise the connected client that sent colors most recently.
  Otherwise the defaults above. A client's colors go when it disconnects.
- Answers: OSC 10, 11 and 12 report `foreground`, `background` and `cursor`. OSC 4 reports
  `ansi` for 0–15; 16–255 keep xterm's color cube and grays. Colors the application set itself
  (OSC 4/10/11/12) are reported as it set them.
- Dark or light: the colors are dark when the background's relative luminance is under 0.5
  (none count as dark). `CSI ? 996 n` gets `CSI ? 997 ; 1 n` (dark) or `CSI ? 997 ; 2 n`
  (light). Applications that turn on mode 2031 (`CSI ? 2031 h`; DECRQM `CSI ? 2031 $ p` reports
  it) get that report, unasked, whenever their pane's colors switch between dark and light: new
  colors from the client using it, another client taking it over, or that client leaving.
- Nothing else changes: snapshots and the screen state don't depend on client colors.

### Clipboard (OSC 52)

Feature flag: `pane.clipboard` in `hello.features`. Terminal apps such as Claude Code, Codex,
vim and tmux copy by writing `ESC ] 52 ; <target> ; <base64> BEL` (or `ESC \` instead of BEL).
The daemon's terminal decodes that and sends every subscriber of the pane:

```json
← {"event": "pane.clipboard", "data": {"pane": 3, "target": "clipboard", "text": "héllo\n"}}
```

- `text` is the decoded text (UTF-8, as a JSON string). Payloads that aren't valid base64 or
  don't decode to UTF-8 are ignored, and so are empty copies.
- `target` is `"clipboard"` for target `c` or an empty target, and `"selection"` for `p` or `s`
  (X11 primary selection). A client without a primary selection can ignore `"selection"`, or treat
  it as the clipboard. Claude Code and Codex use `c`.
- Only live output copies. A replayed stream (`pane.subscribe` in `replay` mode, or a SNAPSHOT)
  never repeats a copy, and neither does a daemon restart replaying buffered output.
- The event comes just before the OUTPUT frame that carried the sequence. It goes out even while
  the client is lagging behind on the pane's output.
- **Size cap: 1 MiB (1048576 bytes) of decoded text.** A bigger copy is dropped whole, not
  truncated, and the daemon logs it. That's about 1.4 MB of base64 in the sequence.
- **Clipboard reads are never answered.** The query form (`ESC ] 52 ; c ; ? BEL`) gets no reply
  from the daemon, because a pane must never be able to read the user's clipboard. Clients must not
  answer it either.
- OUTPUT still carries the raw OSC 52 bytes, because the stream is exact. **A client must not act
  on OSC 52 that its own emulator sees in OUTPUT or a SNAPSHOT** (with SwiftTerm, make the
  `clipboardCopy` delegate a no-op). The emulator would otherwise copy twice, and copy again when
  it replays a stream. Use only `pane.clipboard`. Against a daemon without the feature, a client
  can fall back to its emulator's handling.
- Which client copies is the client's call. Every attached client gets the event: for example,
  the Mac app sets the pasteboard, and the iOS app does so only while it is in the foreground.

## Files

Status: **implemented** in clothod 0.1.3 (2026-10-27), from draft 2, which folded in the reviews
from mac-d8, ios-c2 and clotho-f5. Feature flag: `fs` in `hello.features`.

File access on the daemon's machine, for file browsers and transfers. It replaces running
scripts and rsync over SSH, and it works the same locally, through `clothod bridge` and from
iOS. The daemon acts as the user it runs as, with the rights an SSH login has.

### Paths

- Paths are absolute (`/home/me/x`), or start with `~` followed by nothing or `/`. That means
  `~` and `~/notes` are accepted, but `~bob/notes` and relative paths are `bad_request`.
  `hello.machine.home` is the expanded home, for breadcrumbs.
- Paths are byte strings on the machine. clothod passes names through unchanged and doesn't
  normalize them; macOS often returns NFD, and clients normalize only for display.
- A name that isn't valid UTF-8 (possible on Linux) is shown lossily in `name` and `path`, and
  the entry also carries `path_raw`: the exact path bytes, base64. Every path parameter has a
  `_raw` twin (`path_raw`, `from_raw`, `to_raw`) that takes those bytes. Send it back for such
  entries. One odd name never breaks a listing.

### Entries

```json
{"name": "notes.md", "path": "/home/me/notes.md", "type": "file", "link": false, "target": null,
 "size": 1234, "mtime": 1761512345.5, "mtime_ns": "1761512345500000000", "mode": 420, "hidden": false}
```

| field | |
|---|---|
| `type` | `"file"`, `"dir"` or `"other"` (sockets, devices, FIFOs, and links whose target is missing). For a symlink this is the type of what it points to, so a link to a directory lists and navigates as a directory |
| `link` | the entry is a symlink; `target` holds the link text (else `null`) |
| `size`, `mode` | of the target for links; `mode` is the permission bits as an integer (`0o644` = 420) |
| `mtime` | unix seconds as a float, for display |
| `mtime_ns` | unix nanoseconds as a decimal string. **Compare and send this one** (`expect_mtime_ns`, `mtime_ns` on writes): floats can't hold nanoseconds exactly |
| `hidden` | the name starts with `.` |
| `path_raw` | only when the path isn't valid UTF-8 (above) |
| `text` | `fs.stat` only: true if the first 8 KiB contain no NUL byte (open as text) |

### Metadata methods

| method | params | result |
|---|---|---|
| `fs.stat` | `path` | an entry (with `text` for files) |
| `fs.list` | `path`, `hidden?` (default true), `limit?` (default 1000, max 10000), `cursor?` | `{"dir": <entry of the directory itself>, "entries": [..], "next": <cursor or null>}` |
| `fs.mkdir` | `path`, `parents?` (default false) | the new directory's entry |
| `fs.setattr` | `path`, `mtime_ns?`, `mode?` | the updated entry (to restore folder times after a tree copy) |
| `fs.rename` | `from`, `to`, `overwrite?` (default false) | the entry at `to`. Atomic within one filesystem; across filesystems it is `cross_device` |
| `fs.remove` | `path`, `recursive?` (default false) | `{}`. A non-empty directory needs `recursive`, and symlinks are removed, not followed |
| `fs.statfs` | `path` | `{"total", "free", "available"}` in bytes, for the filesystem holding `path` (pre-upload checks) |

**Listing large directories:**

- `fs.list` returns entries sorted by name bytes, at most `limit` per call.
- When there are more, `next` is an opaque cursor. Pass it back as `cursor` to get the next
  page. The order is stable, and entries added or removed meanwhile show up or vanish without
  pages repeating.
- `dir` (with `mtime_ns`) lets a client poll cheaply: if the directory's `mtime_ns` hasn't
  changed, its list hasn't either. That covers the gap until `fs.watch` exists.

### Transfers

Contents move as **streams**: a `stream` id the daemon assigns, carried in FILE_DATA frames:

```
FILE_DATA:  u64 stream | u64 offset | u8 flags | bytes...      flags: 1 = FIN (last frame)
```

- `offset` is the position of the first byte in the file. An empty frame with FIN ends a stream.
- **Chunk size** is the client's choice: `chunk` in `fs.read`/`fs.write`, 4 KiB–1 MiB, default
  256 KiB. Use small chunks on slow links: one frame on the wire delays everything behind it.
- **Priority:** the daemon sends replies, events, OUTPUT and SNAPSHOT frames ahead of queued
  FILE_DATA, so terminals stay responsive during transfers. A client sending large writes should
  do the same for its own INPUT.
- **Flow control** is credit based, so nobody buffers without bound. The receiver grants a
  `window` (default 4 MiB; the client sets it for both directions), and the sender may send up to
  `acked + window`. The receiver slides the window with `fs.ack {stream, offset}` (consumed up
  to `offset`). A client sends `fs.ack` **without an `id`**, so it is fire and forget, with no
  reply. Acking about every quarter window keeps the stream moving.
- **How streams end:**
  - A read ends with its FIN frame (empty, at the end offset), or with `fs.error`, or with
    `fs.done {cancelled: true}` after `fs.cancel`. A read never gets an `fs.done` otherwise.
  - A write ends only with `fs.done` (success, with the entry, or cancelled) or `fs.error`. The
    daemon never sends FIN.
  - A read's FILE_DATA never arrives before the `fs.read` reply.
- A connection may have 16 streams open; more is `too_many_streams`. Frames fit easily within
  the 16 MiB frame limit.

**Reading:**

```json
→ {"id": 9, "method": "fs.read", "params": {"path": "~/big.iso", "offset": 0, "length": null,
    "chunk": 262144, "window": 4194304, "expect_size": null, "expect_mtime_ns": null}}
← {"id": 9, "result": {"stream": 3, "size": 734003200, "mtime_ns": "1761512345500000000", "offset": 0}}
← FILE_DATA stream=3 offset=0 … (up to the window)
→ {"id": 10, "method": "fs.ack", "params": {"stream": 3, "offset": 4194304}}
← … ← FILE_DATA stream=3 offset=734003200 flags=FIN (empty)
```

- `offset` and `length` (null means to the end) select a range: previews (cap it client-side) and
  resuming a download.
- **Resuming safely:** send the `size` and `mtime_ns` of the first attempt as `expect_size` and
  `expect_mtime_ns`. If the file differs, the read fails with `changed` instead of splicing two
  versions.
- The file is checked again at the end. If it changed during the stream, the stream ends with
  `fs.error` `changed`.

**Writing:**

```json
→ {"id": 11, "method": "fs.write", "params": {"path": "~/upload.bin", "size": 52428800,
    "overwrite": true, "expect_mtime_ns": null, "mode": null, "mtime_ns": "1761400000000000000",
    "upload_id": "8f3c…", "source": "52428800:1761400000", "chunk": 262144, "window": 4194304}}
← {"id": 11, "result": {"stream": 4, "offset": 0, "window": 4194304}}
→ FILE_DATA stream=4 offset=0 … (up to the window)
← {"event": "fs.ack", "data": {"stream": 4, "offset": 4194304}}
→ … → FILE_DATA stream=4 offset=52428800 flags=FIN (empty)
← {"event": "fs.done", "data": {"stream": 4, "entry": {…}}}
```

- **Atomic:** the bytes go to a hidden temp file next to the target (`.<name>.clotho-part-<tag>`).
  It is created exclusively, mode 0600, and never through a symlink: until the write completes,
  only the user can read it, even in a shared directory. After FIN it is fsynced, `size` (if
  given) is checked, the final mode and `mtime_ns` are applied, and it is renamed over the target.
  Readers never see a partial file.
- **Symlinks:** writing to a path that is a symlink writes to the file it points to (the temp file
  goes next to the link's target), so links survive edits. A dangling link is `not_found`.
- **Conflicts:** `overwrite` defaults to false, so an existing target is `exists` unless
  `overwrite: true` is given. With `expect_mtime_ns`,
  the target must still have that mtime when the write completes (else `conflict`), for safe
  edit-and-save.
- **Mode:** `mode` sets the new file's permission bits (keep an upload's executable bit). By
  default a replaced file keeps its old mode, and a new file gets 0644 less the umask.
- **Mtime:** `mtime_ns` sets the final file's modification time (copies keep their times).
  Without it, it's the time of the write.
- **Resume:** with a client-chosen `upload_id`, the part file is named after the upload and a
  hash of `source` (any string identifying the local data, for example `size:mtime`):
  `.<name>.clotho-part-<upload_id>-<12 hex digits>`. It is kept whenever such a write doesn't
  finish (`fs.cancel`, a dropped connection, `window_exceeded`). A later write with the same
  `upload_id`, path and `source` continues where the part file ends: the reply's `offset`. If
  `source` differs, it's a different part file and the write starts at 0. Without `upload_id`,
  every write starts at 0 and nothing is kept.
  - Resume needs nothing but the part file, so it works after a serve restart, an upgrade, or
    the end of the instance that started the upload (a private instance's state dies with it).
    Since 0.1.11; 0.1.10 and earlier kept a registry in the instance's state dir, and their part
    files don't resume after an upgrade (they are swept like any other).
  - Parts nobody resumes are deleted 24 h after their last write, by the next write into the
    same directory (at most one sweep per directory an hour).
  - **Taking over:** if a write of the same part is still open, on this or another connection,
    the new write takes it over and the old stream ends with `fs.error` `superseded`. A
    connection that went half-open (the link died and nothing told the daemon) never holds a
    resume up. The client should still close the old connection.

**Ending a stream early:**

- `fs.cancel {stream}` from the client stops a read or abandons a write. The daemon confirms with
  `fs.done {stream, cancelled: true}`.
- A failure mid-stream is `{"event": "fs.error", "data": {"stream", "code", "message"}}`. The
  stream is over and FILE_DATA for it is ignored.
- A dropped connection cancels its streams (keeping part files, as above).
- A write whose data runs more than two windows ahead of what reached the disk ends with
  `fs.error` `window_exceeded`; a client that keeps to its window never sees it.
- **Liveness:** during a write the daemon sends `fs.ack` every quarter window that reaches the
  disk. A dead link shows up as no acks while data is outstanding, but a wedged SSH multiplexer
  can keep a dead connection looking open for minutes. Clients should also `ping` (replies go out
  ahead of file data) every 15 s and drop the connection after 30 s without a reply, then resume
  on a fresh one.
- `fs.done`, `fs.error` and `fs.ack` (from the daemon) go to the connection that owns the stream,
  whether or not it subscribed to events.

### Directories

There is no recursive transfer call. Clients walk trees themselves:

1. List each directory (`fs.list`, with paging).
2. Create the directories (`fs.mkdir`).
3. Transfer the files with `fs.read`/`fs.write`, **at most 4 concurrent streams per tree** (and
   fewer on slow links).
4. Restore the directories' `mtime_ns` with `fs.setattr` last, since writing into a directory
   changes its mtime.

Recursive deletes are one `fs.remove {recursive: true}`. ClothoKit's transfer engine does this
for both apps, so they behave the same.

### Errors

`fs.*` failures use the usual error object, with these codes: `not_found`, `exists`,
`permission_denied`, `not_a_directory`, `is_a_directory`, `not_empty`, `cross_device`,
`no_space`, `read_only`, `conflict`, `changed`, `too_many_streams`, `bad_request`, and `io_error`
(anything else, with the OS message). Stream-only codes (in `fs.error`): `superseded` and
`window_exceeded` (both since 0.1.11).

### Later

`fs.copy` (server-side copy with progress, v1.1), `trash: true` on `fs.remove` (macOS Trash, XDG
trash), `fs.watch` and checksums. Each will be additive.

## Resize

A PTY has one size, but several clients may show a pane. The rules:

- A client gives the size it can show a pane at as its viewport, either in `pane.subscribe`
  (`viewport`) or later with `pane.viewport`.
- **The pane takes the viewport of the client that focused it most recently** (since 0.1.28,
  feature `pane.focus`). A client focuses a pane in two ways:
  - `pane.focus {pane}` when the user brings it to the front (opens it, taps or clicks into it,
    switches to its tab). The client's viewport from `pane.subscribe` or `pane.viewport` becomes the
    size now. Reply: `{"cols", "rows"}`, the size after it. A client must be subscribed
    (`bad_request` otherwise; an unknown pane is `not_found`). A client that gave no viewport yet
    still takes the size: its next `pane.viewport` sets it.
  - `pane.subscribe` with a `viewport`, always. Clients that never send `pane.focus` keep working.
- Input (INPUT frames, `pane.input`) never picks the size. Focus and mouse reports are input, so a
  hover on one device can't take the size from another.
- `pane.viewport` from the client that owns the size resizes (a window resize, a rotation). From any
  other client it only records that client's viewport, used when it next focuses. If the owner no
  longer shows the pane (it unsubscribed or went away), the next `pane.viewport` takes the size.
- `pane.resize` sets the size directly, for a client that wants to force it. It doesn't change who
  owns the size.
- Before 0.1.28 the client that sent input most recently owned the size, and until anyone typed the
  most recent subscriber with a viewport did.
- A `viewport` in `pane.subscribe` that changes the size is applied before the reply. The reply's
  `cols`/`rows` (and the SNAPSHOT) already reflect it, so the subscribing client gets no
  `pane.resized` for it. Other subscribers do.
- When the size changes, every subscriber of the pane gets
  `{"event": "pane.resized", "data": {"pane", "cols", "rows", "seq"}}` placed in its stream
  exactly where the resize happened. Bytes after it were produced at the new size. All event
  subscribers also get the `pane` event.
- A client whose viewport is larger or smaller than the pane's size letterboxes or scales. It must
  not resize its local terminal to anything except the pane's size.

## Versioning notes for implementers

- Ignore unknown JSON fields, unknown events and unknown frame types.
- `protocol` goes up only for breaking changes.
- The daemon may add fields to the model (for example `agent` status on panes) without a version
  bump.

### What changes for clients in 0.1.33

Everything here is behind a feature in `hello`'s `features`. `protocol` did not change, and a
client that knows none of it keeps working against 0.1.33.

- **More agent kinds** (`agent.kinds`). An agent's `kind` may also be `opencode`, `gemini`,
  `copilot`, `aider`, `amp`, `cursor`, or any name a reporter chose (lowercase, 1 to 32 of
  `a-z 0-9 . _ -`). Show a kind you have no name for as its own text with a generic icon;
  never hide the agent or fail on it. Only `claude` agents have `requests`.
  [Agents](#agents) has the table.
- **`source: "osc"`** (`agent.osc`). A third value beside `hook` and `detected`: any program
  in the pane sent a terminal notification or a status. Treat it like any agent: notify and
  badge on `attention`, word it by `needs_user`, acknowledge with `agent.ack`. Its `message`
  and `summary` are plain text from the pane's output: no Markdown, no links. A client that
  answers terminal queries itself must not answer `OSC 7501 ; ?`. See
  [Notifications from any program](#notifications-from-any-program).
- **`agent.ack` may leave the agent in place.** On a pane-bound agent (every `osc` agent, and a
  script's `clothod report`) the ack removes the agent when its program is gone, and leaves
  it with `attention` false while that program still runs. Show what the events after the
  ack carry; don't remove the row yourself, and don't assume `null`. See [Agents](#agents),
  Clearing.
- **`progress` on a pane** (`pane.progress`). `null`, or `{"state", "percent"}`. Draw it (a bar
  or ring on the pane's Tab, and on the agent's row when the pane has an agent). It is not an
  agent and never an alert, and arrives in `pane` events at most once a second. See the pane
  fields under [Model](#model).
- **The change token** (`git.changes.token`). `changes.token` in a pane's `git`, and `token` in
  the `git.changes` reply. With the feature, stop refreshing `git.changes` and `git.diff` on a
  timer: hold the token of what is shown and reload when a `pane` event brings another. See
  [Changes](#changes), "The change token".
- **`needs_user` on `agent.report`**, and `clothod report --needs-user yes|no`. For reporters,
  not for apps: it fixes whether a `done` shows as "Needs you" or "Done". Apps read the agent's
  `needs_user` as before.
- **Push records.** `tb` is always there and is the Tab's title as the apps show it (before,
  only a name the user gave the Tab), and `k` may be any kind name. A phone that builds its
  title from `tb` needs no change beyond not expecting it to be absent. docs/push.md has the
  record.

### What changes for clients in 0.1.38

Antigravity (`agy`) replaces Gemini CLI. No new feature flag and no `protocol` change: a client
that knows none of it shows these agents by the kind's name, as for any kind it doesn't know.

- **Kind `antigravity`**, display name "Antigravity". The daemon finds it from the programs
  `agy` and `antigravity`. The kind `gemini` still exists (a Gemini CLI found by its process
  name); keep its name and icon.
- **Where its state comes from.** With nothing installed, the daemon answers Antigravity's
  `OSC 7501 ; ?` query and the agent reports running, waiting (with its text) and done by
  itself. With `clothod hooks install antigravity`, the hooks add `prompt`, `tool` and
  `tool_input`, the full reply (`message`, `tail`, the turn's `full_reply`) and `session`;
  waiting still comes from OSC 7501. **It has no `requests`**: there is no Allow or Deny for
  an Antigravity agent, only Claude Code has them. Show its wait like any other agent's.
- **`source` may be `"osc"` or `"hook"`** for the same kind (and `"detected"` before its first
  report). As `"osc"` its `message` and `summary` are plain text from the pane's output: no
  Markdown, no links, and `summary_pending` is never true. As `"hook"` a finished turn's text
  is as for any hooked agent, but the text of a wait still comes from OSC 7501 and is plain
  in the same way. Never go by `kind` when deciding how to render the text.
- **Hooks.** `clothod hooks status` prints the lines `claude`, `codex`, `antigravity`,
  `copilot`, and `hooks.status` returns those four `agents`. `hooks.install` takes
  `antigravity` and no longer takes `gemini`. Installing it is a new kind of hook for the
  user: ask before the first install, as for every agent.
- **`gemini` compatibility.** A daemon before 0.1.38 lists `gemini` in `hooks.status` and in
  `hooks status`, and has no `antigravity`: accept both shapes. Don't offer to install
  `gemini` against any daemon. `hooks.uninstall` with `"gemini"` (`clothod hooks uninstall
  gemini`) works on 0.1.38 too and removes what an older clothod installed.
- **`restored.agent` may be `"antigravity"`**, always with its `session` and `continued:
  false` (`agy --conversation=<id>` was typed). Word the note as for the others ("· resumed
  Antigravity session"). An Antigravity pane without a session from its hooks comes back as a
  bare shell with `agent: null`.
- **The query answer.** The daemon now answers `OSC 7501 ; ?` itself, only in a pane whose
  foreground program is Antigravity. Clients still never answer it, in any pane.
- **Held, not dropped.** An OSC 7501 state whose rise the per-pane limit refuses is applied
  when the limit refills (latest only), so its `agent` event can arrive up to 20 s after the
  program printed it. Nothing for a client to do.

### What changes for clients in 0.1.39

An idle agent is told apart from a finished one, and plain text is flagged. No new feature flag
and no `protocol` change: both keys are additive and left out when false. What was wrong in
0.1.38: Antigravity's `blocked` then `idle` at startup (a trust or sign-in prompt, answered)
left `attention` up on a `done`, so clients showed "Antigravity is done" with Resolve for an
agent that had done nothing.

- **`idle: true` on an agent.** Draw the agent as idle: never "is done", no Resolve, no badge,
  no notification. `state` is still `"done"`, so a client that doesn't read the key shows a
  done without `attention`. Without the key, behave as before.
- **`plain_text: true` on an agent.** `message` and `summary` are drawn as typed, with no
  Markdown and no links, whatever `source` or `kind` say. The rule is `plain_text == true ||
  source == "osc"`, so an older daemon, which has no key, still works. This replaces going by
  `source` alone, which got the wait of a hook-reported Antigravity wrong.
- **Push record `pt: true`.** The same rule for the record's text (`msg`, `sm`): drawn as
  typed. Left out when false. Live Activity content is unchanged.
- **A wait can end without `running`.** Until now a wait ended with the agent working again.
  It can now end with `agent.resolved` followed by an idle agent (`state: "done"`, `idle:
  true`, `attention` false): take down the wait's alert on `agent.resolved`, as for any
  resolve, and don't expect a `running` after it.
- **Antigravity's first `done` no longer alerts.** An Antigravity (`source: "osc"`, the only
  kind clothod answers) whose OSC 7501 `done` has no `working` before it in that agent's life
  shows as idle and never raises `attention`. Every other program is as in 0.1.38: a script
  whose first or only OSC 7501 report is `done` settles and rises once. Hook-reported agents
  are not affected either: their `done` settles and rises as before.
- **A hooked Antigravity's `idle` ends its turn.** When `idle` ends the wait of a
  hook-reported Antigravity, `prompt`, `tool` and `tool_input` become null with it, and the
  open turn is closed: an `agent.turn` event with `state: "done"`, `tier: "passive"`, no
  summary, no reply and no `diff_delta`. Nothing rises.
- **`idle` leaves a raised `done` or `error` alone.** An `idle` that arrives while one of
  them has `attention` changes nothing, so the alert stays until the user resolves it or the
  agent works again. Nothing for a client to do.

### What changes for clients in 0.1.40 (`agent.answer`)

Antigravity's questions come with their options, and a client can answer them. New feature
`agent.answer`, no `protocol` change. What was wrong before: an Antigravity agent that asked
with `ask_question` showed only the question's text, and a Quick Reply typed for it picked
whichever option was highlighted. The details are under
[Answering an Antigravity question](#answering-an-antigravity-question).

For an Antigravity agent (`kind: "antigravity"`) with `questions`:

- **Show the options as buttons, in the order given**, labels as they are: Antigravity puts
  the recommended option first and marks it `(Recommended) ` in the label; there is no
  separate flag. Add a Write-in text field and Skip. **No Allow/Deny**: there is no
  `requests` entry and `agent.decide` does not apply.
- **Each one sends `agent.answer`** with `question: <question.id>` and `option: N` (the
  button's place, from 1), `text` (Write-in) or `skip: true`. Show a button or the field
  only for the ways listed in `question.answer` (`"option"`, `"text"`, `"skip"`).
- **When `question` is absent or its `answer` is empty, show the options read-only** with
  "answer in the terminal" and a way to open the pane. That covers multi-select, a call with
  several questions, the moment before the picker is up, and a question already answered.
  When `question.options` is more than the options listed, say that the rest are in the
  terminal.
- **Never send `pane.keys` with `text` for it.** A Quick Reply's text goes as `agent.answer
  {text}` (a Write-in) when `question.answer` has `"text"`; otherwise don't offer Quick
  Reply for it. `pane.keys` with text is refused with `question_pending` for as long as the
  agent has `questions`, in any state and with or without `question`: treat that as "the
  agent is asking a question", not as a failure to retry. Don't send a reply through
  `pane.paste` either.
- **A Write-in can come back `unsupported`** even with `"text"` in `question.answer`: the
  daemon sends it only as a bracketed paste, and refuses it when Antigravity has bracketed
  paste off at that moment. Say that this one is answered in the terminal.
- **On `stale`, `not_showing` or `unsupported`, say so and offer to open the pane.** `stale`:
  the question was answered or is gone. `not_showing`: the picker is not on the pane's
  screen right now (the user may have opened Write-in in the terminal). `unsupported`: this
  question can't be answered that way from here. On `busy` an answer was sent to that pane
  less than 500 ms ago, or (since 0.1.41) something was just typed into it and its screen
  has not caught up: let the user try again, don't retry on your own.
- **After a `{}`**, `question` leaves the agent (an `agent` event) and `questions` stay until
  Antigravity moves on: show the options read-only meanwhile, with nothing to press.
- **An Antigravity agent never has `choices`.** Don't build option chips for it from anything
  but `questions`.
- **An older daemon** (no `agent.answer` in `features`) sends no `questions` for Antigravity:
  show its wait as the text card, as today, and never send `agent.answer`.
- **Older apps on the new daemon** (Mac 1.0.30, iOS 202612132326 and before) show the
  options as tappable chips: with no `choices` they fall back to the first question's option
  labels. Leaving `choices` out does not stop that. Tapping a chip, or sending Quick Reply
  text or a reply from a notification, sends `pane.keys` with `text`, which is refused with
  `question_pending`: nothing is typed. That holds
  from the moment the agent has `questions` until they are gone, so a chip can never pick
  whichever option is highlighted. Until the app is updated the user answers in the
  terminal, in the Pane, which works as always.

Also in 0.1.40, with nothing for a client to opt into:

- **`agent.history` entries carry `idle` and `plain_text`**, left out when false (see
  [Agent history](#agent-history)).
- **A tool pending when the agent went to rest is `ok: false`** in the closed turn's `tools`
  (see [Structured Turn Timeline](#structured-turn-timeline)).

### What changes for clients in 0.1.41 (`agent.answer.steps`)

A call with several questions, and a multi-select question, can be answered from a client,
one question at a time. New feature `agent.answer.steps`, no `protocol` change. What was
wrong before: those calls were view-only (`question.answer` was `[]`), and in a pane
narrower than the picker's footer no question could be answered at all. The details are
under [Answering an Antigravity question](#answering-an-antigravity-question).

With `agent.answer.steps` in `features`, for an Antigravity agent with `questions` and a
`question`:

- **Read `question.step`, not `question.answer`.** `answer` still describes only a call with
  one single-select question and is `[]` for every other call; `step` covers them all, the
  one-question call included. Without the feature, keep doing what 0.1.40's section says.
- **Draw one question: `questions[step.index - 1]`**, under "Question i of N" when
  `question.count` (N) is more than 1, with i = `step.index`. Don't draw the other questions
  as something to answer; they come as their own steps.
- **Single-select** (`step.multi` is false): one button per option, sending
  `agent.answer {pane, question: <question.id>, index: <step.index>, option: N}` (the
  button's place, from 1) when `step.answer` has `"option"`; a Write-in field sending
  `{index, text}` when it has `"text"`; Skip sending `{index, skip: true}` when it has
  `"skip"`.
- **Multi-select** (`step.multi` is true): checkable options, whose state is the client's
  own and is sent nowhere until Submit, and a Submit button that is disabled until one is
  checked and sends `{index, options: [..]}` with the numbers of the checked ones, when
  `step.answer` has `"options"`. Skip as above. No Write-in field: it is never offered for
  multi-select. Drop the checks when `step.index` or `question.id` changes.
- **Always send `index`.** It is what ties the answer to the page the buttons were drawn
  from; the daemon refuses it when another page is showing.
- **On the last step (`step.index == question.count`) say that it submits all answers.**
  There is no review page: that step's answer or skip ends the picker and hands every answer
  to the agent. Label the action accordingly ("Submit all answers") when `count` is more
  than 1.
- **After sending, show nothing clickable until the next `agent` event brings a new
  `step`.** After `{}` the `step` is gone or the `question` is; the next page arrives with
  its own event a moment later (the daemon reads it from the screen once the output has
  settled). The same events move the client on when the user answers in the terminal.
- **View-only: no `question`, no `step`, or a `step` whose `answer` is empty.** Show the
  question and its options read-only with "Answer in the terminal" and a way to open the
  pane. The reasons, none of which the client has to tell apart:
  - the question is not on the pane's screen as the daemon can prove it (a pane too short
    for the list, other output over it);
  - the Write-in field is open in the terminal;
  - the question was already answered from a client, and the user went back to it in the
    terminal with `←`;
  - the question is past the fourth: `questions` lists only 4, so there is nothing to draw
    for `step.index` 5 and later. Show "Question 5 of N" with "Answer in the terminal";
  - the call was reported without what is needed to answer it (more than 16 questions, or
    held from before the upgrade).
- **Only Skip on a multi-select** (`step.answer` is `["skip"]`): options were already checked
  in the terminal, or the list does not fit the pane's screen. Show the options read-only,
  offer Skip, and say the rest is answered in the terminal.
- **More options than listed.** When `step.options` is more than
  `questions[step.index - 1].options` holds (the list is capped at 6), say that the rest are
  in the terminal.
- **Errors.**
  - `stale`: the question is gone, was answered, or the picker shows another one than
    `index`. Send nothing more; wait for the next `agent` event and draw what it brings.
  - `not_showing`: the page can't be proven on the pane's screen right now, or a
    multi-select's boxes are not all there and empty. Show this step view-only with "Answer
    in the terminal" until an `agent` event brings a `step` that can be answered.
  - `busy`: an answer went to the pane less than 500 ms ago, or something was written to it
    (typed in the terminal, sent by a client, or an answer's own keys) and its screen has
    not caught up yet: at most 2 s after that input. Nothing was typed. Send the same answer
    again once, 500 ms later; if that is refused too (`busy` again, or `stale` because the
    key turned the page: the next `agent` event has the step), give the buttons back to the
    user.
  - `unsupported`: this step can't be answered that way from here (a Write-in while
    Antigravity has bracketed paste off, say). Say that this one is answered in the
    terminal.
  - `bad_request` for an `index` outside 1 to `count`: a client bug.
- **A request without `index` is 0.1.40's** and only ever answers a call with one
  single-select question. It gets the same `busy` after input as one with `index`. For a call with several questions it is refused with
  `not_showing`, and for a one-question multi-select with `unsupported`.
- **Unchanged:** never send `pane.keys` with `text` while the agent has `questions`
  (`question_pending`), no Allow/Deny, no `choices`, labels as given with `(Recommended) `
  first.
- **An older daemon** (`agent.answer` without `agent.answer.steps`) sends no `step`: go by
  `question.answer` as in 0.1.40.
- **Released apps on 0.1.41** (Mac 1.0.31, iOS 202612141621) are unchanged. They read
  `question.answer` only and send no `index`: a single single-select question is answered as
  before (in narrow panes too, now), and calls with several questions or multi-select stay
  view-only with "answer in the terminal", because their `answer` is still `[]`.

Also in 0.1.41, with nothing for a client to opt into:

- **`question.count`** is on every `question`.
- **The list page is known by the footer's start**, not by `esc Skip`, so answers work in
  panes too narrow for the whole footer.
- **`clothod report` asks again when a daemon does not know its pane yet** (no daemon took
  the report and at least one said `not_found`): up to 4 rounds, 25 ms apart. See `clothod report` under
  [Hooks RPC](#hooks-rpc).
- **A hook-reported agent that started and was asked nothing comes to rest**: after about
  5 s its `starting` becomes `done` with `idle: true`, with no attention and no push (see
  [A session that starts and is asked nothing](#a-session-that-starts-and-is-asked-nothing)).
  Clients that know `idle` (since 0.1.39) need nothing: they already draw it as idle, not as
  working or "is done". Before, a Claude Code started (or `/clear`ed, or resumed) with no
  prompt read `starting`, drawn as working, until it exited.

### What changes for clients in 0.1.42

Clients need nothing. No new feature flag and no `protocol` change: what changes arrives in
states, events and alerts clients already read. The details are under the Claude Code hook
mapping in [Hooks RPC](#hooks-rpc).

- **An interrupted Claude Code reads Idle at once.** Esc (or Ctrl+C) mid-turn, a permission
  prompt denied in the terminal, or a rewind makes the agent `done` with `idle: true`, with
  no `attention` and no push, which clients that know `idle` (since 0.1.39) already draw as
  idle. Before, it read `running` until the stall alert (`stall_timeout_secs`, 600 s by
  default) raised a `stalled` alert for a turn that had long ended. The closed turn is a
  `done` of tier `passive` (an `agent.turn` event as ever), with a tool it was in as
  `ok: false`. A turn stopped by a hook, a plugin, a permission check or a service rather
  than the user (`Interrupt` with `source: system`) is a `done` that needs the user, which
  settles and rises as any other.
- **An API error reads `error`** (Claude Code's `StopFailure`), with the error's text as
  `message`, and alerts like any other `error`: at once, `tier: "action"`, with a push.
  Before, the turn read `running` until the stall alert, as above.
- **Hooks installed before 0.1.42 read `outdated`** in `hooks.status` (and `hooks status`)
  until they are installed again. The apps' existing Update flow (`hooks.install`) refreshes
  them, so offer it as for any `outdated`. On a machine whose Claude Code is older than
  2.1.335, the install leaves `Interrupt` out (its `message` says so) and that Claude Code
  still reads `running` after an Esc, until the stall alert; updating Claude Code makes the
  hooks read `outdated` again, and installing again adds it. Where the daemon can't find
  Claude Code's version, it neither adds nor removes `Interrupt` and reads clothod's set as
  `installed` either way (the `message` says `Interrupt kept as it was` or `left out`). See
  "Which Claude Code events are installed" under [Hooks RPC](#hooks-rpc).
- **A late hook of an interrupted turn changes nothing.** The stopped tool's `PostToolUse`
  or `PostToolUseFailure`, or a `Notification`, that reaches the daemon after the `Interrupt`
  leaves the agent at rest (or its alert as it was), where it would have read `running`
  until the stall alert. New work still moves it: the next prompt, or a `PreToolUse` begun
  after the Interrupt. See "Late hooks of an interrupted turn" under [Hooks RPC](#hooks-rpc).
- **`agent.report`** takes `interrupted` and `at` (`at` on every Claude Code hook report),
  and may answer `{"ignored": "stale"}` or `{"ignored": "interrupted"}`. `agent.permission`
  takes `at`, and may answer the error `ignored`. `clothod report` sends them; a client has
  nothing to send.

### What changes for clients in Phase 1 (`presence`, `alerts.v2`, `agent.rich`, `hooks`)

All additions are additive under protocol v1 and gated by `hello.features`:

- **`presence`:** Clients report `client.presence {state, focused_panes?, device_id?}` (`focused`
  | `present` | `away`). Same-pane Mac `review` is `quiet`; same-pane Mac `action` holds remote
  iOS push 20 s then escalates; other-pane / `present` Mac holds `action` 45 s and `review` 120 s;
  `away` / absent pushes immediately; foreground iOS/iPad suppresses pushes to its own `device_id`.
  Presence/focus/typing never clears `agent.attention`.
- **`alerts.v2`:** Agents expose `tier` (`"action" | "review" | "passive"`) and monotonic
  `attention_id`. Panes and Workspaces expose `notify_mode`, `watch_once`, `snooze_until`, managed
  via `notify.set` (and `settings.get`/`set` adds `min_turn_secs`, default 30 s). Resolving
  attention emits `agent.resolved {pane, attention_id}` and schedules debounced HPKE `/v1/clear`
  for `clear_enabled` devices. `push.register` accepts `clear_enabled` and `done_push`; `push.log`
  returns the privacy-safe push decision buffer. Push alerts add `tier` (plus compat `silent: true`)
  and encrypted `tr`, `src`, `replyable`, `gc`, `choices`, `ny`, `batch`; Live Activities add
  `src` and `replyable`. Permission queues are strictly FIFO (`requests[0]`) and re-push queued
  requests after `agent.decide`.
- **`agent.rich`:** `AskUserQuestion` exposes `choices` on `Agent` and `requests[*]`; `Edit`,
  `Write`, `MultiEdit`, and `ExitPlanMode` carry richer `tool_input` summaries.
- **`hooks`:** `hooks.status`, `hooks.install`, `hooks.uninstall` RPCs (and `hooks` event) allow
  explicit user-confirmed hook setup on local and remote machines with atomic `.bak` backups.

### Structured Turn Timeline

Feature `agent.turns`. For every hooked agent pane, `clothod` maintains a bounded timeline of
structured turns, persisted asynchronously as private (`0600`) JSONL files under
`<state_dir>/turns/pane-<id>.jsonl` (removed automatically when the pane exits or closes, and
orphan-pruned on recovery):

- **Bounds:** at most `50` turns per pane, `full_reply` capped at `16 KiB` (preserving `\n` and
  `\t`, stripping all other control characters), `<= 64` tool records per turn, `<= 50` diff paths,
  and `<= 256 KiB` total serialized size per pane (evicting oldest turns first).
- **Turn record:**
  `{turn_id, session?, prompt?, started_at, ended_at?, state, tier, summary?, full_reply?, tools: [{name, input?, ok, ms?}], diff_delta?: {files, added, removed, paths}}`.
- **Git diff delta:** when a hooked turn starts in a git repository, `clothod` snapshots `HEAD`,
  `changes.token`, and uncommitted file stats via hardened `gitrun`, then computes net `diff_delta`
  when the turn finalizes (covering both new commits and uncommitted edits produced in that turn).
- **RPC & event:** `agent.turns {pane, limit?, since_turn?}` returns finalized turns (including
  `full_reply`) plus `"active"` (in-progress turn snapshot or `null`). On finalization, subscribed
  clients receive a lightweight `agent.turn {pane, turn}` event omitting `full_reply` (with
  `"has_full_reply": true` when present).
- **A tool that never ended:** when a hook-reported agent goes to rest (Antigravity's `idle`
  ending its wait) while a tool is still pending (its `pre` came, no `post` or `fail`), the
  closed turn's `tools` has that tool with `ok: false` and `ms` up to the rest: the wait was
  cancelled, the tool did not run to an end. Since 0.1.40; 0.1.39 recorded it as `ok: true`.
  Since 0.1.42 the same holds for a Claude Code turn ended by its `Interrupt` hook (an
  `agent.report` with `interrupted: true`), whether it rests or needs the user.
- **Hooks:** Claude `Stop`, Codex `agent-turn-complete`, and Gemini `AfterAgent` send `full_reply`
  alongside `message` and `tail`. Claude `PreToolUse`/`PostToolUse`/`PostToolUseFailure` and Gemini
  `BeforeTool`/`AfterTool` send `tool_event` (`"pre" | "post" | "fail"`).
- **Repeated tool failures & stall detection:** `PostToolUseFailure` is included in Claude hooks
  (9 events total then; since 0.1.42, 11 with `StopFailure` and `Interrupt`, or 10 without
  `Interrupt` on a Claude Code older than 2.1.335) and records `{ok: false}` in the active turn's `tools`. Three or more consecutive
  failures (`>= 3`) escalate to `state: "error"`, `tier: "action"`, `attention: true`. If a hooked
  agent stays `running` with no PTY output and no hook/tool event for `>= stall_timeout_secs`,
  `clothod` raises a `tier: "action"` stalled alert (`stalled: true`), cleared automatically when
  output or hook activity resumes (never re-firing repeatedly for the same silence window).
- **Fallback summarizers & restart persistence:** when `claude` CLI is unavailable or failing,
  `Summarizer` tries `codex` CLI in locked-down read-only non-interactive mode
  (`exec --skip-git-repo-check --sandbox read-only --ephemeral -c approval_policy="never" -c mcp_servers={}`)
  inside an empty private scratch directory with stripped environment before falling back to local
  Markdown-stripped heuristics (never invoked under `--ephemeral`, never fed untrusted `osc` /
  OSC 133 output). Completed `rewrite` text and unsent `push_pending` state (e.g. a push inside
  its 6 s rewrite window) are persisted in holder metadata so `serve` restarts neither lose
  rewrites nor drop pending pushes.

### Shell commands (OSC 133)

Feature `pane.commands`. Opt-in shell integration via `clothod shell-init zsh|bash|fish` emits
standard OSC 133 markers (`A` prompt start, `B` command start, `C` output start, `D;exit` command
end) when `$CLOTHO_PANE` is set.

- **Replay-gated & bounded:** replayed OSC 133 markers after a restart or reconnect never fire
  alerts or fabricate timestamps. At most `500` completed command marks are retained per pane.
- **`pane.commands {pane, limit?}`:** returns recent marks (`index`, `command`, `started_at`,
  `ended_at`, `exit_code`, `row_start`, `row_end`).
- **`pane.command_output {pane, index?}`:** extracts plain text between `row_start..row_end`
  (soft-wraps joined, control characters stripped, capped at `64 KiB`, `evicted: true` if scrolled
  out of scrollback).
- **Long non-agent command auto-alerts:** when a pane has NO active hooked agent and an OSC 133
  command completes after `>= min_turn_secs` (or any duration if `watch_once` is armed), `clothod`
  raises a rate-limited, untrusted `source: "osc"` alert (`state: "error"` / `tier: "action"` on
  non-zero exit; `state: "done"` / `tier: "review"` on exit `0`). Command text is strictly
  untrusted (`untrusted_text() == true`) and is **never** sent to any summarizer or parsed as
  Markdown. Respects `notify_mode`, `snooze_until`, and `watch_once` auto-disarm.

### What changes for clients in Phase 2 (`agent.turns`, `pane.commands`, `git.v2`, `search.all`)

All additions are additive under protocol v1 and gated by `hello.features`:

- **`agent.turns`:** `agent.turns {pane, limit?, since_turn?}` and lightweight `agent.turn` events
  expose per-pane structured turns (`tools`, `diff_delta`, `full_reply`). `Agent` may set
  `"stalled": true` on stalled-agent alerts; `settings.get`/`set` adds `stall_timeout_secs`.
- **`pane.commands`:** `pane.commands` and `pane.command_output` (up to 64 KiB) power command
  history and 1-tap "Copy last command output" when users opt in with `clothod shell-init`.
- **`git.v2`:** `git.commits {pane, limit?}` returns read-only commit history (default 20, max 50);
  `worktree.list {pane}` and `worktree.remove {pane, path, force?}` expose hardened worktree
  lifecycle management.
- **`search.all`:** `pane.search_all {query, regex?, case_sensitive?, limit?}` searches across all
  panes on a machine within a 200 ms wall-clock budget (returning `truncated: bool`).
- **12-line Peek:** `peek.subscribe` accepts `lines` from `1..=12` (still defaulting to `2` when
  omitted for backwards compatibility).

### What changes for clients in Phase 3 (`snapshot.zstd`, `sync.delta`, `daemon.health`)

All additions are additive under protocol v1 and gated by `hello.features`:

- **`snapshot.zstd`:** Clients opting into `"snapshot.zstd"` in their `hello` `features` receive
  zstd-compressed `SNAPSHOT_ZSTD` (frame type `6`, same 20-byte header as `SNAPSHOT` followed by a
  standard RFC 8878 zstd stream) whenever compression shrinks the snapshot (both on `pane.subscribe`
  and lagging resync). Clients must still accept uncompressed `SNAPSHOT` (type `4`) and enforce
  bounded streaming decompression `<= 16 MiB` (window log `<= 24`). Default reconnect replay gap
  increases from `1 MiB` to `2 MiB` (configurable via `limits.replay_limit_bytes` in `config.toml`,
  capped at the `4 MiB` holder ring).
- **`sync.delta`:** Clients opting into `"sync.delta"` in their `hello` `features` receive
  `focus.changed {rev, workspace, tab, pane}` on `focus` and
  `layout.delta {rev, workspace, tab, layout}` on `split.set_ratio` instead of full `state` events.
  Structural changes still emit full `state`; non-`sync.delta` clients are unchanged. Per-client
  active panes (`client.presence` `focused_panes` and `focus {client_only: true}`) stay decoupled
  from shared `Model.focus` so mobile browsing never hijacks desktop focus.
- **`daemon.health`:** Privacy-safe health RPC returning
  `{version, build_id, uptime_secs, panes, clients, serve_rss_bytes, holder_rss_bytes, push_devices, rewrite_health: {state, at}}`
  (omitting raw rewrite `reason` by design) with zero filesystem paths, hostnames, CLI stderr, or
  device secrets.

### What changes for clients in Phase 4 (`agent.questions`, `pane.paste`)

All additions are additive under protocol v1 and gated by `hello.features`:

- **`agent.questions`:**
  - `PermissionRequest` entries in `agent.requests[*]` include `req_kind` (`"question"` for
    `AskUserQuestion`, `"plan"` for `ExitPlanMode` / `EnterPlanMode`, `"permission"` for all other
    tools) and optional `questions` (`[{question (<=300), header? (<=48), multi_select, options:
    [{label (<=120), description? (<=200)}] (<=6)}]`, up to 4 questions), while keeping flat
    `choices` populated for backwards compatibility.
  - `agent.decide` accepts optional `answers: {"<question>": "<answer>"}` (`<= 8` entries, string
    values only, `<= 300` char keys, `<= 512` char values). When allowing an `AskUserQuestion` with
    non-empty `answers`, `clothod report --claude-permission` emits Claude Code's exact
    `updatedInput: {questions, answers}` JSON preserving the original `questions` array intact.
  - Redundant `"Claude needs your permission..."` / `"Claude needs your input"` boilerplate from
    `Notification` hooks is suppressed from `message`, `summary`, and push alerts whenever a
    structured `PermissionRequest` is active (`!requests.is_empty()`).
  - Encrypted push payloads add optional `rk` (`"q" | "p" | "t"`) and compact `qs`
    (`[{q, h?, ms?, o: [{l, d?}]}]`) strictly inside the 1024/2048-byte HPKE block (docs/push.md).
- **`pane.paste`:**
  - `pane.paste {pane, text, bracketed?}` accepts UTF-8 text up to `2 MiB`, resolves bracketed
    paste from `bracketed` or the pane's `?2004` mode, normalizes `\r\n`/`\n` to `\r`, strips
    embedded bracketed-paste breakout markers (`ESC[201~`, `ESC[200~`, C1 CSI) to a fixed point,
    and streams asynchronously in paced 4 KiB chunks in per-pane FIFO order (returning
    `{bytes, bracketed}` immediately without blocking the client loop or starving keystrokes).
  - `pane.paste_file {pane, name, data_base64, paste_path?}` uploads up to `4 MiB` (decoded) in a
    single RPC directly into `~/.cache/clotho/paste/` (`0700` dir, `0600` atomic non-clobbering
    file, strict allowlisted extensions `.png/.jpg/.jpeg/.webp/.gif/.txt/.md/.json/.log`, symlink
    refusal, background 7-day pruning) and optionally pastes the shell-escaped path (bracketed if
    `?2004` is active) into the pane PTY, returning `{path, bytes}`.
