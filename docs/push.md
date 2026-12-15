# Push alerts: agent attention to the iPhone

Status: **deployed** (2026-10-26). The relay runs as the Cloudflare Worker `clotho-push` at
`$CLOTHO_RELAY_URL`, with a team-scoped APNs key (sandbox and production); a real
sandbox push to the simulator, decrypted by the extension, passes. clothod's side is implemented
(ee398a7) and ships in the next dist build. The `.p8` lives only in `~/.config/clotho/` and in the
Worker's secrets.

Today the phone learns about agent attention only while the app is open and connected. This
design delivers the same signal when the app is closed or suspended, without showing anything from
the terminal to the relay, Apple, or the hosting provider.

```
clothod ──HTTPS──▶ relay ──HTTP/2──▶ APNs ──▶ iPhone ──▶ notification service extension
(encrypts)        (holds the .p8;            (decrypts, sets title and body)
                   sees only ciphertext)
```

## Flow

1. The phone asks iOS for an APNs device token, then registers it with the relay:
   `POST /v1/register {token, env}` returns a **push handle** (below).
2. The phone generates a push key pair (X25519) once, keeps the private key in the Keychain, and on
   every connect to a machine whose `hello.features` has `push`, sends that machine
   `push.register` with the handle, its public key, and the app's own id for that machine. This goes
   over the existing SSH connection, so the machine learns the key from a channel the user already
   trusts.
3. When a pane's agent `attention` goes from false to true (the same rule clients notify on; see
   protocol.md, Agents), clothod builds a small JSON record, encrypts it to each registered phone's
   key, and sends `POST /v1/push {handle, ciphertext, collapse_id, tier?, silent?}` to the relay. A finished
   turn raises `attention` only after the settle window, trivial turns stay passive, and a push can be held
   while the user is at the Mac (Rate limits, below). When attention clears, clothod can also send an
   encrypted background clear (`POST /v1/clear`) so stale banners disappear from the phone.
4. The relay unseals the handle to the APNs token, signs an APNs JWT with the .p8, and posts the
   notification. The relay is stateless: it has no database of devices.
5. On the phone, the notification service extension decrypts the payload and replaces the
   generic text with the agent's state and message. A tap opens that pane (the app already routes
   notification taps to panes).

## Device registration

**Relay side: the push handle.** The handle is the APNs token, environment and creation time,
sealed with AES-GCM under a key only the relay has, with a key id in front so the key can rotate:
`base64url(key_id || nonce || AES-GCM(token, env, created))`. The relay never stores tokens. Holding
a handle means being able to push to that phone, so it is a capability and stays on the user's own
machines.

Anyone with the app can mint a handle, but only for their own token, so it only lets them push to
themselves. App Attest on `/v1/register` can close even that later; it isn't needed for a personal
TestFlight build.

**Machine side: new protocol requests**, behind a `push` feature string:

| request | params | reply |
|---|---|---|
| `push.register` | `device` (stable id chosen by the phone), `handle`, `key` (base64 X25519 public key), `label` (the app's id for this machine, echoed back in payloads), `relay` (URL), `env` (`sandbox` or `production`), optional `clear_enabled?` (bool) and `done_push?` (`"auto"` \| `"always"` \| `"never"`) | `{}`; replaces any earlier registration for the same `device` |
| `push.unregister` | `device` | `{}` |
| `push.list` | none | `{"devices": [{device, label, relay, env, created, last_error}]}`, never the handle or key |
| `push.test` | `device` | `{}` once the relay accepted it; for a "Send test alert" button |

clothod keeps registrations in `push.json` in its state directory (`~/Library/Application Support/clothod/` on macOS, `~/.local/state/clothod/` on Linux, or `$CLOTHOD_STATE_DIR`), mode 0600, so they survive daemon restarts and
upgrades. Ephemeral test instances (`--ephemeral`) keep them in the runtime directory, so they go
away with the instance.

The app re-registers on every connect (cheap, and it picks up a rotated APNs token) and sends
`push.unregister` when the user turns alerts off for a machine or removes it. A relay answer of 410
(token no longer valid) makes clothod delete that registration by itself.

## Privacy: end-to-end encrypted payloads

A payload of machine, pane and state only still tells Apple and the relay which machines you use
and when your agents stop. Encrypting is little extra work because CryptoKit (iOS 17) and the Rust
`hpke` crate implement the same HPKE suite, so the design encrypts everything.

- Suite: HPKE base mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, ChaCha20-Poly1305 (RFC 9180).
  `info` = `"clotho push v1"`, `aad` = the collapse id.
- Plaintext, before encryption:
  `{"v":1, "m":<label>, "p":<pane>, "k":<kind>, "s":<state>, "msg":<message, at most 400 bytes>, "t":<since>}`.
  `msg` is the agent's own message (for example "Allow cargo test --release?"), never pane output.
  `k` may be any kind name (clothod 0.1.33): a coding agent's ("claude", "codex", "antigravity", "copilot",
  …; "gemini" is no longer offered or hooked, but the kind can still arrive), a name a reporter gave
  (`clothod report --kind deploy`), or "other". Where the status came from (hooks, a report, a program's
  notification, or detection) is the record's `src`, and whether a reply can reach the agent is its
  `replyable` (both below, clothod 0.1.34 and later). The phone goes by those, and by the kind only for a
  record without them; see "How the phone shows it".
- Detail (clothod 0.1.13), every key optional:
  - `w`: the workspace name. `wid`: its id, stable per daemon.
  - `tb`: the Tab's title as the apps show it: the name the user gave it, else its pane's title or
    folder. Always present since clothod 0.1.33; before that only for a Tab the user had named.
  - `pj`: the project, the basename of the pane's cwd.
  - `q`: the first line of the prompt the user typed for this turn. It's absent for turns the user didn't type.
  - `tool` and `cmd`: only for a permission wait (Claude Code's `permission_prompt`). They're the tool it
    asks about and its key input, e.g. "Bash" and "npm test". Any other wait (a question) carries neither.
  - `rq`: the id of the permission request this wait is (clothod 0.1.13, feature `agent.decide`; at most
    64 bytes, never cut). A push with `rq` is actionable: Allow and Deny call `agent.decide {pane: p,
    request: rq, decision, message?}` on that machine, and `tool`/`cmd` describe exactly that request.
    It answers that request only, once; `stale` means it was answered already (here, in the app or in
    the terminal) or is gone. Only the first request of a wait pushes; others show in the agent's
    `requests` (docs/protocol.md, Permission requests).
  - `d`: done and error only. Seconds since the turn started.
  - `sm` (since clothod 0.1.29, feature `summary`): what the notification should say. It is `msg`
    rewritten by Claude Haiku on the machine as one or two plain sentences (at most 200 characters, no
    Markdown), or `msg` cleaned of Markdown when the rewrite failed or took over 6 s. Present whenever
    `msg` is. The machine's `notification_rewrite` setting (default on) turns the rewrite off.
  - `nu` (since clothod 0.1.31, feature `alerts`): the agent's `needs_user` as a bool. True: the user
    has to do something (every waiting and error, and a done whose reply ends by asking the user or is
    blocked). False: a plain finished turn. Left out when not known (never `null`); clothod decides
    the label before attention rises, so a record from 0.1.31 on has it. The phone words the alert by
    it, "Needs you" or "Done", and plays no sound for a done with `nu` false. A record without `nu`
    (older clothod) reads as before.
  - Encrypted v2 alert fields (feature `alerts.v2`, backwards-compatible with v1 readers, every key
    optional and sealed inside the same 1024/2048-byte padded HPKE record):
    - `tr`: compact alert tier (`"a"` for `action`, `"r"` for `review`).
    - `src`: agent source (`"hook"`, `"detected"`, or `"osc"`), so the phone no longer guesses plain-text
      rendering from `k`.
    - `pt` (since clothod 0.1.39): bool, `true` when `msg` and `sm` are the pane's output and are drawn
      as typed, whatever `src` and `k` are. Left out when false.
    - `replyable`: bool saying whether a reply can be delivered to this agent, replacing the `k`-based
      coding-agent fallback for Reply actions.
    - `gc`: compact git change delta for the pane (for example `"+128 -32 · 6f"`, at most 32 characters),
      shown in the alert subtitle.
    - `choices`: array of option labels from an `AskUserQuestion` wait (kept populated alongside
      `qs` for backwards compatibility).
    - `rk` (feature `agent.questions`): compact permission request kind (`"q"` for `AskUserQuestion`,
      `"p"` for `ExitPlanMode` / `EnterPlanMode`, `"t"` for tool permission).
    - `qs` (feature `agent.questions`): compact structured questions array from `AskUserQuestion`:
      `[{q, h?, ms?, o: [{l, d?}]}]` (up to 4 questions, up to 6 options each; `ms` is omitted when
      `false`; `h` and `d` are omitted when absent). Since clothod 0.1.40 (feature `agent.answer`) `qs`
      is also the questions of a hooked Antigravity's `ask_question`, in the same shape. That record has
      no `rq` and no `rk`: the question is answered in Antigravity's own picker, with `agent.answer`
      from a connected app, never with `agent.decide`.
    - `ny`: array of up to 16 pane IDs (`[u64]`) currently needing Tier-1 (`action`) attention on this
      machine. The notification service extension uses `ny` to reconcile stale delivered alerts, prune
      `AgentsSummary`, and compute `content.badge` locally without exposing counts to the relay or APNs.
    - `batch`: array of up to 4 summaries (`[{p, tb, k, sm}]`) when clothod coalesces two or more
      Tier-2 `review` turns in the same Workspace within 5 s into one digest alert.

  `msg` is now the result: the last reply on done, the error on error, the question or permission on waiting.
- How the phone shows it, the same for a push (the extension) and for the app's own foreground
  notification:
  - title, when `nu` is present: "Needs you · Platform › api-server" for true and "Done · Platform ›
    api-server" for false (what it is · Workspace › Tab). Without a Tab it is "Needs you · Platform":
    that is a record from a clothod before 0.1.33, for a Tab the user hadn't named. The wording is
    ClothoKit's (`AgentNotice.placeTitle`), the same on the Mac.
    Without `nu`, or without a Workspace: "Platform · Claude finished" (Workspace · agent state), as
    before.
  - the agent's name, from `k` by ClothoKit's table (`AgentKind`): "Claude" for "claude", "Copilot" for
    "copilot". A kind the table doesn't know shows by its own text ("deploy finished"), with control,
    format and private-use characters dropped and at most 32 characters; "other" and "" read "Agent".
    Where a symbol is drawn (the widget's rows) it is the table's for a known kind and a generic one for
    every other: a kind's text never becomes a symbol or image name.
  - subtitle: "devbox · api-server · 4m" (machine · project · duration)
  - body: `sm`, else `msg` cleaned of Markdown (ClothoKit's `PlainText`); raw Markdown never shows. A
    permission wait (waiting, with `tool`, and a `msg` that is a permission message or absent) always reads
    "Allow Bash: npm test?" first, never cut, and then `sm` in the room left: Allow approves the exact
    `tool` and `cmd`, not the summary. clothod sends `tool` only for permission waits, so "waiting with
    `tool`" is enough; the `msg` check is a guard. The app's own banner uses the agent's `summary` the same
    way. The subtitle and the body don't depend on `nu`.
  - plain text: all of the above is for text that is Markdown. The rule is `pt == true || src == "osc"`,
    the same rule as the app's own banner, which goes by the agent's `plain_text == true || source ==
    "osc"`. `pt` is from clothod 0.1.39; the second half is for daemons before 0.1.39, which have no
    `pt` (`src` is from 0.1.34). When the rule holds, the text is the pane's output (some program's, or
    what an agent took from it) and is shown as typed, on one line with control characters dropped, no
    Markdown read and nothing made a link, whatever `src` and `k` are; otherwise (`"hook"` or
    `"detected"` without `pt`) it is cleaned as Markdown, whatever the kind. The kind is the fallback
    only for a record without `src` (an older clothod): a coding agent's `k` reads as Markdown, and any
    other `k` (a reporter's own kind, "other", "") as typed, `msg` first, else `sm`, and never as a
    permission ask. `msg` goes first because `sm` is
    then only a Markdown-stripped copy of it. Only under that fallback can a push differ from the app's
    banner: an OSC agent whose kind names a coding agent, and a detected coding agent holding a
    notification's text, both read as Markdown; and a hook-reported script (kind "deploy") shows `msg`
    where the banner shows the summary.
  - actions: a permission wait (`rq`) has Allow, Deny and Deny with Reason, whatever the kind. Any other
    waiting or done alert has Reply only when a reply can go somewhere: the record's `replyable`
    (clothod 0.1.34 and later), which says what the app knows from the agent itself. The fallback, only
    for a record without `replyable`: no Reply for `src: "osc"`, else Reply for a coding agent's `k`. A
    script's report or a program's notification has no actions.
  - Antigravity (`k: "antigravity"`, clothod 0.1.38): its `src` is `"osc"` without its hook (it reports
    through its own notifications) and `"hook"` with it. It never has `rq`, so there is no Allow or Deny
    on the alert, the app's banner or the Live Activity. Reply shows only with the hook, when the record
    is `replyable`. A hooked Antigravity's wait text is plain text taken from its notification but
    arrives as `src: "hook"`. Since clothod 0.1.39 that wait arrives with `pt: true` and is drawn as
    typed; from 0.1.38 it is still cleaned as Markdown (stars and backticks in it are read as
    formatting).
  - Antigravity asking with its picker (`k: "antigravity"`, `src` not `"osc"`, with `qs`; clothod
    0.1.40): the alert shows the question and has no actions. There are no option buttons, because
    those answer a request (`rq`) and this record has none; and no Reply, whatever `replyable` says,
    because typed text can't answer a picker. The app's own banner is the same, and so are the Live
    Activity, the widget and the Siri shortcuts: none of them answers or replies. Tapping the alert
    opens the Pane, where the answer controls are (the options, Write-in and Skip Question, as the
    daemon allows; see `agent.answer` in docs/protocol.md). While the machine reconnects, the sheet
    that stands in shows the options to read only. It does not open the question sheet a Claude
    `AskUserQuestion` alert opens. The phone knows of the picker only from `qs`: an alert for
    the same wait without it that is `replyable` still has Reply. A Reply sent from such an alert is
    refused by clothod with `question_pending`, nothing is typed into the picker, and the app reports
    that the agent is asking a question, to be answered in the Pane.
  - Several questions and multi-select (clothod 0.1.41, feature `agent.answer.steps`): the Pane's
    controls take a call with several questions, or a multi-select question, one question at a time,
    the one the picker shows (the agent's `question.step`). They say "Question 2 of 3", list a
    multi-select question's options as boxes to check, with Submit (Submit All Answers on the last
    question of several, whose answer ends the call), and offer Write-in and Skip Question where the
    step lists them; a step that takes only Skip shows its options to read only. Without the feature
    (a clothod before 0.1.41) such a call stays view-only in the Pane, as above. Nothing else changes:
    the alert, the app's banner, the Live Activity and the widget still have no answer actions and
    no Reply. A several-question call's alert describes its first question only (`msg` is that
    question; without `pt`, the first question and its options), and the sheet that stands in while
    the machine reconnects lists the first question's options to read only, without the others. The
    rest are answered in the Pane.
  - sound: the default sound, except none for a done with `nu` false (a plain finished turn). The
    relay already sends such a push without a sound (`silent`, below); the app's own banner and a push
    through an older relay drop it from `nu`.
  - The groups in the Agents tab follow the same rule: an agent whose attention is up is under "Done"
    when its state is done and `needs_user` is false or unknown, and under "Needs you" otherwise. The
    widget counts the agents that need the user and lists a plain finished one (done, `needs_user`
    false) after them as "Claude is done"; an agent whose `needs_user` isn't known counts, as before.
  - Alerts thread by machine and `wid`, so one workspace's alerts stack together.
  - An older record without these keys reads as before: "Claude finished on devbox", body `msg`,
    threaded by machine, with the sound. Each missing part simply drops out.
- Sizes: every text is first held to its own cap, in bytes and cut on a character boundary: `msg` 400,
  `q` 240, `cmd` 240, `sm` 320, `w`, `tb`, `pj` and `tool` 96 each (and for `qs`: display-only `h`
  64 and `d` 160 are trimmed, while exact-match keys `q` (max 360 B) and option labels `l` (max
  140 B) are never truncated — if any `q` or `l` exceeds its byte cap or counts exceed 4 questions /
  6 options, `qs` is omitted whole so clients fall back to `choices` or RPC fetch). (At the source
  they are shorter still: a reply is at most 300 characters, a prompt 120, a tool input 160.) If
  the padded record would still pass 2048 bytes (long names, multi-question payloads, or text that
  JSON escapes heavily), clothod degrades optional fields in this order until it fits: first
  trims/pops `batch`, then drops `qs` option descriptions (`d`), then drops `qs` headers (`h`),
  then omits `qs` completely (never sending a partial question subset or truncated question key;
  `rk`, `rq`, `cmd`, and `choices` stay intact), then pops `choices`, and finally halves texts in
  order: `msg`, `q`, `cmd`, `sm`, `gc`, `pj`, `tb`, `w`, and the label `m` last. A text is
  shortened only when every text before it in that order is already empty.
- Padding: clothod adds `"pad":"<spaces>"` as the last key, so every plaintext is a multiple of 1024
  bytes: 1024 for nearly every record, 2048 only for unusually long or escape-heavy texts, and never
  more.
  Otherwise the ciphertext's length would give away the message's. Readers ignore unknown keys, and an
  unpadded record from an older clothod still opens.
- Ciphertext on the wire: `base64(enc || ct)`, about 1,430 characters for a 1024-byte record (at most 2,800, for
  2048), under the relay's 3,000-character limit and well inside APNs's 4 KB.
- APNs payload the relay builds:
  ```json
  {"aps": {"alert": {"title": "Clotho", "body": "An agent needs you"},
           "mutable-content": 1, "interruption-level": "time-sensitive",
           "sound": "default", "thread-id": "<collapse id>"},
   "e": "<ciphertext>",
   "cid": "<collapse id>"}
  ```
  If the extension fails or runs out of time, iOS shows the generic text, which reveals nothing.
  Top-level `cid` carries `collapse_id` independently of `aps["thread-id"]` so the extension can
  verify HPKE AAD without coupling it to thread grouping, while keeping `aps["thread-id"]` for
  backwards compatibility with older extensions.
- `tier` and legacy `silent`: `/v1/push`'s body is `{handle, ciphertext, collapse_id, tier?, silent?}`.
  `tier` is optional (or `null`) and accepts `"action"`, `"review"`, or `"passive"`; any other value
  is answered 400 (`bad_request`). `silent` is optional (boolean or `null`; any other value is answered
  400). Both sit outside the ciphertext only so the relay can set APNs priority, interruption level,
  and sound without reading the record. The relay maps them as follows (`apns-push-type` is always
  `"alert"` and `aps["mutable-content"]` is always `1` so the extension always runs):

  | `tier` | `silent` | `apns-priority` | `aps["interruption-level"]` | `aps.sound` |
  |---|---|---|---|---|
  | `"action"` | any | `"10"` | `"time-sensitive"` | `"default"` |
  | `"review"` | `true` | `"5"` | `"passive"` | *(omitted)* |
  | `"review"` | absent / `false` / `null` | `"10"` | `"active"` | `"default"` |
  | `"passive"` | any | `"5"` | `"passive"` | *(omitted)* |
  | absent / `null` (legacy) | `true` | `"5"` | `"passive"` | *(omitted)* |
  | absent / `null` (legacy) | absent / `false` / `null` | `"10"` | `"active"` | `"default"` |

  For `tier: "review"`, clothod sends `"silent": true` for ordinary finished turns (never `false` or
  `null`) so an older relay that ignores `tier` still delivers a passive silent alert, and omits
  `silent` when the user opted into active notification (`watch_once` or `notify_done`). Passive alerts
  still show on the lock screen and in Notification Center and still run the extension, but make no
  sound, don't light the screen, and don't break through a Focus. Time-sensitive alerts (`tier: "action"`)
  can break through a Focus when allowed by the user.
- `collapse_id` = the first 32 hex digits of SHA-256(`label` + "/" + `pane`). It is stable per pane, so a
  second alert for the same pane replaces the first. The app gives its own foreground notifications
  the same identifier, so a push and a local banner never stack.
- The private key lives in a Keychain access group shared by the app and the extension,
  `AfterFirstUnlockThisDeviceOnly` (alerts must decrypt while the phone is locked), never synced.

**Strict privacy preservation.** What each party can still see: Apple sees the token, timing, and
ciphertext size (1024/2048-byte padding is preserved for all v2 alerts and 1024-byte padding for
clears, keeping nearly every record identical in length). The relay and its host additionally see the
sending machine's IP address. Neither sees machine names, pane IDs, pane titles, workspace names, badge
counts, agent messages, or anything from a terminal. The relay never accepts, logs, or forwards
cleartext badge counts, pane IDs, or summaries (`docs/security.md`). Only the coarse `tier` urgency
class (replacing the single `silent` bit outside HPKE) is visible so the relay can choose
`time-sensitive`, `active`, or `passive` delivery; all v2 alert fields (`tr`, `src`, `replyable`, `gc`,
`choices`, `rk`, `qs`, `ny`, `batch`, `nu`) remain inside the HPKE ciphertext.

## Auth between clothod and the relay

The handle is the credential: `/v1/push` accepts only a handle that unseals under a current relay
key. There is no separate shared secret in clothod, so a machine needs nothing beyond what the
phone gives it. Everything is over HTTPS (the tailnet in the dev box option, below).

Revocation: the user turns alerts off in the app (it unregisters everywhere it can reach) or
deletes the app (the token dies and APNs answers 410). As a last resort, rotating the relay key
invalidates every handle; phones get new ones on their next launch.

## Rate limits and failure handling

In clothod, per registration:
- One push per attention false-to-true transition. Detection guesses never raise attention, so
  quiet output doesn't push.
- Settle (since clothod 0.1.31, feature `alerts`): a turn that a hook reports as `done` doesn't
  raise attention at once. clothod waits 30 s (the agent's `settling` is true meanwhile). If the
  agent works again in that time (running or starting), nothing is raised and nothing is pushed: a
  turn that resumes by itself, or one the user answers right away, never reaches the phone.
  `agent.ack` in the window cancels it too, a muted agent never raises, and a second `done` report
  keeps the same timer. `waiting` and `error` don't settle: they raise and push at once. The window
  survives a daemon restart or upgrade (it is re-armed from the saved `settling` and `since`, and
  raises at once if it is already past), so an upgrade never loses an alert.
- Except a rise into `done` while the user is at the pane: a client that shows the pane
  (subscribed) sent it input within the last 60 s. The user sees that turn end, so attention is
  raised (badges and the Agents list show it) but no push is sent. `waiting` and `error` always
  push. The agent's `quiet` field (clothod 0.1.13) says so: true on such a rise, kept until the
  next one. The app shows no local banner for it either; a missing field (older daemons) means
  false. For a rise after the settle window, the user counts as at the pane if they were when
  `done` was reported or are when the window ends.
- At the Mac (since clothod 0.1.31): a push that would go out is held instead while the user is at
  the Mac app, working in something else. "Mac" is a client whose hello `client` starts with
  `clotho-mac`, so the CLI and test clients never count. The user is at it when such a client, still
  connected, did one of three things within the last 2 minutes: typed in one of this machine's
  panes, gained focus (the focus-in report, `ESC [ I`, which the app sends as pane input when it
  comes to the front), or sent `client.active` (below). Nothing else counts: not the focus-out
  report, and not mouse reports. The Mac app shows the alert itself. A held push is then
  - dropped when the pane's attention clears (the agent works again, `agent.ack`, the agent goes
    away), or when any client, the phone included, focuses that pane (`pane.focus`) or types in it:
    the user has looked at that agent;
  - dropped when the pane closes (`pane.close`, its Tab or Workspace closing, or its process
    ending): no push is sent for a pane that no longer exists. The same goes for a push still
    waiting for its rewrite or for the per-pane interval;
  - sent after 2 minutes otherwise, with the latest text and label.

  A hold survives a restart of the daemon (an in-place upgrade): when it ends is stored with the
  pane. The daemon that comes back holds the push again for the time that was left, and sends it at
  once if the hold ended while it was down. That push carries the cleaned original text and the
  stored label (a rewrite is not stored). A push that was sent or dropped before the restart is not
  sent again.

  This applies to every state, `waiting` and `error` included. The one pane that is not held is the
  one the user is at. There the same-pane 60 s rule above is unchanged: a done the user watched end
  is quiet and is never held or sent, and `waiting` and `error` push at once. After those 60 s that
  pane is held like every other, for as long as the user counts as at the Mac.
- One machine can only see its own panes, so typing in a pane on the dev box says nothing to the
  build Mac's clothod. `client.active` (no params; docs/protocol.md) closes that gap: while the user
  is at the Mac app, it sends `client.active` to each connected machine whose panes they aren't
  typing in, and that machine holds its pushes the same way. A Mac app that doesn't send it (an
  older one) still holds pushes on the machine the user types on.
- Reports from an agent that the pane's agent runs (an SDK app under test, `claude -p` from a tool,
  `codex exec`) are ignored: `agent.report` answers `{"ignored": "nested"}`, and the pane's agent,
  its attention and pushes are untouched.
- Hook events that say nothing new leave the state and attention alone, so they never push: Claude
  Code's `Notification` with `notification_type` `idle_prompt` (the "waiting for your input"
  reminder a minute after a turn ends) or `auth_success`, and `SessionStart` with `source`
  `"compact"`. See docs/protocol.md, Agents, for the full hook mapping.
- At most one push per pane every 30 s (a newer one waits and is sent with the latest state), and at
  most 60 per device per hour. Past that, pushes are dropped and `last_error` says so.
- When the relay is unreachable or answers 429 or 5xx: retry with backoff (2 s doubling to 60 s) for
  up to 10 minutes, kept in memory only. Before each retry, drop the push if the pane's attention
  has been cleared in the meantime, so a stale "needs you" never arrives late. A daemon restart
  drops the queue.
- 410 deletes the registration. 400 or 403 (bad handle) is logged in `last_error` and that
  registration is skipped until the phone registers again.

Test timings, in the style of `CLOTHOD_TEST_PRESENCE_MS` (the 60 s rule): `CLOTHOD_TEST_SETTLE_MS`
(default 30000; 0 means no settle, the behaviour before 0.1.31) and `CLOTHOD_TEST_AT_MAC_MS`
(default 120000, both the "within 2 minutes" and the hold; 0 turns the hold off).

The decision log (since clothod 0.1.31): every push decision is one line in `clothod.log` (in the
state directory, see clothod/README.md), with the UTC time in front like its other lines:

```
clothod: 2026-11-23T18:04:11.532Z push sent pane=7 agent=claude state=done label=done silent devices=2
clothod: 2026-11-23T18:05:40.118Z push held pane=7 agent=claude state=waiting label=needs-you
clothod: 2026-11-23T18:05:52.904Z push dropped pane=7 agent=claude state=waiting label=needs-you reason=seen at the Mac
clothod: 2026-11-23T18:09:02.377Z push held pane=4 agent=claude state=waiting label=needs-you reason=restored
```

`push <sent|held|dropped> pane=<id> agent=<kind> state=<state> label=<needs-you|done|unknown>
[silent] [devices=<n>] [reason=<why>]`:
- `sent`: handed to the relay for `devices` phones (a later relay failure shows in `last_error`).
  `held`: waiting because the user is at the Mac, with `reason=restored` when it is a hold taken
  back after a restart. `dropped`: not sent, with the `reason`: `quiet` (the user was at the pane),
  `seen at the Mac`, `attention cleared` (while held), `pane closed` (the pane was closed or its
  process ended before the push went out: while held, waiting for the rewrite, or for the per-pane
  interval), `settled away` (the agent worked again within the settle window), `acknowledged`
  (`agent.ack` within the settle window), `muted` (also `agent.mute` within the settle window), or
  `rate limited` (with the number of `devices` over the hourly limit).
- `label` is `nu`: `needs-you`, `done`, or `unknown`. `silent` marks a push sent with `silent`.
- **The log never carries text:** no message, summary, prompt, tool or command, no Workspace, Tab or
  project name, and not the machine's label. `agent` and `state` are cut to 32 characters of
  letters, digits, `-` and `_`.
- Sends and holds are logged only when a phone is registered; without one there is nothing to decide.

In the relay, per handle: `/v1/push` has a Cloudflare burst limit (`RATE_LIMITER`, 10 a minute;
clothod enforces the 60/hour device cap), `/v1/activity` updates have `ACTIVITY_LIMITER` (10 a minute),
and `/v1/clear` has its own distinct per-handle limit (below), answering 429. APNs errors map through:
410 for `Unregistered`, `BadDeviceToken`, or `DeviceTokenNotForTopic` (plus `ExpiredToken` on
`/v1/activity`), 429 for `TooManyRequests`, 502 for the rest. The relay keeps one APNs JWT and refreshes
it every 40 minutes; APNs rejects tokens older than an hour and throttles refreshes more often than
every 20 minutes.

### Clearing: two-path resilient auto-clear (`/v1/clear` + NSE `ny` piggyback)

APNs has no delete API for already-delivered alerts, and iOS can throttle or defer silent background
pushes under Low Power Mode or heavy wake budgets. Clotho therefore combines two privacy-preserving
paths (plus full reconciliation whenever the app opens):

1. **Encrypted background clear (`POST /v1/clear`):**
   - When attention clears on a pane (`agent.ack`, `agent.decide`, agent resuming, or pane closing),
     clothod debounces clears for 4 s and sends `POST /v1/clear {handle, ciphertext, collapse_id}` to
     registered phones with `clear_enabled: true`.
   - `collapse_id` is the first 32 lowercase hex digits of `SHA-256(label + "/clear")` (validated with
     the same `^[0-9a-f]{32}$` check as `/v1/push`) and serves as the HPKE AAD (`info = "clotho push v1"`).
   - Plaintext, padded to 1024 bytes before HPKE sealing:
     `{"v": 2, "op": "clear", "m": <label>, "cleared": [<pane>, ...], "ny": [<pane>, ...], "pad": "<spaces>"}`.
     A 1024-byte padded HPKE record encodes to 1,432 base64 characters; `/v1/clear` caps `ciphertext` at
     1,600 base64 characters (rejecting oversized payloads with 400).
   - **APNs headers and body:**
     - Headers: `apns-push-type: "background"`, `apns-priority: "5"`,
       `apns-collapse-id: "clear-" + collapse_id`, `apns-topic: <bundle id>`.
     - Body:
       ```json
       {"aps": {"content-available": 1}, "e": "<ciphertext>", "cid": "<collapse id>"}
       ```
   - **Why `apns-collapse-id` does not collide with alert pushes:** APNs coalesces queued pushes that
     share an `apns-collapse-id`. Alert pushes (`/v1/push`) always use a 32-character hex
     `apns-collapse-id`. Prefixing background clears with `"clear-"` (38 ASCII bytes, well inside
     APNs's 64-byte cap) ensures queued clear pushes coalesce cleanly while the phone is offline (only
     the latest `cleared`/`ny` snapshot wakes the app) while **never** colliding with or overwriting a
     queued or visible alert banner. The JSON body's top-level `cid` carries the raw unprefixed
     `collapse_id` so the app verifies the exact HPKE AAD.
   - **Rate limiting:** Enforced per handle and completely separate from `/v1/push` alerts: 15 requests
     per hour per handle (sliding window in the relay and in clothod) plus a 5/minute Cloudflare burst
     binding (`CLEAR_LIMITER`), returning 429 (`rate_limited`) on excess. Malformed bodies (400) and
     bad handles (403) do not consume quota.
   - On arrival (`UIBackgroundModes: ["remote-notification"]`), the app decrypts `e` with `cid`, calls
     `removeDeliveredNotifications` for the cleared panes, prunes Keychain `AgentsSummary`, reloads
     `NeedsYouWidget`, and updates the app badge count locally.

2. **Piggyback reconciliation in `ClothoNotify` (`ny`):**
   - Every v2 alert includes encrypted `ny: [u64]` (up to 16 active Tier-1 pane IDs on that machine).
   - Even if iOS deferred or dropped a `/v1/clear` background push, the very next alert that runs the
     notification service extension decrypts once (using `cid`, falling back to `aps["thread-id"]` for
     older relays), removes delivered alerts for that machine not in `ny`, updates `AgentsSummary`, and
     sets `content.badge` accurately. Opening the app reconciles every connected machine as before.

## Live Activities

A Live Activity follows one agent on the lock screen and in the Dynamic Island while it runs: where it is,
what it was asked, its state, the tool it's using and on what, its last message or question, and how long
the turn has taken. Unlike alerts, Live Activity content can't be encrypted for the phone (iOS shows it
without an extension). The first design carried no text at all (decision 3, docs/ios-redesign.md); after
seeing only "Claude is working", the user chose full detail and accepted that Apple and the relay see the
tool, the command or file, and the message unencrypted (PLAN.md, "Live Activity detail", 2026-10-28).
The machine, workspace, tab and prompt never leave the phone.

### The app

The app starts the activity (ActivityKit, `pushType: .token`) when the user follows an agent, sends its
push token to the machine with `push.activity`, and ends it itself when it's no longer wanted
(`push.activity_end` then only tells clothod to forget the token).

The activity's attributes are set on the phone at Follow and never sent anywhere: the machine's name, the
workspace and tab names, and the turn's prompt (one line, at most 120 characters). They're optional, so an
activity an earlier build started still decodes. The first content is built on the phone from the pane's
agent with the same mapping clothod uses; after that the machine's updates replace it.

The lock screen shows "devbox · Clotho / orchestrator", the state line ("Claude is running Bash", "Claude
wants to use Bash", "Claude finished"), the command or file in mono while it's in a tool, then the last
message or question (or, while running with no tool, the prompt), and the timer on the right. The compact
Dynamic Island shows the state's icon and the tool (an MCP tool by its last part) on the left, the timer on
the right.

### The relay

`POST /v1/activity {handle, token, env?, event: "update"|"end", content: {state, kind, since, started,
tool?, detail?, msg?, src?, replyable?}, timestamp, stale?, dismiss?}`, authorised by the same push handle as alerts:
- `token`: the activity's push token, 64–200 hex characters. `env` defaults to the handle's.
- `content` must have `state`, `kind`, `since` and `started`, and may have `tool`, `detail`, `msg`,
  `src` and `replyable`; any other key is a 400. `state` and `kind` match `^[a-z][a-z0-9_-]{0,31}$`;
  the times are positive integers (unix seconds). `tool` matches `^[A-Za-z0-9_.:-]{1,64}$`. `detail`
  and `msg` are non-empty strings of one line (no control characters, U+2028 or U+2029) of at most 200
  and 300 Unicode scalars. `src` is `"hook"`, `"detected"`, or `"osc"`; `replyable` is a boolean.
  The content's JSON is at most 3072 bytes (a backstop; the caps keep it near 2 KB at most). Anything
  else is a 400. The content goes to APNs unchanged.
- It goes to APNs with `apns-push-type: liveactivity`, topic `nyc.amin.clotho.push-type.liveactivity`,
  priority 5 for an update and 10 for an end, and ActivityKit's body
  `{aps: {timestamp, event, content-state, stale-date?, dismissal-date?}}`.
- Updates are limited per handle to a burst of 10 a minute (`ACTIVITY_LIMITER`; Cloudflare counts over
  60 s at most); an end always goes through. APNs answers map as for alerts: 410 for `Unregistered`,
  `BadDeviceToken` and `ExpiredToken`, 429, else 502.

### clothod: requests (feature flag `push.activity`)

| method | params | result |
|---|---|---|
| `push.activity` | `pane`, `device` (a `push.register`ed device), `token` (the activity's push token, 64–200 hex characters), `env?` (`sandbox`/`production`, default the registration's) | `{}`. Replaces an earlier one for the same pane and device. `not_found` without a registration for `device`; `bad_request` for a bad token or env |
| `push.activity_end` | `pane`, `device` | `{}`. Forgets the token; nothing is sent (the app ends the activity itself) |
| `push.list` | – | adds `activities: [{pane, device, created, last_error}]` |

### clothod: what it sends

`POST {relay}/v1/activity` with `{handle, token, env, event, content: {state, kind, since, started, tool?, detail?, msg?, src?, replyable?}, timestamp, stale | dismiss}`:
- `state`: `running` (also while the agent is starting), `waiting`, `done` or `error`. `kind`: the agent
  kind, made to fit `^[a-z][a-z0-9_-]{0,31}$`: ASCII letters lowercased, any other character but a
  digit, "_" or "-" replaced by "-", cut at 32, and "other" if it then doesn't start with a letter
  ("Claude Code" is "claude-code", "9lives" is "other"). The phone fits the kind the same way for the
  content it starts the activity with, and shows it by the same table as an alert's `k` ("Copilot", an
  unknown kind by its own text, "other" as "Agent"). Whether `msg` is shown as typed goes by `src`
  (below): only `"osc"` is; without `src` (an older clothod), a kind that isn't a coding agent's is.
  `since`: unix seconds when the
  current state began. `started`: unix seconds when the turn began, else `since`. That is the elapsed timer,
  so running → waiting → running doesn't reset it.
- `tool` (at most 64, ASCII, `^[A-Za-z0-9_.:-]{1,64}$`, else left out) and `detail` (the tool input's
  summary: the command, file path or pattern; at most 200): with `running` and `waiting` only. While
  waiting on a permission request they are the request's tool and summary, as in the alert.
- `msg` (at most 300): `done`, the last message; `error`, the error; `waiting`, the text the alert shows.
  Never while running. Since 0.1.29 it is the agent's summary (the rewrite, else the cleaned message);
  a rewrite that lands late updates the activity. The app shows it as plain text either way.
- `src` (`"hook"`, `"detected"`, or `"osc"`) and `replyable` (bool): optional metadata so iOS knows the
  agent's source and reply capability without inferring from `kind`.
- The content has no idle or plain flag yet (clothod 0.1.39 left Live Activity content unchanged: no
  `idle`, no `pt`). So an idle agent's update reads as done, and the `msg` of a wait flagged `pt` in
  its alert is cleaned as Markdown here, until clothod and then the relay carry the flags. The content
  the phone builds itself at Follow uses the agent's own `idle` and `plain_text`.
- Each is left out when it doesn't apply, never `""` or null. The caps count UTF-8 bytes of the
  JSON-escaped string, which is never less than the relay's count; a cut string ends with "…", counted
  inside the cap. Control characters, U+2028 and U+2029 become spaces, runs of spaces fold to one, and
  the ends are trimmed. Never the prompt, title or workspace: those stay on the phone.
- `update`: right after `push.activity` if the pane's agent is running or waiting. With no agent, or one
  whose turn already ended, it waits for the next change. Then on every change of state, kind, times, tool, detail or msg, at
  most one per activity every 10 s; the latest state is sent at the end of the window.
  `stale` = `timestamp` + 15 min.
- `end`: at once, outside the window, when the agent reaches `done` or `error`, goes away, or its pane
  closes, with the final state as content. `dismiss` = `timestamp` + 5 min. The token is dropped then.
- `timestamp`: unix seconds, increasing per activity, so APNs can drop out-of-order updates.
- Presence (`quiet`) and `muted` don't apply: the user chose to follow this agent.
- Tokens are kept across restarts and upgrades (`push-activities.json` next to push.json, mode 0600).
  They're dropped on `end`, a 410, after 8 hours (Apple's limit), on `push.activity_end`, and on
  `push.unregister` of the device. An update that fails isn't retried, because the next one supersedes it.
  An `end` is retried with the same backoff as alerts. Other failures show as the activity's `last_error`
  in `push.list`.

Live Activities shipped with the relay's `/v1/activity`, clothod 0.1.16 and TestFlight builds made with
`LIVE_ACTIVITY=YES`. The detail fields need the relay deployed with them before a clothod sends them,
because the relay as first deployed rejects any key beyond the four.

## Hosting the relay

The relay is a small stateless Worker (`/v1/health`, `/v1/register`, `/v1/push`, `/v1/clear`,
`/v1/activity`): AES-GCM sealed handles, an ES256 JWT, and HTTP/2 POSTs to APNs. APNs itself is free.

| | Cloudflare Worker | On the dev box, over the tailnet | Small VPS |
|---|---|---|---|
| Cost | $0 on the free plan (100,000 requests a day; this needs hundreds at most). $5 a month only for more | $0 | $4 to $6 a month (Hetzner, DigitalOcean, and similar) |
| Reachable from | any machine with internet | only machines on the tailnet | any machine with internet |
| Uptime | Cloudflare's | only while the dev box is up; if the dev box is down, no alerts from the other machines either | the VPS's |
| Where the .p8 lives | a Worker secret on Cloudflare | the dev box's disk | the VPS's disk |
| Ops | none after `npm run deploy` | a systemd service on the dev box to keep running | OS updates, TLS (Caddy), monitoring |
| Catches | needs a Cloudflare account. `wrangler dev` can't reach APNs (local workerd has no HTTP/2), so testing runs against a deployed preview Worker | ties every machine's alerts to one box | the most upkeep for the least gain |

**Variant: each clothod calls APNs directly.** That removes the relay, but every machine then
needs the .p8. An APNs auth key is team-wide (it can push to any app on the team), so copying it
onto every dev box is the wrong trade. Not recommended.

**Recommendation: the Cloudflare Worker.** It costs nothing, needs no upkeep, works from every
machine whether or not it's on the tailnet, and with end-to-end encryption Cloudflare holds only the
.p8 and sees only ciphertext. If the user would rather not involve a third party at all, run the
same relay on the dev box; the protocol and the app are identical, only the `relay` URL changes.

## What the user needs to provide

1. **An APNs auth key.** developer.apple.com → Certificates, Identifiers & Profiles → Keys → "+",
   enable Apple Push Notifications service (APNs). If asked for an environment, choose "Sandbox &
   Production" (Debug builds use sandbox, TestFlight uses production). Download `AuthKey_<KEYID>.p8`.
   Apple allows downloading it only once. Put it outside the repo, for example
   `~/.config/clotho/AuthKey_<KEYID>.p8`, and send only the path. It never gets committed;
   `.gitignore` already excludes `*.p8`.
2. **The key ID**, 10 characters, shown next to the key. The team ID: YOUR_TEAM_ID (`$CLOTHO_TEAM_ID`).
3. **The hosting choice**: Worker, the dev box, or VPS.
   - Worker: a Cloudflare account, and the user runs `wrangler login` once (it opens a browser).
     Then I deploy to `clotho-push.<account>.workers.dev` (that URL is `$CLOTHO_RELAY_URL`) and set the .p8
     with `wrangler secret put`. Deploys run `cd ios/relay && npm run deploy` with `CLOTHO_TEAM_ID` and
     `CLOTHO_APNS_KEY_ID` set; the IDs aren't in `wrangler.toml`.
   - the dev box: OK to add a user systemd service there.
   - VPS: which provider, and that the user creates the box.
4. **OK to change the App ID**: turn on Push Notifications for `nyc.amin.clotho`, register the
   extension's id `nyc.amin.clotho.notify`, and share a Keychain group between them. No App Group is
   needed: the label carries the machine's name. Xcode's automatic signing does all of it on the first
   device or TestFlight build with `PUSH=YES`; it changes the provisioning profiles in the user's
   account. Until then, device and TestFlight builds leave push out (`push.yml` is included only with
   `PUSH=YES`, which `build.sh` sets for the simulator).
5. **Lock-screen text** (a choice with a default): show the agent's message ("Allow cargo test
   --release?") or only "Claude is waiting on devbox". The default is the message; iOS's own
   "Show Previews" setting still applies on top.

## Work split

- **clothod**: the `push` feature, `push.register/unregister/list/test`, registration storage, the
  sender with HPKE, coalescing, retry and 410 handling. It can be tested against a fake relay.
  HTTPS is ureq with rustls (ring) and bundled web roots, so the static musl builds need no system
  certificates; Linux builds are cross-compiled with cargo-zigbuild (zig as the C compiler).
  `CLOTHOD_TEST_PUSH_FAST=1` shortens the 30 s / backoff / 10 min timings for tests.
- **iOS**: the relay (in `ios/relay/`), the extension target, the APNs entitlement, registration on
  connect, a per-machine "Alerts" toggle with "Send test alert", and clearing stale alerts on open.
  The simulator on Apple silicon receives real sandbox pushes, so the whole path can be tested
  before a device pass.

## Testing without the accounts

`node ios/relay/dev.js` runs the same relay on http://127.0.0.1:8787 and delivers with `xcrun simctl
push`. Debug simulator builds use it by default, and `-PushSelfTest YES` makes the app send itself an
alert through it (ClothoUITests/PushUITests). Simulated pushes skip notification service extensions,
so they show the generic text; decryption is unit-tested against a fixed vector (ClothoTests/PushTests,
shared with clothod's tests), and the extension itself runs only for real APNs pushes, which needs the
.p8.
