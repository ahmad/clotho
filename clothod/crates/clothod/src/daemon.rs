//! The logic process: model, one headless VT per pane, and the client protocol
//! (docs/protocol.md). PTYs live in the holder; this process can be killed and restarted at any
//! time and rebuilds itself from the holder's snapshots and buffers.
//!
//! Lock order: model -> panes map -> pane -> clients map. Nothing that holds a pane lock takes
//! the model lock.

use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use clotho_holder::Ring;
use clotho_proto::holder::{ExitStatus, FromHolder, PaneInfo, ToHolder, HOLDER_PROTOCOL, HOLDER_PROTOCOL_MIN};
use clotho_proto::{platform, read_frame, Frame, PROTOCOL, PROTOCOL_MIN};
use clotho_vt::{Vt, VtEvent};
use serde_json::{json, Value};
use tokio::io::AsyncWriteExt;
use clotho_proto::listen::HealingListener;
use tokio::net::UnixStream;
use tokio::sync::{mpsc, oneshot, Notify};

use crate::model::{Direction, Model, NotifyMode, NotifyPolicy};
use crate::push::AlertTier;

pub const SOCKET_NAME: &str = "clothod.sock";

/// Prefix of the error (and log line) when the running holder is too old or too new.
pub const INCOMPATIBLE: &str = "incompatible holder";
/// Exit code of `clothod serve` / `clothod start` in that case.
pub const EXIT_INCOMPATIBLE: i32 = 3;

/// The holder's output buffer per pane (recovery replays from it).
const RING_CAPACITY: usize = clotho_holder::RING_CAPACITY;
/// Default scrollback lines in a client snapshot.
const DEFAULT_SCROLLBACK: usize = 1000;
/// Push a VT snapshot to the holder once this much output piled up since the last one. Must stay
/// well under the holder's buffer so the snapshot's seq is still buffered on restart.
const SNAPSHOT_FORCE: u64 = 2 << 20;
/// ...or this much, after the pane has been quiet for a moment.
const SNAPSHOT_SOFT: u64 = 256 << 10;
/// ...or any amount after this long.
const SNAPSHOT_MAX_AGE: Duration = Duration::from_secs(30);
/// A client's queued output above which its pane streams pause (then resync with a snapshot).
const CLIENT_HIGH: usize = 8 << 20;
const CLIENT_LOW: usize = 1 << 20;
/// Output frame size when replaying.
const CHUNK: usize = 256 << 10;
/// Replies and events queued for a client that has stopped reading: past this the connection
/// is dropped (the client reconnects and resyncs) rather than growing serve without bound. A
/// half-open connection (a phone that went away) never reads again, and events keep coming.
const CONTROL_MAX: usize = 64 << 20;

fn control_max() -> usize {
    std::env::var("CLOTHOD_TEST_CONTROL_MAX").ok().and_then(|v| v.parse().ok()).unwrap_or(CONTROL_MAX)
}

enum Msg {
    Control(Vec<u8>),
    Output(Vec<u8>),
}

pub(crate) struct Client {
    id: u64,
    tx: mpsc::UnboundedSender<Msg>,
    /// File transfer frames: written only when nothing else is queued, so terminals stay
    /// responsive during transfers (docs/protocol.md, Files).
    file_tx: mpsc::UnboundedSender<Vec<u8>>,
    /// Bytes of pane output queued but not yet written to the socket.
    queued: AtomicUsize,
    /// The queue went over CLIENT_HIGH and hasn't drained below CLIENT_LOW since. A pane that
    /// stops sending to a lagging client lets the queue dip under CLIENT_HIGH while the socket
    /// takes some of it, so `queued` alone would let a subscribe in that window replay.
    full: AtomicBool,
    /// Bytes of replies and events queued (not limited; for `debug.stats`).
    control_queued: AtomicUsize,
    events: AtomicBool,
    /// Said hello as an app or other real client, not one of clothod's own probes
    /// (`clothod-*`: upgrade, status, ps, report). Only these keep an exit-mode instance alive.
    real: AtomicBool,
    /// This connection's fs.* transfer streams.
    pub(crate) fs: crate::fs::Streams,
    /// Set (and `kill` notified) when the client fell too far behind: the connection ends.
    dropped: AtomicBool,
    kill: tokio::sync::Notify,
    control_max: usize,
    /// The `client` string from `hello` and the connecting process, for the log.
    name: Mutex<String>,
    /// A Mac app (its hello `client` starts with `clotho-mac`): the user being at it holds
    /// pushes for other panes (`at_mac_hold`).
    mac: AtomicBool,
    peer_pid: Option<u32>,
    /// The client's terminal colors (`hello.colors`, `client.colors`) and when it set them (the
    /// daemon's `colors_seq`): applications in the panes it uses query these.
    colors: Mutex<Option<(Arc<clotho_vt::Palette>, u64)>>,
    /// Its peek subscription (`peek.subscribe`), if it has one.
    peek: Mutex<Option<PeekSub>>,
    /// Explicit client presence (`client.presence`), if reported.
    presence: Mutex<Option<ClientPresence>>,
    /// Client opted into `T_SNAPSHOT_ZSTD` compressed snapshots in `hello.features`.
    snapshot_zstd: AtomicBool,
    /// Client opted into lightweight `focus.changed` / `layout.delta` events in `hello.features`.
    sync_delta: AtomicBool,
}

/// Client foreground/idle presence state (`client.presence`, feature `presence`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PresenceState {
    Focused,
    Present,
    Away,
}

impl PresenceState {
    fn parse(s: &str) -> Option<PresenceState> {
        match s {
            "focused" => Some(PresenceState::Focused),
            "present" => Some(PresenceState::Present),
            "away" => Some(PresenceState::Away),
            _ => None,
        }
    }
}

#[derive(Debug, Clone)]
struct ClientPresence {
    state: PresenceState,
    focused_panes: Vec<u64>,
    updated_at: Instant,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MacPresence {
    /// A focused Mac client is directly looking at this pane.
    FocusedPane,
    /// A Mac client is focused (on another pane) or present (another app frontmost, screen unlocked).
    AtMac,
    /// Mac is away or absent.
    Away,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WatchScope {
    Pane,
    Workspace,
    Machine,
}

/// One client's peek subscription: the last lines of the panes it names, sent as `peek` events
/// when they change (docs/protocol.md, "Peek").
struct PeekSub {
    /// The panes wanted; `None` is all of them.
    panes: Option<HashSet<u64>>,
    /// How many lines of each (1 to PEEK_LINES).
    lines: usize,
    /// What this client was last sent, by pane.
    sent: HashMap<u64, Vec<String>>,
}

impl PeekSub {
    fn wants(&self, pane: u64) -> bool {
        self.panes.as_ref().is_none_or(|set| set.contains(&pane))
    }
}

/// The most lines a peek carries, and the most characters of each.
const PEEK_LINES: usize = 12;
const PEEK_CHARS: usize = 200;
/// The most pane ids one `peek.subscribe` names.
const PEEK_PANES: usize = 4096;
/// Maximum OSC 133 command marks kept per pane (`pane.commands`, feature `pane.commands`).
const COMMAND_MARKS_MAX: usize = 500;
/// Maximum bytes returned by `pane.command_output` (64 KiB).
const COMMAND_OUTPUT_MAX: usize = 64 * 1024;
/// Consecutive `PostToolUseFailure` events before escalating to a Tier-1 `error` alert.
const CONSECUTIVE_TOOL_FAILURE_THRESHOLD: u32 = 3;
/// Wall-clock budget for machine-wide `pane.search_all` (feature `search.all`).
const SEARCH_ALL_BUDGET: Duration = Duration::from_millis(200);

fn search_all_budget() -> Duration {
    env_ms("CLOTHOD_TEST_SEARCH_BUDGET_MS").unwrap_or(SEARCH_ALL_BUDGET)
}

/// The last `n` of a pane's peek lines.
fn last_lines(lines: &[String], n: usize) -> &[String] {
    &lines[lines.len().saturating_sub(n)..]
}

impl Client {
    /// How the log names this connection: `client 12 (clotho-ios/1.2, pid 4242)`.
    fn label(&self) -> String {
        let name = self.name.lock().unwrap().clone();
        let name = if name.is_empty() { "no hello".into() } else { name };
        match self.peer_pid {
            Some(pid) => format!("client {} ({name}, pid {pid})", self.id),
            None => format!("client {} ({name})", self.id),
        }
    }

    fn control(&self, frame: Vec<u8>) {
        if self.dropped.load(Ordering::Relaxed) {
            return;
        }
        let queued = self.control_queued.fetch_add(frame.len(), Ordering::Relaxed) + frame.len();
        if queued > self.control_max {
            if !self.dropped.swap(true, Ordering::SeqCst) {
                eprintln!("clothod: client {}: {queued} bytes of replies and events unread; dropping the connection", self.id);
                self.kill.notify_one();
            }
            return;
        }
        let _ = self.tx.send(Msg::Control(frame));
    }

    pub(crate) fn json(&self, v: Value) {
        self.control(Frame::Json(v).encode());
    }

    /// Queue a FILE_DATA frame (lowest priority).
    pub(crate) fn file(&self, frame: Vec<u8>) {
        let _ = self.file_tx.send(frame);
    }

    /// An event only this connection gets (fs.ack, fs.done, fs.error).
    pub(crate) fn event(&self, event: &str, data: Value) {
        self.json(json!({"event": event, "data": data}));
    }

    fn output(&self, frame: Vec<u8>) {
        self.queued.fetch_add(frame.len(), Ordering::Relaxed);
        let _ = self.tx.send(Msg::Output(frame));
    }
}

/// Encode a pane snapshot for `client`: uses `T_SNAPSHOT_ZSTD` when the client negotiated
/// `"snapshot.zstd"` and zstd shrinks the payload within `MAX_FRAME`, otherwise `T_SNAPSHOT`.
fn encode_snapshot_for(client: &Client, pane: u64, seq: u64, cols: u16, rows: u16, data: Vec<u8>) -> Vec<u8> {
    if client.snapshot_zstd.load(Ordering::Relaxed) && data.len() <= clotho_proto::frame::MAX_SNAPSHOT_DECOMPRESSED {
        if let Ok(compressed) = clotho_proto::frame::compress_snapshot(&data) {
            if compressed.len() < data.len() && 1 + 20 + compressed.len() <= clotho_proto::frame::MAX_FRAME {
                return clotho_proto::frame::encode_snapshot_zstd_raw(pane, seq, cols, rows, &compressed);
            }
        }
    }
    Frame::Snapshot { pane, seq, cols, rows, data }.encode()
}

/// Frames for the holder, with the bytes queued but not yet written (`debug.stats`).
#[derive(Clone)]
struct HolderTx {
    tx: mpsc::UnboundedSender<Vec<u8>>,
    queued: Arc<AtomicUsize>,
}

impl HolderTx {
    fn send(&self, buf: Vec<u8>) -> std::result::Result<(), mpsc::error::SendError<Vec<u8>>> {
        self.queued.fetch_add(buf.len(), Ordering::Relaxed);
        self.tx.send(buf)
    }
}

struct Sub {
    client: Arc<Client>,
    lagging: bool,
    viewport: Option<(u16, u16)>,
}

/// A coding agent in a pane (docs/protocol.md, "Agents").
#[derive(Clone, PartialEq)]
struct Agent {
    kind: String,
    state: String,
    /// "hook", "detected" or "osc" (the pane's output: a notification or status sequence,
    /// `osc_state`).
    source: &'static str,
    message: Option<String>,
    /// Unix seconds when `state` last changed.
    since: f64,
    attention: bool,
    session: Option<String>,
    /// The agent's process (group), watched to clear the agent when it exits. For a pane-bound
    /// agent: its owner (`crate::owner`), a process group that is never the pane's own.
    pid: Option<u32>,
    /// A pane-bound agent without an owner (`pid` None) whose reporter ran in the pane's own
    /// process group (`Owner::Pane`); otherwise nothing says who reported (`Owner::Unknown`).
    in_pane_group: bool,
    /// `state` is detection's guess from output alone (busy = running, quiet = waiting), not
    /// a hook's report or Claude's title. A guess never raises or clears `attention`: opening
    /// a pane resizes it, and the app's redraw would read as "running".
    guess: bool,
    /// The user muted this agent (`agent.mute`): nothing raises its attention (or pushes)
    /// until they unmute it. Lasts for this agent; a new agent in the pane starts unmuted.
    muted: bool,
    /// The last rise of `attention` was quiet: a turn ended (`done`) while the user was at the
    /// pane, so no push went out and clients don't notify either. Kept until the next rise.
    quiet: bool,
    /// What the user asked in the current turn (first line of the prompt they typed), if they
    /// typed it: a turn started by another agent's message or a finished task has none.
    prompt: Option<String>,
    /// The last tool the agent used in this turn ("Bash") and its key input ("npm test").
    tool: Option<String>,
    tool_input: Option<String>,
    /// Unix seconds when the current turn started (its prompt, or work after a turn ended).
    turn_started: Option<f64>,
    /// Permission requests waiting for an answer from a client (`agent.decide`), oldest first.
    requests: Vec<Request>,
    /// A small model's rewrite of `message` for notifications (crate::summary), for this state
    /// and message; `summary` falls back to the message cleaned of Markdown.
    rewrite: Option<String>,
    /// A rewrite is under way: `summary` (and `needs_user`) may still change.
    rewrite_pending: bool,
    /// A rewrite was started for this state, message and time: a later rise doesn't run the
    /// helper again (a failed one would fail again, and delay the push).
    rewrite_tried: bool,
    /// Whether the user has something to do: true when it waits or failed; for a finished turn,
    /// the rewrite's label, else a guess from the text (`summary::needs_user_guess`). None
    /// while it works, and for a finished turn that hasn't settled yet.
    needs_user: Option<bool>,
    /// A hook reported `done` and `attention` waits for `settle()` to pass: the agent working
    /// again within that time means the turn wasn't over, and nothing is raised.
    settling: bool,
    /// The end of the agent's last reply (`agent.report` `tail`), for the rewrite and the
    /// `needs_user` guess. Not sent to clients or stored.
    tail: Option<String>,
    /// The user was at the pane when the turn ended: the rise after the settle is quiet.
    present_at_done: bool,
    /// It belongs to the pane, not to an agent process: every `osc` agent, and a `clothod report`
    /// from something that is not a known agent (a script). Waiting, done and error stay after
    /// the reporter exited, until `agent.ack` (which removes it unless its owner still runs), a
    /// `clear` or another agent; running and starting end with their owner (`crate::owner`).
    pane_bound: bool,
    /// Ends with its owner in any state (an OSC 7501 `blocked` or `idle`, which the protocol
    /// ends at the program's exit).
    exit_clears: bool,
    /// The user has seen it (`agent.ack` on a pane-bound waiting, done or error) while the
    /// program that reported it still ran: it stays listed, without attention, and ends with
    /// that program. It is over as a status: the next report in the pane starts afresh, as if
    /// the pane had no agent (the same alert again is news again).
    seen: bool,
    /// This state raises nothing and doesn't settle (an OSC 7501 `idle`).
    silent: bool,
    /// The reporter said whether its finished step needs the user (`agent.report` `needs_user`):
    /// it stands over the rewrite's label and the guess, for this `done` and its text.
    needs_user_fixed: Option<bool>,
    /// `message` is text the pane's output gave (a notification taken by a detected agent, or
    /// carried over from an `osc` one): like an `osc` agent's, it is never sent to the model.
    message_from_output: bool,
    /// A hook-reported agent that speaks OSC 7501 (`kinds::speaks_psp`) is waiting because its
    /// own `blocked` report said so (`osc_state`): its `working` or `idle` report ends that
    /// wait. Stored with the pane, so a restart during the wait keeps it (`from_saved` also
    /// infers it for a record stored by 0.1.38, which did not write it).
    osc_blocked: bool,
    /// An `osc` agent has reported `working` in its life (or took over from an agent that
    /// worked). For a kind that speaks OSC 7501 (`kinds::speaks_psp`) only then is its `done` a
    /// turn's end: a `done` before any work is the program at rest, and is read as `idle`
    /// (`osc_state`). Stored for every `osc` agent, true or false: a record without the key is
    /// from 0.1.38, and `from_saved` infers it.
    worked: bool,
    /// Canonical 3-tier classification ("action" | "review" | "passive", feature `alerts.v2`).
    tier: AlertTier,
    /// Monotonic id stamped on each attention rise (`agent.resolved` references it).
    attention_id: Option<u64>,
    /// Structured options from `AskUserQuestion` (feature `agent.rich`).
    choices: Vec<String>,
    /// Structured questions from `AskUserQuestion` (feature `agent.questions`).
    questions: Vec<crate::agents::AgentQuestion>,
    /// The Antigravity `ask_question` call that `questions` belong to, from its PreToolUse hook:
    /// what `agent.answer` answers by the picker's keys. Gone with the next hook report that
    /// is not another tool's event, the agent's own `working` or `idle`, and the agent.
    question: Option<PendingQuestion>,
    /// Snapshot of `git.changes.token` taken when the current turn started, for diff-delta gating.
    turn_git_token: Option<String>,
    /// True when `watch_once` or `notify_done` elevated a `review` turn to active delivery.
    active_review: bool,
    /// Consecutive `PostToolUseFailure` events in the current turn (`>= 3` escalates to `error`).
    consecutive_tool_failures: u32,
    /// True while currently raising a stalled-agent attention alert.
    stalled: bool,
    /// True once a stall alert has fired for the current silence window (prevents repeat alerts).
    stalled_alerted: bool,
    /// Most recent finalized `Turn::turn_id` for this agent, so async rewrites/settling update it.
    last_turn_id: Option<u64>,
    /// Its `starting` is the agent's own hook saying a session began (agent.report's
    /// `session_start`): no hook says "at the prompt, with nothing asked", so when nothing
    /// follows it the agent comes to rest (`rest_after_start`). Never for a pane-bound agent,
    /// and it means nothing in any other state.
    session_start: bool,
    /// This `done` is Claude Code's `Interrupt` (at rest or not), and when it came: the
    /// Interrupt hook's own start (agent.report's `at`), else when the daemon took it. Hook
    /// reports from the turn it stopped can still come after it, and must not start that turn
    /// again (`from_interrupted_turn`). Gone with the next hook report that is applied.
    interrupted_at: Option<f64>,
}

/// An Antigravity `ask_question` call whose picker is, or is about to be, on the pane's screen.
#[derive(Debug, Clone, PartialEq)]
struct PendingQuestion {
    /// The tool call's id: 1-64 of `[A-Za-z0-9_-]` (`question_id`).
    id: String,
    /// How many questions the call has, uncut.
    count: usize,
    /// How many options its first question has, uncut: the picker's Write-in line is the next.
    options: usize,
    /// Each question of the call, in the order the picker pages them (feature
    /// `agent.answer.steps`). Empty when the report had none (0.1.40's hook, or a call of more
    /// questions than the hook describes): then only a call of one single-select question is
    /// answered, as 0.1.40 did it.
    steps: Vec<Step>,
    /// The questions `agent.answer` sent keys for, numbered from 1: no second answer for one,
    /// and clients are no longer offered it.
    answered: BTreeSet<usize>,
    /// The page the pane's screen showed when it last settled (`question_settle`): which
    /// question, and its boxes. None when the screen did not prove one. Not stored.
    shown: Option<(usize, crate::picker::Boxes)>,
}

/// One question of an `ask_question` call, as its page of the picker takes keys.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Step {
    /// How many options it has, uncut: the page's Write-in line is the next.
    options: usize,
    /// Multi-select: each option has a box, and Enter submits the checked ones.
    multi: bool,
}

impl PendingQuestion {
    /// agent.report's (or a stored agent's) `question`, when its id is one clothod keeps.
    /// `steps` counts only when it describes every question of the call. `answered` is the
    /// stored list of answered questions, or 0.1.40's flag for the only one it answered.
    fn parse(v: &Value) -> Option<PendingQuestion> {
        let id = v.get("id").and_then(Value::as_str).filter(|i| question_id(i))?;
        let size = |v: &Value| v.as_u64().and_then(|n| usize::try_from(n).ok());
        let n = |k: &str| v.get(k).and_then(size);
        let count = n("count")?;
        let step = |s: &Value| Some(Step { options: s.get("options").and_then(size)?, multi: s.get("multi")?.as_bool()? });
        let steps = v.get("steps").and_then(Value::as_array).filter(|s| s.len() == count).and_then(|s| s.iter().map(step).collect::<Option<Vec<_>>>()).unwrap_or_default();
        let answered = match v.get("answered") {
            Some(Value::Bool(true)) => BTreeSet::from([1]),
            Some(Value::Array(a)) => a.iter().filter_map(size).filter(|i| (1..=count).contains(i)).collect(),
            _ => BTreeSet::new(),
        };
        Some(PendingQuestion { id: id.into(), count, options: n("options")?, steps, answered, shown: None })
    }
}

/// `agent.answer`'s answer: exactly one of `option` (a number from 1), `options` (an array of
/// numbers from 1), `text` (a string) and `skip` (`true`). A field that is null is one not
/// given. `picked` holds the numbers of `options` for the answer that borrows them.
fn answer_given<'a>(p: &'a Value, picked: &'a mut Vec<usize>) -> std::result::Result<crate::picker::Answer<'a>, RpcError> {
    use crate::picker::Answer;
    let given = |k: &str| p.get(k).filter(|v| !v.is_null());
    let number = |v: &Value| v.as_u64().and_then(|n| usize::try_from(n).ok());
    match (given("option"), given("options"), given("text"), given("skip")) {
        (Some(n), None, None, None) => Ok(Answer::Option(number(n).ok_or_else(|| err("bad_request", "option must be a number from 1"))?)),
        (None, Some(o), None, None) => {
            let bad = || err("bad_request", "options must be an array of numbers from 1");
            *picked = o.as_array().ok_or_else(bad)?.iter().map(number).collect::<Option<Vec<_>>>().ok_or_else(bad)?;
            Ok(Answer::Options(picked))
        }
        (None, None, Some(t), None) => Ok(Answer::Text(t.as_str().ok_or_else(|| err("bad_request", "text must be a string"))?)),
        (None, None, None, Some(Value::Bool(true))) => Ok(Answer::Skip),
        _ => Err(err("bad_request", "give one of option, options, text or skip")),
    }
}

/// `agent.answer`'s `index`: which question of the call the answer is for, from 1. Absent (or
/// null) is 0.1.40's request, for a call's only question.
fn answer_index(p: &Value) -> std::result::Result<Option<usize>, RpcError> {
    match p.get("index").filter(|v| !v.is_null()) {
        None => Ok(None),
        Some(v) => v.as_u64().and_then(|n| usize::try_from(n).ok()).map(Some).ok_or_else(|| err("bad_request", "index must be a number from 1")),
    }
}

/// How long a pane's output must rest before the screen is read for the picker's page.
const QUESTION_SETTLE: Duration = Duration::from_millis(80);

/// The longest that read waits for the output to rest: an animating screen can't starve it.
const QUESTION_SETTLE_MAX: Duration = Duration::from_millis(300);

/// The longest `agent.answer` says `busy` after input was written to a pane without the
/// screen having caught up with it (`Pane::input_unsettled`): output after the input, rested
/// for `QUESTION_SETTLE`. Past it the screen is taken as it stands: a key agy has no use for
/// (a letter on the picker's list, a digit past its lines) draws nothing at all, measured on
/// agy 1.5.27, and must not hold the question for ever. agy redrew within 26 to 34 ms of a key
/// there, so this allows for a machine some sixty times slower.
const ANSWER_AFTER_INPUT_MAX: Duration = Duration::from_secs(2);

/// Whether `data`, written to a pane, can mean something to the program in it: everything but
/// what a client sends by itself. That is the two focus reports (its window gained or lost
/// focus) and mouse motion: with any-motion reporting on, a pointer drifting over the pane on
/// its way to an answer button writes a report per cell. A button's press or release counts (a
/// click can pick a line), and so does the wheel, but only while the program has mouse
/// reporting on (`mouse_on`, `Vt::mouse_reporting`): one it never asked for means nothing to
/// it. Input that is anything else besides mouse reports (keys, a paste) always counts.
fn acts_on_program(data: &[u8], mouse_on: bool) -> bool {
    if data.is_empty() || data == b"\x1b[I" || data == b"\x1b[O" {
        return false;
    }
    let mut rest = data;
    let mut button = false;
    while !rest.is_empty() {
        // Not a mouse report: keys.
        let Some((len, motion)) = mouse_report(rest) else { return true };
        button |= !motion;
        rest = &rest[len..];
    }
    button && mouse_on
}

/// The mouse report `data` starts with: its length, and whether it reports motion (the
/// pointer moved, with or without a button held) rather than a button or the wheel.
/// - SGR (mode 1006): `CSI < b ; x ; y M`, or `m` for a release.
/// - X10 and normal: `CSI M` and three bytes, the first `32 + b`; each coordinate is one byte,
///   or two as UTF-8 (mode 1005).
///
/// In both, `b` has 32 added for motion.
fn mouse_report(data: &[u8]) -> Option<(usize, bool)> {
    const MOTION: u32 = 32;
    if let Some(rest) = data.strip_prefix(b"\x1b[<") {
        let end = rest.iter().position(|c| !(c.is_ascii_digit() || *c == b';'))?;
        if !matches!(rest[end], b'M' | b'm') {
            return None;
        }
        let b: u32 = std::str::from_utf8(&rest[..end]).ok()?.split(';').next()?.parse().ok()?;
        return Some((3 + end + 1, b & MOTION != 0));
    }
    let rest = data.strip_prefix(b"\x1b[M")?;
    let b = u32::from(*rest.first()?).checked_sub(32)?;
    let mut len = 1;
    for _ in 0..2 {
        let c = *rest.get(len)?;
        len += if c >= 0xc0 && rest.get(len + 1).is_some_and(|n| (0x80..0xc0).contains(n)) { 2 } else { 1 };
    }
    Some((3 + len, b & MOTION != 0))
}

/// Whether `id` can name a question: 1-64 of `[A-Za-z0-9_-]`, as the hook checks it too. It is
/// printed in the log.
fn question_id(id: &str) -> bool {
    (1..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// The shortest time between two `agent.answer`s sent to one pane.
const ANSWER_GAP: Duration = Duration::from_millis(500);

fn answer_gap() -> Duration {
    std::env::var("CLOTHOD_TEST_ANSWER_GAP_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(ANSWER_GAP)
}

/// A tool call the agent asks permission for, answerable from a client (`agent.decide`) while
/// its hook (`clothod report --claude-permission`) waits.
#[derive(Debug, Clone, PartialEq)]
struct Request {
    id: String,
    tool: String,
    summary: Option<String>,
    /// Classification: `"question"`, `"plan"`, or `"permission"` (feature `agent.questions`).
    req_kind: &'static str,
    /// Hash of the tool call (name and input): a PostToolUse for the same call retires it.
    key: String,
    /// Structured choices (e.g. `AskUserQuestion` option labels).
    choices: Vec<String>,
    /// Structured questions for `AskUserQuestion` (feature `agent.questions`).
    questions: Vec<crate::agents::AgentQuestion>,
}

/// The waiting hook's side of a request: where its answer goes.
struct Pending {
    tx: tokio::sync::oneshot::Sender<Value>,
    client: u64,
    tool: String,
}

impl Agent {
    /// Whether `other` is the same agent (session) as this one, so that what the user set on
    /// it carries over: same kind, and the same process or the same hook session.
    /// What both know decides: the process if both have one, else the hook session, else
    /// (nothing to tell them apart) the kind alone.
    fn same_as(&self, kind: &str, pid: Option<u32>, session: Option<&str>) -> bool {
        if self.kind != kind {
            return false;
        }
        match ((self.pid, pid), (self.session.as_deref(), session)) {
            ((Some(a), Some(b)), _) => a == b,
            (_, (Some(a), Some(b))) => a == b,
            _ => true,
        }
    }
}

const AGENT_STATES: [&str; 5] = ["starting", "running", "waiting", "done", "error"];

/// Detected agents count as running while output arrived this recently.
const AGENT_ACTIVE: Duration = Duration::from_millis(1500);

/// A client's colors: `{foreground, background, cursor?, ansi?: [16]}`, each `#rrggbb`.
fn parse_palette(v: &Value) -> std::result::Result<clotho_vt::Palette, String> {
    let o = v.as_object().ok_or("not an object")?;
    if let Some(k) = o.keys().find(|k| !["foreground", "background", "cursor", "ansi"].contains(&k.as_str())) {
        return Err(format!("unknown key `{k}`"));
    }
    let rgb = |v: &Value, what: &str| -> std::result::Result<clotho_vt::Rgb, String> {
        let s = v.as_str().filter(|s| s.len() == 7 && s.starts_with('#') && s[1..].bytes().all(|b| b.is_ascii_hexdigit()));
        let s = s.ok_or_else(|| format!("{what} must be \"#rrggbb\""))?;
        let h = |i: usize| u8::from_str_radix(&s[i..i + 2], 16).unwrap();
        Ok(clotho_vt::Rgb { r: h(1), g: h(3), b: h(5) })
    };
    let need = |k: &str| o.get(k).ok_or_else(|| format!("missing {k}")).and_then(|v| rgb(v, k));
    let ansi = match o.get("ansi") {
        None | Some(Value::Null) => None,
        Some(a) => {
            let a = a.as_array().filter(|a| a.len() == 16).ok_or("ansi must have 16 colors")?;
            let mut out = [clotho_vt::Rgb { r: 0, g: 0, b: 0 }; 16];
            for (i, c) in a.iter().enumerate() {
                out[i] = rgb(c, &format!("ansi[{i}]"))?;
            }
            Some(out)
        }
    };
    Ok(clotho_vt::Palette {
        foreground: need("foreground")?,
        background: need("background")?,
        cursor: o.get("cursor").filter(|c| !c.is_null()).map(|c| rgb(c, "cursor")).transpose()?,
        ansi,
    })
}

use crate::log::line as log;

/// Whether input is the user's typing, not a terminal report (focus in/out, mouse).
fn typed(data: &[u8]) -> bool {
    !(data == b"\x1b[I" || data == b"\x1b[O" || data.starts_with(b"\x1b[<") || data.starts_with(b"\x1b[M"))
}

fn unix_now() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// Claude Code's title glyph: Some(true) for a spinner (working), Some(false) for ✳ (idle),
/// None if the title has neither.
fn title_activity(title: Option<&str>) -> Option<bool> {
    let c = title?.trim_start().chars().next()?;
    match c {
        '✳' => Some(false),
        '\u{2800}'..='\u{28ff}' | '✶' | '✻' | '✽' | '✢' | '·' => Some(true),
        _ => None,
    }
}

/// Whether the agent process that ran a reporter (`pid`, a hook's `clothod report`) is itself run
/// by another agent in the pane (led by `leader`): two agent processes among its ancestors with
/// something else between them. Directly chained agent processes are one agent (`node .../codex`
/// running the native `codex-<target>`).
fn nested_agent(pid: u32, leader: u32) -> bool {
    let mut agents = 0;
    let mut in_agent = false;
    for p in platform::ancestors(pid, leader) {
        let agent = agent_kind(&platform::process_names(p)).is_some();
        if agent && !in_agent {
            agents += 1;
        }
        in_agent = agent;
    }
    agents >= 2
}

/// Whether Claude Code's hook report `p` (state `state`) is from the turn an Interrupt ended at
/// `since` (unix seconds, the Interrupt hook's own start), so it must not move the agent. Every
/// Claude hook report carries `at`, when its hook started; the hooks of a stopped turn started
/// before its Interrupt, whenever their reports arrive. By what the report is:
/// - a session's start or end (`starting`, `clear`), and a prompt (`UserPromptSubmit`, the only
///   report with `prompt`): never, they are new work or the session's end, whenever they came;
/// - a tool's end (`tool_event` `post` or `fail`: PostToolUse, PostToolUseFailure, whether its
///   `is_interrupt` says so or not): always. It ends a call that began before the Interrupt
///   (new work after it begins with a PreToolUse, which moves the agent first), so it says
///   nothing of new work;
/// - everything else (a PreToolUse, a Notification's or PermissionRequest's wait, a Stop, a
///   StopFailure, another Interrupt): when its hook started at or before `since`. One that
///   started later is new work (Claude carrying on by itself, with no prompt: a PreToolUse) and
///   applies as it always did. A report with no `at` (by hand, or a reporter older than
///   0.1.42) applies too.
/// Reports of other kinds are not Claude Code's, and are never held back.
fn from_interrupted_turn(p: &Value, state: &str, since: f64) -> bool {
    if p.get("kind").and_then(Value::as_str) != Some("claude") {
        return false;
    }
    let before = p.get("at").and_then(Value::as_f64).is_some_and(|at| at <= since);
    match (state, p.get("tool_event").and_then(Value::as_str)) {
        ("starting" | "clear", _) => false,
        ("running", _) if p.get("prompt").is_some() => false,
        ("running", Some("post" | "fail")) => true,
        _ => before,
    }
}

use crate::kinds::agent_kind;
use crate::owner::{self, Owner};

impl Agent {
    /// An agent with nothing known but these.
    fn blank(kind: &str, state: &str, source: &'static str) -> Agent {
        Agent {
            kind: kind.into(),
            state: state.into(),
            source,
            message: None,
            since: unix_now(),
            attention: false,
            session: None,
            pid: None,
            in_pane_group: false,
            guess: false,
            muted: false,
            quiet: false,
            prompt: None,
            tool: None,
            tool_input: None,
            turn_started: None,
            requests: Vec::new(),
            rewrite: None,
            rewrite_pending: false,
            rewrite_tried: false,
            needs_user: None,
            settling: false,
            tail: None,
            present_at_done: false,
            pane_bound: false,
            exit_clears: false,
            seen: false,
            silent: false,
            needs_user_fixed: None,
            message_from_output: false,
            osc_blocked: false,
            worked: false,
            tier: AlertTier::Passive,
            attention_id: None,
            choices: Vec::new(),
            questions: Vec::new(),
            question: None,
            turn_git_token: None,
            active_review: false,
            consecutive_tool_failures: 0,
            stalled: false,
            stalled_alerted: false,
            last_turn_id: None,
            session_start: false,
            interrupted_at: None,
        }
    }

    /// Whether clients and notifications can reply directly to this agent (matches ClothoKit
    /// `AgentNotice.swift`: only hook-reported known coding agents).
    fn replyable(&self) -> bool {
        self.source == "hook" && crate::kinds::known(&self.kind)
    }

    /// Whether question `q` of this agent is one a client may answer now (`agent.answer` checks
    /// more, at the moment of sending, and so does `json_base` for what was answered already):
    /// it waits because its own `blocked` said so. That wait lasts through `ask_question`'s own PreToolUse and through
    /// another tool's events while a question is held (`agent_report_with_turn`), so a question
    /// whose hook report comes after the `blocked` is offered too.
    fn answerable(&self, _q: &PendingQuestion) -> bool {
        self.state == "waiting" && self.osc_blocked
    }

    /// Whether Antigravity's question picker may be on this agent's screen: a hooked agy that
    /// holds `questions`, in any state. They are there from the `ask_question` PreToolUse (the
    /// picker is drawn right after it, before agy's `blocked`, and that `blocked` may be held
    /// back by the pane's limits) until something says the question is over, with or without a
    /// `question` to answer it by. The apps build reply chips from `questions` alone, so text
    /// from a client must not reach the pane for as long as they are listed.
    fn asks_in_picker(&self) -> bool {
        self.kind == "antigravity" && self.source == "hook" && !self.pane_bound && !self.questions.is_empty()
    }

    /// The ways `q`'s picker can be answered without naming a question (`picker::ways`):
    /// 0.1.40's offer, for a call of one single-select question.
    fn answer_ways(&self, q: &PendingQuestion) -> Vec<&'static str> {
        crate::picker::ways(q.count, q.options, self.questions.first().is_some_and(|f| f.multi_select))
    }

    /// Question `index` (from 1) of `q` as its page takes keys. A call of one question whose
    /// report had no `steps` is described by what 0.1.40 kept of it.
    fn step_of(&self, q: &PendingQuestion, index: usize) -> Option<Step> {
        if q.steps.is_empty() {
            return (q.count == 1 && index == 1).then(|| Step { options: q.options, multi: self.questions.first().is_some_and(|f| f.multi_select) });
        }
        index.checked_sub(1).and_then(|i| q.steps.get(i)).copied()
    }

    /// The ways question `index` of `q` can be answered (`agent.answer {index}`) on a page
    /// showing `boxes`. None: `index` is not on the screen as far as anyone read it, and then
    /// only a call's single-select only question is offered, by 0.1.40's ways. Empty (view
    /// only) when it was answered from here already, is past the questions clients list, has
    /// no step, or is a multi-select kept from before `steps` (0.1.40 never answered one).
    fn step_ways(&self, q: &PendingQuestion, index: usize, boxes: Option<crate::picker::Boxes>) -> Vec<&'static str> {
        let Some(step) = self.step_of(q, index).filter(|s| !(s.multi && q.steps.is_empty())) else { return Vec::new() };
        if q.answered.contains(&index) || index > self.questions.len() {
            return Vec::new();
        }
        match boxes {
            Some(b) => crate::picker::step_ways(step.options, step.multi, b),
            None if q.count == 1 && !step.multi => crate::picker::ways(1, step.options, false),
            None => Vec::new(),
        }
    }

    /// The page of `q`'s picker that `screen` shows, when it proves one of this very call: which
    /// question, and its boxes.
    fn page_on(&self, q: &PendingQuestion, screen: &[String]) -> Option<(usize, crate::picker::Boxes)> {
        let options = |i: usize| self.step_of(q, i).map_or(0, |s| s.options);
        // The page's own question says how many option lines to read the boxes from.
        let first = crate::picker::page(screen, options(1)).filter(|p| p.count == q.count)?;
        let page = if options(first.index) == options(1) { first } else { crate::picker::page(screen, options(first.index)).filter(|p| p.count == q.count && p.index == first.index)? };
        Some((page.index, page.boxes))
    }

    /// `question.step` for clients: the page the screen shows, and how it can be answered. A
    /// call's only question needs no screen to be known as question 1.
    fn step_json(&self, q: &PendingQuestion) -> Option<Value> {
        let index = if q.count == 1 { 1 } else { q.shown?.0 };
        let boxes = q.shown.filter(|s| s.0 == index).map(|s| s.1);
        let listed = index.checked_sub(1).and_then(|i| self.questions.get(i));
        let (options, multi) = match self.step_of(q, index) {
            Some(s) => (s.options, s.multi),
            None => (listed.map_or(0, |l| l.options.len()), listed.is_some_and(|l| l.multi_select)),
        };
        Some(json!({"index": index, "multi": multi, "options": options, "answer": self.step_ways(q, index, boxes)}))
    }

    /// Who a pane-bound agent ends with.
    fn owner(&self) -> Owner {
        Owner::from_parts(self.pid, self.in_pane_group)
    }

    fn set_owner(&mut self, owner: Owner) {
        self.pid = owner.group();
        self.in_pane_group = owner == Owner::Pane;
    }

    /// A pane-bound agent in a state that lasts only as long as its owner does.
    fn ends_with_owner(&self) -> bool {
        self.pane_bound && (self.exit_clears || self.seen || matches!(self.state.as_str(), "running" | "starting"))
    }

    /// The state is `done` but nothing ended: the program is at rest, with nothing to resolve.
    fn is_idle(&self) -> bool {
        self.silent && !self.attention && self.state == "done"
    }

    /// Whether `message` came from the pane's output: any program can print it, so it is shown
    /// as it came and never becomes a prompt for the model (docs/security.md).
    fn untrusted_text(&self) -> bool {
        self.source == "osc" || self.message_from_output
    }

    /// A hook-reported agent as `json` stored it in the pane meta. Its permission requests are
    /// not kept: their hooks were connected to the previous process, and have given up.
    fn from_saved(v: &Value) -> Option<Agent> {
        let text = |k: &str| v.get(k).and_then(Value::as_str).map(String::from);
        let flag = |k: &str| v.get(k).and_then(Value::as_bool).unwrap_or(false);
        let state = text("state").filter(|s| AGENT_STATES.contains(&s.as_str()))?;
        let pane_bound = flag("pane_bound");
        let mut a = Agent {
            message: text("message"),
            since: v.get("since").and_then(Value::as_f64).unwrap_or_else(unix_now),
            attention: flag("attention"),
            session: text("session").filter(|s| crate::layout::safe_session(s)),
            pid: v.get("pid").and_then(Value::as_u64).and_then(|p| u32::try_from(p).ok()),
            in_pane_group: pane_bound && flag("in_pane_group"),
            muted: flag("muted"),
            quiet: flag("quiet"),
            prompt: text("prompt"),
            tool: text("tool"),
            tool_input: text("tool_input"),
            turn_started: v.get("turn_started").and_then(Value::as_f64),
            needs_user: v.get("needs_user").and_then(Value::as_bool),
            settling: flag("settling"),
            pane_bound,
            exit_clears: flag("exit_clears"),
            seen: pane_bound && flag("seen"),
            silent: flag("silent"),
            needs_user_fixed: v.get("needs_user_fixed").and_then(Value::as_bool),
            message_from_output: flag("message_from_output"),
            attention_id: v.get("attention_id").and_then(Value::as_u64),
            choices: parse_choices(v),
            questions: crate::agents::parse_questions(v),
            active_review: flag("active_review"),
            rewrite: text("rewrite").filter(|s| !s.is_empty()),
            rewrite_tried: text("rewrite").is_some_and(|s| !s.is_empty()),
            stalled: flag("stalled"),
            stalled_alerted: flag("stalled_alerted") || flag("stalled"),
            last_turn_id: v.get("last_turn_id").and_then(Value::as_u64),
            // The kind is printed in the decision log: held to a name here too.
            ..Agent::blank(&crate::kinds::normalise(&text("kind")?), &state, if pane_bound && v.get("source").and_then(Value::as_str) == Some("osc") { "osc" } else { "hook" })
        };
        // Stored by a build without the label (before 0.1.31): never unknown while attention is
        // up, here as in `set_agent`. The reply's end wasn't stored, so the message decides.
        if a.attention && a.needs_user.is_none() {
            a.needs_user = Some(a.state != "done" || crate::summary::needs_user_guess(a.message.as_deref(), None));
        }
        // 0.1.38 did not store `osc_blocked`: a hook-reported agent of a kind that speaks OSC
        // 7501, waiting with text from the pane's output, waits because of its own `blocked`.
        let hooked = a.source == "hook" && !a.pane_bound;
        a.osc_blocked = hooked && (flag("osc_blocked") || (crate::kinds::speaks_psp(&a.kind) && a.state == "waiting" && a.message_from_output));
        // A session's start that nothing has followed yet still comes to rest after a restart.
        // 0.1.40 stored no `session_start`: there, a `starting` of a kind whose hooks report
        // one was that hook's, as far as anyone can tell now (a script that named such a kind
        // by hand is taken for it too, once).
        a.session_start = hooked
            && a.state == "starting"
            && v.get("session_start").and_then(Value::as_bool).unwrap_or_else(|| crate::kinds::hooks_report_session_start(&a.kind));
        // An upgrade right after an Interrupt still tells the stopped turn's late hooks from new work.
        a.interrupted_at = v.get("interrupted_at").and_then(Value::as_f64).filter(|_| hooked && a.state == "done");
        // An in-place upgrade during the wait keeps the question, answered or not.
        a.question = v.get("question").filter(|_| hooked && a.kind == "antigravity" && !a.questions.is_empty()).and_then(PendingQuestion::parse);
        // 0.1.38 did not store `worked`, and took every `done` as a turn's end. What it stored
        // in the middle of a turn (working, or waiting), or as a turn's end that is raised or
        // settling, has worked: the `done` that follows the upgrade is a turn's end too.
        a.worked = a.source == "osc"
            && v.get("worked").and_then(Value::as_bool).unwrap_or_else(|| {
                matches!(a.state.as_str(), "running" | "waiting") || (a.state == "done" && !a.silent && (a.attention || a.settling))
            });
        a.tier = match v.get("tier").and_then(Value::as_str) {
            Some("action") => AlertTier::Action,
            Some("review") => AlertTier::Review,
            Some("passive") => AlertTier::Passive,
            _ => {
                if !a.attention || a.muted || a.settling || a.silent {
                    AlertTier::Passive
                } else if matches!(a.state.as_str(), "waiting" | "error") || a.needs_user == Some(true) {
                    AlertTier::Action
                } else if a.state == "done" {
                    AlertTier::Review
                } else {
                    AlertTier::Passive
                }
            }
        };
        Some(a)
    }

    fn json(&self) -> Value {
        self.json_base()
    }

    /// As stored in the pane meta (`from_saved`): what clients get, with what only the daemon
    /// needs.
    fn saved(&self) -> Value {
        let mut v = self.json_base();
        v["pid"] = json!(self.pid);
        if self.pane_bound {
            v["pane_bound"] = json!(true);
            v["exit_clears"] = json!(self.exit_clears);
            v["in_pane_group"] = json!(self.in_pane_group);
            v["seen"] = json!(self.seen);
        }
        // Not only a pane-bound agent's: a hooked agent that went idle stays idle over a restart.
        if self.silent {
            v["silent"] = json!(true);
        }
        if self.osc_blocked {
            v["osc_blocked"] = json!(true);
        }
        // Always for a hooked agent that is starting: a record without it is 0.1.40's
        // (`from_saved`).
        if self.source == "hook" && !self.pane_bound && self.state == "starting" {
            v["session_start"] = json!(self.session_start);
        }
        // As the hook reported it, with whether it was answered: not what clients get, which
        // is there only while it can be answered (`json_base`).
        match &self.question {
            Some(q) => {
                v["question"] = json!({"id": q.id, "count": q.count, "options": q.options, "answered": q.answered});
                if !q.steps.is_empty() {
                    v["question"]["steps"] = q.steps.iter().map(|s| json!({"options": s.options, "multi": s.multi})).collect();
                }
            }
            None => {
                v.as_object_mut().unwrap().remove("question");
            }
        }
        // Always for an `osc` agent: a record without it is 0.1.38's (`from_saved`).
        if self.source == "osc" {
            v["worked"] = json!(self.worked);
        }
        if let Some(n) = self.needs_user_fixed {
            v["needs_user_fixed"] = json!(n);
        }
        if let Some(t) = self.interrupted_at {
            v["interrupted_at"] = json!(t);
        }
        if self.message_from_output {
            v["message_from_output"] = json!(true);
        }
        if self.active_review {
            v["active_review"] = json!(true);
        }
        if let Some(ref rw) = self.rewrite {
            v["rewrite"] = json!(rw);
        }
        if self.stalled_alerted {
            v["stalled_alerted"] = json!(true);
        }
        if let Some(tid) = self.last_turn_id {
            v["last_turn_id"] = json!(tid);
        }
        v
    }

    fn json_base(&self) -> Value {
        let requests: Vec<Value> = self
            .requests
            .iter()
            .map(|r| {
                let mut o = json!({
                    "id": r.id,
                    "tool": r.tool,
                    "summary": r.summary,
                    "req_kind": r.req_kind,
                });
                if !r.choices.is_empty() {
                    o["choices"] = json!(r.choices);
                }
                if !r.questions.is_empty() {
                    o["questions"] = json!(r.questions);
                }
                o
            })
            .collect();
        let mut v = json!({
            "kind": self.kind,
            "state": self.state,
            "source": self.source,
            "message": self.message,
            "since": self.since,
            "attention": self.attention,
            "tier": self.tier.as_str(),
            "attention_id": self.attention_id,
            "muted": self.muted,
            "quiet": self.quiet,
            "prompt": self.prompt,
            "tool": self.tool,
            "tool_input": self.tool_input,
            "turn_started": self.turn_started,
            "requests": requests,
            "session": self.session,
            "summary": self.summary(),
            "summary_pending": self.rewrite_pending,
            "needs_user": self.needs_user,
            "settling": self.settling,
        });
        if !self.choices.is_empty() {
            v["choices"] = json!(self.choices);
        }
        if !self.questions.is_empty() {
            v["questions"] = json!(self.questions);
        }
        // Only while `agent.answer` would take it: the agent waits on its own `blocked`.
        // `answer` lists the ways it can be answered without naming a question, as 0.1.40
        // offered them (none: view only, which a call of several questions always is there).
        // A call of one question is gone once that was answered; a call of several stays for
        // the whole wait, and `step` says which question the screen shows and how that one
        // can be answered (feature `agent.answer.steps`).
        if let Some(q) = self.question.as_ref().filter(|q| self.answerable(q) && (q.count > 1 || !q.answered.contains(&1))) {
            v["question"] = json!({"id": q.id, "answer": self.answer_ways(q), "options": q.options, "count": q.count});
            if let Some(step) = self.step_json(q) {
                v["question"]["step"] = step;
            }
        }
        if self.stalled {
            v["stalled"] = json!(true);
        }
        // Both left out when false. `idle`: the state is `done` but nothing ended: the program
        // is at rest (an OSC 7501 `idle`), with nothing to resolve. `plain_text`: `message` and
        // `summary` came from the pane's output and are shown as they came, never as markup.
        if self.is_idle() {
            v["idle"] = json!(true);
        }
        if self.untrusted_text() {
            v["plain_text"] = json!(true);
        }
        v
    }

    /// The notification text: the rewrite, else the message cleaned of Markdown.
    /// Untrusted output (`osc` or `message_from_output`) is never parsed as markup
    /// (docs/security.md): `summary` is the text itself (trimmed if non-empty).
    /// When a structured `PermissionRequest` is active (`!self.requests.is_empty()`), redundant
    /// `"Claude needs your permission..."` boilerplate is not echoed as `summary`.
    fn summary(&self) -> Option<String> {
        if self.untrusted_text() {
            return self.message.as_deref().map(str::trim).filter(|t| !t.is_empty()).map(String::from);
        }
        self.rewrite.clone().or_else(|| {
            self.message
                .as_deref()
                .filter(|m| self.requests.is_empty() || !is_permission_boilerplate(m))
                .map(crate::summary::plain)
                .filter(|t| !t.is_empty())
        })
    }

    /// What the rewrite is made from.
    fn summary_input(&self) -> crate::summary::Input {
        let waiting = self.state == "waiting";
        let req = self.requests.first().filter(|_| waiting);
        let message = self
            .message
            .as_deref()
            .filter(|m| req.is_none() || !is_permission_boilerplate(m))
            .map(String::from);
        crate::summary::Input {
            kind: self.kind.clone(),
            state: self.state.clone(),
            message,
            prompt: self.prompt.clone(),
            tool: req.map(|r| r.tool.clone()).or(self.tool.clone()).filter(|_| waiting),
            tool_input: req.map(|r| r.summary.clone()).unwrap_or(self.tool_input.clone()).filter(|_| waiting),
            permission: req.is_some_and(|r| r.req_kind != "question"),
            tail: self.tail.clone(),
        }
    }

    /// What a Live Activity following it shows (None: nothing it can show).
    fn live(&self) -> Option<crate::push::Live> {
        let state = match self.state.as_str() {
            "starting" | "running" => "running",
            s @ ("waiting" | "done" | "error") => s,
            _ => return None,
        };
        let since = self.since as u64;
        // Waiting on a permission request: oldest queued request (FIFO), as the alert says it.
        let req = self.requests.first().filter(|_| state == "waiting");
        let (tool, detail) = match (state, req) {
            (_, Some(r)) => (Some(r.tool.clone()), r.summary.clone()),
            ("running" | "waiting", None) => (self.tool.clone(), self.tool_input.clone()),
            _ => (None, None),
        };
        let msg = self.summary().filter(|_| state != "running");
        Some(crate::push::Live {
            kind: self.kind.clone(),
            state: state.into(),
            since,
            started: self.turn_started.map(|t| t as u64).unwrap_or(since),
            tool,
            detail,
            msg,
            src: Some(self.source.into()),
            replyable: Some(self.replyable()),
        })
    }
}

struct Pane {
    id: u64,
    agent: Option<Agent>,
    pid: u32,
    command: Vec<String>,
    cols: u16,
    rows: u16,
    vt: Vt,
    /// After a restart: the muted agent this pane had (kind, pid, session), applied when that
    /// same agent shows up again.
    muted_agent: Option<(String, Option<u32>, Option<String>)>,
    /// Its scrollback was asked for at spawn (`scrollback_lines`); otherwise it follows the
    /// daemon's setting, also when that changes.
    own_scrollback: bool,
    /// Output position the VT has consumed.
    vt_seq: u64,
    /// The output position the peek subscribers' lines were last read at (`send_peeks`).
    peek_seq: u64,
    /// The screen was resized since then: other rows are on it now, without any output.
    peek_resized: bool,
    ring: Ring,
    /// Resizes still to apply while replaying recovered output: (seq, cols, rows).
    replay_resizes: Vec<(u64, u16, u16)>,
    title: Option<String>,
    cwd: Option<String>,
    exited: Option<ExitStatus>,
    subs: HashMap<u64, Sub>,
    last_input_client: Option<u64>,
    /// The client whose viewport sets the pane's size: the one that focused it last
    /// (`pane.focus`, or `pane.subscribe` with a viewport). See "Resize" in docs/protocol.md.
    size_client: Option<u64>,
    /// The client that last typed in or subscribed to the pane: its colors are the ones
    /// applications here get (`pane_palette`).
    colors_client: Option<u64>,
    /// When a client last typed in (or sent focus or mouse reports to) the pane: whether the
    /// user is at it right now (`user_present`).
    last_input_at: Option<Instant>,
    /// When `agent.answer` last sent keys to the pane: the next waits `answer_gap()`.
    last_answer_at: Option<Instant>,
    /// When input the program can act on (`acts_on_program`: keys, a paste, a mouse button's
    /// report; not a focus report or mouse motion) was last written
    /// to the pane, by a client or by `agent.answer` itself: until the pane's output has
    /// followed it and rested, the screen may show what was there before it
    /// (`input_unsettled`).
    last_written_at: Option<Instant>,
    /// Since when the agent's `starting` has been its session's start with nothing following
    /// (`Agent::session_start`): set by the report, and by the first look at one that was
    /// restored (`rest_after_start`), so a restart gives it the whole time again. On this
    /// clock, not the agent's `since`: a step of the wall clock must not keep it starting.
    session_start_at: Option<Instant>,
    /// A reading of the picker's page that offers less than the one clients have (no page, or
    /// the same question with boxes that are not all there), seen once: `question_settle` takes it only when the next
    /// read says the same, so a frame caught half-drawn does not take the step away and bring
    /// it back.
    question_doubt: Option<Option<(usize, crate::picker::Boxes)>>,
    /// Since when the screen may show another page of the picker than the agent's question
    /// says (`PendingQuestion::shown`): read again once the output rests (`question_settle`).
    /// None for every pane whose agent holds no question.
    question_dirty: Option<Instant>,
    /// The hooks waiting on this pane's agent's permission requests, by request id.
    pending: HashMap<String, Pending>,
    snap_seq: u64,
    snap_at: Instant,
    last_output: Instant,
    /// The shell's working directory as last told to clients, when it doesn't report one
    /// itself (OSC 7): polled once a second so a `cd` shows up without other activity.
    polled_cwd: Option<String>,
    /// What its agents did, oldest first (`agent.history`), at most HISTORY_MAX entries; kept
    /// across serve restarts in the pane meta.
    history: VecDeque<Value>,
    /// Brought back after a restart (`{at, agent, session}`, docs/protocol.md "Restore after
    /// restart") until a client dismisses it or the user types in the pane.
    restored: Option<Value>,
    /// When detection last read the session of the pane's Claude Code (`claude_session_of`).
    session_probe: Option<Instant>,
    /// The cwd git info was last looked up for, where its work tree is, and the `git` field
    /// (docs/protocol.md, "Git").
    git_cwd: Option<String>,
    git_loc: Option<crate::git::Location>,
    git: Option<Value>,
    /// The rewrite under way for the agent (`rewrite_pending`), started when it began to
    /// settle, with the agent's `since`: the rise hands it to the push, which waits for it.
    rewrite_rx: Option<(f64, RewriteRx)>,
    /// Limits on what the pane's output may ask for (`on_osc`).
    osc: OscLimit,
    /// What the pane's program says about its progress (OSC 9;4, or OSC 7501 `progress`). It is
    /// the pane's, never an agent's: it makes no agent, alert or `agent` event.
    progress: Option<clotho_vt::Progress>,
    /// Who `progress` ends with (`crate::owner`).
    progress_owner: Owner,
    /// Per-pane notification policy (`notify.set`), persisted across agent exits and restarts.
    notify: NotifyPolicy,
    /// Structured per-pane Turn timeline (`agent.turns`, feature `agent.turns`).
    turns: crate::turns::PaneTurns,
    /// Last PTY output or hook/tool activity, for stalled-agent detection.
    agent_last_activity: Instant,
    /// OSC 133 completed command marks (`pane.commands`, feature `pane.commands`), oldest first.
    commands: VecDeque<CommandMark>,
    next_command_index: u64,
    active_command: Option<ActiveCommand>,
    /// Per-pane asynchronous FIFO paste queue (`pane.paste` / `pane.paste_file`).
    paste_tx: Option<mpsc::Sender<Vec<u8>>>,
    paste_pending: usize,
    /// True once `hang_up` has started closing the pane (stops new/in-flight pastes immediately).
    closing: bool,
}

/// One completed shell command captured from OSC 133 (`A/B/C/D;exit`).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct CommandMark {
    index: u64,
    command: Option<String>,
    started_at: f64,
    ended_at: Option<f64>,
    exit_code: Option<i32>,
    row_start: u64,
    row_end: u64,
}

struct ActiveCommand {
    command: Option<String>,
    started_at: f64,
    row_start: u64,
}

enum TurnGitWork {
    SnapshotBaseline {
        pane: u64,
        turn_id: u64,
        loc: crate::git::Location,
        tx: tokio::sync::watch::Sender<Option<Option<crate::changes::TurnSnapshot>>>,
    },
    FinalizeDelta {
        pane: u64,
        turn_id: u64,
        loc: crate::git::Location,
        baseline: Option<crate::changes::TurnSnapshot>,
        baseline_rx: Option<crate::turns::BaselineRx>,
    },
}

/// What a notification, progress or status sequence in a pane's output asks for (`osc_state`).
#[derive(Clone, Default)]
struct OscReport {
    /// "waiting", "done", "error" or "running".
    state: &'static str,
    message: Option<String>,
    /// The reporting program's name (OSC 7501 `app`), normalised.
    kind: Option<String>,
    /// See `Agent`.
    silent: bool,
    exit_clears: bool,
    /// Remove the pane's `osc` agent instead (OSC 7501 `clear`).
    clear: bool,
    /// A plain notification (OSC 9, 99 or 777), not an OSC 7501 state. A 7501 report without
    /// `app` has no `kind` either, so `kind` alone can't tell them apart.
    notification: bool,
    /// For a report the flip limit held back: its owner as resolved when it arrived. It is that
    /// program's report, not whatever runs when it is applied.
    held_owner: Option<Owner>,
}

/// Rises of `attention` a pane's output may cause in a row; one more is allowed every
/// `osc_refill()`.
const OSC_RISES: u32 = 3;
const OSC_REFILL: Duration = Duration::from_secs(20);
/// Changes of the text while `attention` is up: this many per window.
const OSC_UPDATES: usize = 3;
const OSC_UPDATE_WINDOW: Duration = Duration::from_secs(30);
/// Status changes that raise nothing (working, idle, clear): this many per window; the newest
/// one over that is applied later by the ticker.
const OSC_FLIPS: usize = 10;
const OSC_FLIP_WINDOW: Duration = Duration::from_secs(10);
/// `pane` events for progress, per pane (the clear always goes out at once).
const OSC_PROGRESS_EVERY: Duration = Duration::from_secs(1);

fn osc_refill() -> Duration {
    std::env::var("CLOTHOD_TEST_OSC_REFILL_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(OSC_REFILL)
}

/// Per pane: a program printing in a loop can't flood alerts, pushes or events.
struct OscLimit {
    rises: u32,
    refilled: Instant,
    updates: VecDeque<Instant>,
    flips: VecDeque<Instant>,
    /// The newest status report a limit held back: a flip over the flip limit, or an OSC 7501
    /// state whose rise the bucket refused. `osc_tick` tries it again.
    held: Option<OscReport>,
    /// When a `pane` event last told the progress, and whether a newer value waits.
    progress_at: Option<Instant>,
    progress_dirty: bool,
    /// Reports dropped since `dropped_since`: logged as a count, once per `osc_refill()`.
    dropped: u32,
    dropped_since: Option<Instant>,
    /// Looks in a row (`detect_agent`, once a second) that found nothing to own the pane's
    /// status, and its progress (`owner::still_owned`).
    agent_idle: u8,
    progress_idle: u8,
}

impl OscLimit {
    fn new() -> OscLimit {
        OscLimit { rises: OSC_RISES, refilled: Instant::now(), updates: VecDeque::new(), flips: VecDeque::new(), held: None, progress_at: None, progress_dirty: false, dropped: 0, dropped_since: None, agent_idle: 0, progress_idle: 0 }
    }

    fn rise(&mut self) -> bool {
        let every = osc_refill().max(Duration::from_millis(1));
        let n = (self.refilled.elapsed().as_millis() / every.as_millis()) as u32;
        if n > 0 {
            self.rises = self.rises.saturating_add(n).min(OSC_RISES);
            self.refilled = Instant::now();
        }
        if self.rises == 0 {
            return false;
        }
        // A full bucket refills from its first use, not from long ago.
        if self.rises == OSC_RISES {
            self.refilled = Instant::now();
        }
        self.rises -= 1;
        true
    }

    fn within(times: &mut VecDeque<Instant>, most: usize, window: Duration) -> bool {
        while times.front().is_some_and(|t| t.elapsed() >= window) {
            times.pop_front();
        }
        if times.len() >= most {
            return false;
        }
        times.push_back(Instant::now());
        true
    }

    fn update(&mut self) -> bool {
        Self::within(&mut self.updates, OSC_UPDATES, OSC_UPDATE_WINDOW)
    }

    fn flip(&mut self) -> bool {
        Self::within(&mut self.flips, OSC_FLIPS, OSC_FLIP_WINDOW)
    }

    fn drop_one(&mut self) {
        self.dropped += 1;
        self.dropped_since.get_or_insert_with(Instant::now);
    }
}

type RewriteRx = tokio::sync::watch::Receiver<Option<crate::summary::Rewrite>>;

/// A client that sent input to a pane it shows within this long means the user is at that pane:
/// a turn that ends then raises attention there, but sends no push to the phone.
const PRESENCE: Duration = Duration::from_secs(60);

fn presence() -> Duration {
    std::env::var("CLOTHOD_TEST_PRESENCE_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(PRESENCE)
}

/// A hook's `done` raises attention only after this long without the agent working again: turns
/// that go on by themselves (a background task ending, a queued prompt) don't alert. 0: at once.
const SETTLE: Duration = Duration::from_secs(30);

fn settle() -> Duration {
    std::env::var("CLOTHOD_TEST_SETTLE_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(SETTLE)
}

/// How long a hook-reported agent stays `starting` after its session began, with no other
/// report following, before it comes to rest (`rest_after_start`). Long enough for the prompt
/// a session was started with (`claude "fix it"`, a resumed turn) to bring its own hook first,
/// so that an agent about to work is not shown as idle in between.
const START_REST: Duration = Duration::from_secs(5);

fn start_rest() -> Duration {
    std::env::var("CLOTHOD_TEST_START_REST_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(START_REST)
}

/// Focused Mac on the same pane: Tier-1 `action` holds remote iOS push this long before escalating.
const FOCUSED_HOLD: Duration = Duration::from_secs(20);
/// Mac focused on another pane or `present` (screen unlocked): Tier-1 `action` hold.
const ACTION_HOLD: Duration = Duration::from_secs(45);
/// Mac focused on another pane or `present`: Tier-2 `review` hold.
const REVIEW_HOLD: Duration = Duration::from_secs(120);
/// How long a client's presence heartbeat or legacy `desktop_seen` remains fresh.
const PRESENCE_TTL: Duration = Duration::from_secs(120);

fn env_ms(k: &str) -> Option<Duration> {
    std::env::var(k).ok().and_then(|v| v.parse().ok()).map(Duration::from_millis)
}

fn focused_hold() -> Duration {
    env_ms("CLOTHOD_TEST_FOCUSED_HOLD_MS").or_else(|| env_ms("CLOTHOD_TEST_AT_MAC_MS")).unwrap_or(FOCUSED_HOLD)
}

fn action_hold() -> Duration {
    env_ms("CLOTHOD_TEST_ACTION_HOLD_MS").or_else(|| env_ms("CLOTHOD_TEST_AT_MAC_MS")).unwrap_or(ACTION_HOLD)
}

fn review_hold() -> Duration {
    env_ms("CLOTHOD_TEST_REVIEW_HOLD_MS").or_else(|| env_ms("CLOTHOD_TEST_AT_MAC_MS")).unwrap_or(REVIEW_HOLD)
}

fn presence_ttl() -> Duration {
    env_ms("CLOTHOD_TEST_PRESENCE_TTL_MS")
        .or_else(|| env_ms("CLOTHOD_TEST_AT_MAC_MS").filter(|d| !d.is_zero()))
        .unwrap_or(PRESENCE_TTL)
}

fn parse_choices(p: &Value) -> Vec<String> {
    p.get("choices")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| clotho_vt::printable(s, 80))
                .filter(|s| !s.is_empty())
                .take(crate::agents::MAX_CHOICES)
                .collect()
        })
        .unwrap_or_default()
}

/// Boilerplate permission/input prompts emitted by Claude Code's `Notification` hook that
/// duplicate an active structured `PermissionRequest` (`!a.requests.is_empty()`).
fn is_permission_boilerplate(msg: &str) -> bool {
    let lower = msg.trim().to_ascii_lowercase();
    lower.starts_with("claude needs your permission")
        || lower == "claude needs your input"
        || lower == "claude is waiting for your input"
}

const MAX_ANSWERS: usize = 8;
const ANSWER_VALUE_MAX: usize = 512;

/// Validate optional `answers: { "<question>": "<answer>" }` on `agent.decide`.
fn parse_answers(p: &Value) -> std::result::Result<Option<serde_json::Map<String, Value>>, RpcError> {
    let Some(raw) = p.get("answers").filter(|v| !v.is_null()) else {
        return Ok(None);
    };
    let map = raw.as_object().ok_or_else(|| err("bad_request", "answers must be an object of string values"))?;
    if map.len() > MAX_ANSWERS {
        return Err(err("bad_request", format!("answers must have at most {MAX_ANSWERS} entries")));
    }
    let mut out = serde_json::Map::with_capacity(map.len());
    for (k, v) in map {
        let Some(val_str) = v.as_str() else {
            return Err(err("bad_request", "answers values must be strings"));
        };
        if k.chars().count() > crate::agents::QUESTION_MAX {
            return Err(err("bad_request", format!("answers key exceeds {} characters", crate::agents::QUESTION_MAX)));
        }
        let key = clotho_vt::printable(k, crate::agents::QUESTION_MAX);
        if key.trim().is_empty() {
            return Err(err("bad_request", "answers keys must be non-empty"));
        }
        if val_str.chars().count() > ANSWER_VALUE_MAX {
            return Err(err("bad_request", format!("answers value exceeds {ANSWER_VALUE_MAX} characters")));
        }
        let clean_val: String = val_str.chars().filter(|&c| c == '\n' || c == '\t' || !c.is_control()).collect();
        out.insert(key, Value::String(clean_val));
    }
    Ok(Some(out))
}

/// Longest `tail` kept from an `agent.report` (chars, its end).
const AGENT_TAIL_MAX: usize = 600;

/// A request id no one can guess from another (the socket is the user's alone; this keeps a
/// stale id from ever naming a newer request).
fn request_id() -> String {
    use std::hash::{BuildHasher, Hasher};
    static N: AtomicU64 = AtomicU64::new(0);
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u64(N.fetch_add(1, Ordering::Relaxed));
    h.write_u128(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos());
    format!("{:016x}", h.finish())
}

/// Longest prompt line and tool description kept for an agent's turn (chars).
const AGENT_PROMPT_MAX: usize = 120;
const AGENT_TOOL_MAX: usize = 160;
const AGENT_TOOL_NAME_MAX: usize = 64;

/// Entries kept per pane by `agent.history`.
const HISTORY_MAX: usize = 200;
/// Longest agent message kept in history (chars).
const HISTORY_MESSAGE: usize = 300;

/// The fields that make two history entries the same (`at` and `event` aside).
fn history_key(e: &Value) -> [&Value; 10] {
    ["kind", "state", "message", "session", "source", "guess", "attention", "muted", "idle", "plain_text"].map(|k| e.get(k).unwrap_or(&Value::Null))
}

impl Pane {
    /// Log the pane's agent as it is now, unless nothing that matters changed.
    fn record(&mut self, event: &str, from: Option<&str>, gone: Option<&Agent>) {
        let a = self.agent.as_ref().or(gone);
        let Some(a) = a else { return };
        let message = a.message.as_ref().filter(|_| gone.is_none()).map(|m| m.chars().take(HISTORY_MESSAGE).collect::<String>());
        let mut e = json!({
            "at": unix_now(), "event": event, "kind": a.kind,
            "state": if gone.is_some() { Value::Null } else { json!(a.state) },
            "from": from, "message": message, "session": a.session, "pid": a.pid,
            "source": a.source, "guess": a.guess, "attention": gone.is_none() && a.attention, "muted": a.muted,
        });
        // As on the agent (`json_base`): both left out when false.
        if gone.is_none() && a.is_idle() {
            e["idle"] = json!(true);
        }
        if gone.is_none() && a.untrusted_text() {
            e["plain_text"] = json!(true);
        }
        if self.history.back().is_some_and(|last| history_key(last) == history_key(&e)) {
            return;
        }
        if self.history.len() == HISTORY_MAX {
            self.history.pop_front();
        }
        self.history.push_back(e);
    }
}

impl Pane {
    /// Retire the agent's requests that `which` picks: their hooks exit with no decision, so
    /// the agent's own dialog (which shows all along) takes over. True if any went.
    fn retire(&mut self, which: impl Fn(&Request) -> bool) -> bool {
        let Some(a) = self.agent.as_mut() else {
            for (_, p) in self.pending.drain() {
                let _ = p.tx.send(json!({"retired": true}));
            }
            return false;
        };
        let before = a.requests.len();
        let pending = &mut self.pending;
        a.requests.retain(|r| {
            if !which(r) {
                return true;
            }
            if let Some(p) = pending.remove(&r.id) {
                let _ = p.tx.send(json!({"retired": true}));
            }
            false
        });
        if a.requests.len() != before && a.state == "waiting" {
            if let Some(head) = a.requests.first() {
                a.tool = Some(head.tool.clone());
                a.tool_input = head.summary.clone();
                a.choices = head.choices.clone();
                a.questions = head.questions.clone();
            }
        }
        a.requests.len() != before
    }

    /// Whether input was written to the pane that its screen may not show yet: `agent.answer`
    /// reads nothing from such a screen (a key typed in the terminal may have turned the
    /// picker's page, and the heading read would be the one before). It has caught up once
    /// output came after the last input and has rested for `QUESTION_SETTLE`, as the step check
    /// wants it (`question_settle`). A key the program ignores draws nothing, so past
    /// `ANSWER_AFTER_INPUT_MAX` the screen counts as it stands.
    fn input_unsettled(&self) -> bool {
        let Some(at) = self.last_written_at else { return false };
        if at.elapsed() >= ANSWER_AFTER_INPUT_MAX {
            return false;
        }
        !(self.last_output > at && self.last_output.elapsed() >= QUESTION_SETTLE)
    }

    /// A client showing this pane sent it input within `presence()`.
    fn user_present(&self) -> bool {
        self.last_input_at.is_some_and(|at| at.elapsed() < presence()) && self.last_input_client.is_some_and(|c| self.subs.contains_key(&c))
    }

    fn new(info: &PaneInfo, scrollback: usize, own_scrollback: bool, replay_limit: usize) -> Pane {
        Pane {
            id: info.pane,
            agent: None,
            pid: info.pid,
            command: info.command.clone(),
            cols: info.cols,
            rows: info.rows,
            vt: Vt::with_scrollback(info.cols, info.rows, scrollback),
            muted_agent: None,
            own_scrollback,
            vt_seq: info.seq_start,
            peek_seq: info.seq_start,
            peek_resized: false,
            ring: {
                // Only for replays to clients, which are capped at `replay_limit` (the holder
                // keeps the 4 MiB buffer for recovery).
                let mut r = Ring::new(replay_limit);
                r.reset(info.seq_start);
                r
            },
            replay_resizes: Vec::new(),
            title: None,
            cwd: None,
            exited: info.exited,
            subs: HashMap::new(),
            last_input_client: None,
            size_client: None,
            colors_client: None,
            last_input_at: None,
            last_answer_at: None,
            last_written_at: None,
            session_start_at: None,
            question_doubt: None,
            question_dirty: None,
            pending: HashMap::new(),
            snap_seq: 0,
            snap_at: Instant::now(),
            last_output: Instant::now(),
            polled_cwd: None,
            history: VecDeque::new(),
            restored: None,
            session_probe: None,
            git_cwd: None,
            git_loc: None,
            git: None,
            rewrite_rx: None,
            osc: OscLimit::new(),
            progress: None,
            progress_owner: Owner::Unknown,
            notify: NotifyPolicy::default(),
            turns: crate::turns::PaneTurns::new(),
            agent_last_activity: Instant::now(),
            commands: VecDeque::new(),
            next_command_index: 1,
            active_command: None,
            paste_tx: None,
            paste_pending: 0,
            closing: false,
        }
    }

    fn json(&self) -> Value {
        let cwd = self
            .cwd
            .clone()
            .or_else(|| platform::process_cwd(self.pid).map(|p| p.to_string_lossy().into_owned()));
        json!({
            "id": self.id,
            "cols": self.cols,
            "rows": self.rows,
            "pid": self.pid,
            "command": self.command,
            "title": self.title,
            "cwd": cwd,
            "seq": self.ring.end(),
            "exited": self.exited,
            "scrollback_lines": self.vt.scrollback(),
            "agent": self.agent.as_ref().map(Agent::json),
            "progress": self.progress.map(|p| {
                let state = match p.state {
                    clotho_vt::ProgressState::Running => "running",
                    clotho_vt::ProgressState::Error => "error",
                    clotho_vt::ProgressState::Indeterminate => "indeterminate",
                    clotho_vt::ProgressState::Paused => "paused",
                };
                json!({"state": state, "percent": p.percent})
            }),
            "restored": self.restored,
            "git": self.git,
            "notify_mode": self.notify.mode,
            "watch_once": self.notify.watch_once,
            "snooze_until": self.notify.snooze_until,
        })
    }
}

/// Where a pane is, for alerts: its Workspace, its Tab's own title, the Tab's active pane,
/// and its Workspace's notification policy (cached here so `set_agent` never takes the model lock).
#[derive(Clone, Default)]
struct Place {
    workspace_id: Option<u64>,
    workspace: Option<String>,
    tab: Option<String>,
    active_pane: Option<u64>,
    workspace_notify: NotifyPolicy,
}

pub struct Daemon {
    dir: PathBuf,
    instance: String,
    /// Install id of this program (computed once).
    build: String,
    /// The holder's welcome: pid, version, protocol, exe (reported in `hello`).
    holder_info: Value,
    holder_pid: u32,
    started_at: Instant,
    /// Largest gap a reconnecting client receives as `replay` instead of `snapshot`
    /// (`limits.replay_limit_bytes` in `config.toml`, default 2 MiB, capped at 4 MiB).
    replay_limit: usize,
    holder: HolderTx,
    model: Mutex<Model>,
    rev: AtomicU64,
    panes: Mutex<HashMap<u64, Arc<Mutex<Pane>>>>,
    /// Spawns waiting for the holder, with the scrollback their pane asked for.
    spawns: Mutex<HashMap<u64, (oneshot::Sender<Result<PaneInfo, String>>, Option<usize>)>>,
    /// Lines of history a pane keeps unless its spawn asked otherwise (config `scrollback_lines`,
    /// changed at runtime by `settings.set`).
    scrollback: AtomicUsize,
    /// Per-pane settings from the stored state, for rebuilding those panes during recovery:
    /// (lines, asked for at spawn).
    recovered_scrollback: HashMap<u64, (usize, bool)>,
    next_req: AtomicU64,
    clients: Mutex<HashMap<u64, Arc<Client>>>,
    next_client: AtomicU64,
    /// Replies from the VTs go to the PTYs only once recovery is done.
    live: AtomicBool,
    dirty: AtomicBool,
    stop: Notify,
    shutdown_all: AtomicBool,
    had_real_client: AtomicBool,
    /// Orders `client.colors` calls: the latest setter's colors apply where no client is using
    /// a pane.
    colors_seq: AtomicU64,
    push: Arc<crate::push::Push>,
    /// Each pane's workspace name and tab title, for push alerts (refreshed with every persist,
    /// so reading it never needs the model's lock while a pane's is held).
    places: Mutex<HashMap<u64, Place>>,
    /// The saved layout file, if this instance keeps one.
    layout: Option<LayoutWriter>,
    git: Mutex<GitCache>,
    /// At most this many `gh` lookups at once.
    gh_slots: Arc<tokio::sync::Semaphore>,
    /// At most this many git jobs at once: `changes` refreshes, `git.changes` and `git.diff`.
    git_slots: Arc<tokio::sync::Semaphore>,
    /// Notification text rewrites (crate::summary; setting `notification_rewrite`).
    summary: Arc<crate::summary::Summarizer>,
    /// This daemon, for tasks that come back to it later.
    me: std::sync::OnceLock<std::sync::Weak<Daemon>>,
    /// When a Mac app's user was last seen at it (and which client): typing in a pane, or the app
    /// saying so (`client.active`, no pane), and which client.
    desktop_seen: Mutex<Option<(Instant, u64)>>,
    /// Minimum turn duration (seconds) for plain `done` significance gate (`settings.get`/`set`).
    min_turn_secs: AtomicU64,
    /// Effective minimum turn duration in ms (may be overridden by `CLOTHOD_TEST_MIN_TURN_MS` until
    /// updated by `settings.set`).
    min_turn_ms: AtomicU64,
    /// Machine-level notification policy (`notify.set { scope: "machine" }`).
    machine_notify: Mutex<NotifyPolicy>,
    /// Monotonic id stamped on each attention rise (`agent.resolved`).
    next_attention_id: AtomicU64,
    /// Structured turn timeline async JSONL persistence (`<state_dir>/turns`).
    turns: Arc<crate::turns::TurnStore>,
    /// Stall detection timeout (seconds, 0 disables; `settings.get`/`set`).
    stall_timeout_secs: AtomicU64,
    /// Effective stall detection timeout in ms (`CLOTHOD_TEST_STALL_MS` override until updated).
    stall_timeout_ms: AtomicU64,
}

/// Work trees panes are in, and pull request lookups, shared by every pane on them.
#[derive(Default)]
struct GitCache {
    /// By git dir: what was last read.
    repos: HashMap<PathBuf, crate::git::Info>,
    /// By (owner/name, branch).
    prs: HashMap<(String, String), PrEntry>,
    /// By git dir: the `changes` summary and when to read it again.
    changes: HashMap<PathBuf, ChangesEntry>,
}

/// What a work tree's `changes` summary depends on that can be read from files: HEAD's text,
/// the commit it is at, the base branch (name and commit), and when the index was last written.
type ChangesKey = (String, Option<String>, Option<(String, String)>, Option<std::time::SystemTime>);

struct ChangesEntry {
    /// `None` until the first run ends (`changes_reason: "pending"`).
    value: Option<crate::changes::Summary>,
    key: Option<ChangesKey>,
    /// When the last run started; `None` before the first.
    at: Option<Instant>,
    /// How long the last run spent in git.
    took: Duration,
    running: bool,
    /// Something changed since the last run started: the next one is due.
    dirty: bool,
}

/// A work tree's `changes` are read again at most this often (and never more often than ten
/// times the last run's duration), and only while a client is subscribed to events.
fn git_refresh() -> Duration {
    std::env::var("CLOTHOD_TEST_GIT_REFRESH_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(Duration::from_secs(3))
}
/// ...and at least this often while one is, whatever was or wasn't noticed: an edit made
/// outside any pane changes nothing the daemon watches.
const GIT_REFRESH_MAX: Duration = Duration::from_secs(15);
/// Without a usable git a run can't succeed until one is installed: looked at again this often.
const GIT_RETRY: Duration = Duration::from_secs(60);
/// The whole of one `git.changes` or `git.diff`, the wait for a slot included.
const GIT_REQUEST: Duration = Duration::from_secs(10);

/// The `changes` summary a `git.changes` reply amounts to (the same numbers, without a second
/// run): see `crate::changes::summary`.
fn summary_of(list: &Value) -> crate::changes::Summary {
    let group = |g: &Value| json!({"files": g["total"], "added": g["added"], "removed": g["removed"]});
    let branch = match &list["branch_changes"] {
        Value::Null => Value::Null,
        b => {
            let mut v = group(b);
            v["base"] = b["base"].clone();
            v["commits"] = b["commits"].clone();
            v
        }
    };
    // No base and no merge base are not failures: the summary has no reason for them.
    let reason = list["branch_reason"].as_str().filter(|r| !["no_base", "no_merge_base"].contains(r));
    crate::changes::Summary { changes: Some(json!({"uncommitted": group(&list["uncommitted"]), "branch": branch, "reason": reason, "token": list["token"]})), reason: None }
}

/// Whether a repository keeps its refs in a reftable: HEAD and the refs can't be read from
/// files there, so nothing is compared rather than compared with the wrong commit.
fn unreadable_refs(loc: &crate::git::Location) -> bool {
    loc.commondir.join("reftable").is_dir()
}

struct PrEntry {
    /// `None` until the first lookup ends.
    result: Option<Result<Option<crate::git::Pr>, &'static str>>,
    at: Instant,
    running: bool,
}

/// A branch's PR is looked up again at most this often, and only while a client shows a pane
/// on it.
fn pr_refresh() -> Duration {
    std::env::var("CLOTHOD_TEST_PR_REFRESH_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(Duration::from_secs(300))
}
const GH_TIMEOUT: Duration = Duration::from_secs(5);

/// Writes the layout file (`crate::layout`) when it changes: debounced, and held back for a
/// while after a pane exits, so a shutdown that ends the shells before clothod doesn't save an
/// emptied layout over the real one.
struct LayoutWriter {
    path: PathBuf,
    host: String,
    runtime_dir: String,
    st: Mutex<LayoutState>,
}

#[derive(Default)]
struct LayoutState {
    /// Off until a restore (if any) is done, so the empty model of a fresh start isn't saved.
    enabled: bool,
    written: Option<crate::layout::Saved>,
    pending: Option<(crate::layout::Saved, Instant)>,
    last_exit: Option<Instant>,
    /// Agent sessions the file had for panes of an adopted holder, by pane: kept while an agent
    /// of that kind without a session of its own (a detected one) is in the pane. A serve
    /// before 0.1.22 didn't keep agents across restarts, so after upgrading from one this is
    /// all that knows them until each agent's next hook.
    hints: HashMap<u64, crate::layout::SavedAgent>,
    /// Until then a pane without an agent keeps its hint: detection hasn't looked yet.
    hints_until: Option<Instant>,
    /// Each pane's last saved agent, and since when the pane has had none (`agent_gone_quiet`).
    agents: HashMap<u64, (crate::layout::SavedAgent, Option<Instant>)>,
}

/// A layout change is written once nothing changed for this long.
const LAYOUT_DEBOUNCE: Duration = Duration::from_millis(500);
/// And not until this long after a pane exited.
const LAYOUT_EXIT_QUIET: Duration = Duration::from_secs(5);

/// A pane's agent stays in the file this long after it left a shell that lives on. A reboot or
/// logout ends the agents first (they quit on the SIGTERM; an interactive shell ignores it)
/// and clothod a moment later: the session must survive that. An agent the user quits is
/// forgotten once this has passed.
fn agent_gone_quiet() -> Duration {
    std::env::var("CLOTHOD_TEST_AGENT_GONE_MS").ok().and_then(|v| v.parse().ok()).map(Duration::from_millis).unwrap_or(Duration::from_secs(10))
}

/// Detection reads a Claude Code's session record at most this often.
const CLAUDE_SESSION_PROBE: Duration = Duration::from_secs(5);

impl LayoutWriter {
    fn offer(&self, saved: crate::layout::Saved) {
        let mut st = self.st.lock().unwrap();
        if !st.enabled || st.written.as_ref() == Some(&saved) || st.pending.as_ref().is_some_and(|p| p.0 == saved) {
            return;
        }
        st.pending = Some((saved, Instant::now()));
    }

    /// Whether an agent's time in the file after it left is up (the layout must be offered
    /// again to drop it: nothing else may change).
    fn agent_gone_due(&self) -> bool {
        let quiet = agent_gone_quiet();
        self.st.lock().unwrap().agents.values().any(|(_, gone)| gone.is_some_and(|t| t.elapsed() >= quiet))
    }

    /// Remove the saved layout and write no more (the daemon is shutting down).
    fn forget(&self) {
        let mut st = self.st.lock().unwrap();
        st.enabled = false;
        st.pending = None;
        crate::layout::forget(&self.path);
        log(format_args!("layout: forgot {}", self.path.display()));
    }

    /// Write what's pending if it settled (or `now`, skipping the debounce), unless a pane
    /// exited recently.
    fn flush(&self, now: bool) {
        let mut st = self.st.lock().unwrap();
        let Some((_, at)) = st.pending.as_ref() else { return };
        if !now && at.elapsed() < LAYOUT_DEBOUNCE {
            return;
        }
        if st.last_exit.is_some_and(|e| e.elapsed() < LAYOUT_EXIT_QUIET) {
            return;
        }
        let (saved, _) = st.pending.take().unwrap();
        let mut out = saved.clone();
        out.saved_at = unix_now();
        match serde_json::to_string(&out).map_err(std::io::Error::other).and_then(|t| crate::layout::write(&self.path, &t)) {
            Ok(()) => st.written = Some(saved),
            Err(e) => log(format_args!("layout: writing {} failed: {e}", self.path.display())),
        }
    }
}

#[derive(Debug)]
struct RpcError {
    code: &'static str,
    message: String,
}

fn err(code: &'static str, message: impl Into<String>) -> RpcError {
    RpcError { code, message: message.into() }
}

impl From<anyhow::Error> for RpcError {
    fn from(e: anyhow::Error) -> Self {
        err("internal", format!("{e:#}"))
    }
}

type RpcResult = std::result::Result<Value, RpcError>;

/// Spawn options shared by every method that creates a pane.
struct SpawnOpts {
    command: Vec<String>,
    cwd: Option<String>,
    env: Vec<(String, String)>,
    cols: u16,
    rows: u16,
    scrollback: Option<usize>,
}

fn default_shell() -> Vec<String> {
    let shell = std::env::var("SHELL").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "/bin/sh".into());
    vec![shell, "-l".into()]
}

impl SpawnOpts {
    fn from_params(p: &Value) -> std::result::Result<SpawnOpts, RpcError> {
        let command = match p.get("command") {
            None | Some(Value::Null) => default_shell(),
            Some(Value::Array(a)) => {
                let cmd: Option<Vec<String>> = a.iter().map(|v| v.as_str().map(String::from)).collect();
                cmd.filter(|c| !c.is_empty()).ok_or_else(|| err("bad_request", "command must be a non-empty array of strings"))?
            }
            _ => return Err(err("bad_request", "command must be an array")),
        };
        // The client's own extras; the terminal's variables are added for every spawn
        // (`pane_env`).
        let mut env = Vec::new();
        if let Some(Value::Object(m)) = p.get("env") {
            for (k, v) in m {
                if let Some(v) = v.as_str() {
                    env.push((k.clone(), v.to_string()));
                }
            }
        }
        Ok(SpawnOpts {
            command,
            cwd: p.get("cwd").and_then(Value::as_str).map(String::from),
            env,
            cols: p.get("cols").and_then(Value::as_u64).map_or(80, |v| v.clamp(2, 1000) as u16),
            rows: p.get("rows").and_then(Value::as_u64).map_or(24, |v| v.clamp(1, 1000) as u16),
            scrollback: match p.get("scrollback_lines") {
                None | Some(Value::Null) => None,
                Some(v) => Some(v.as_u64().filter(|n| *n as usize <= crate::config::MAX_SCROLLBACK).ok_or_else(|| {
                    err("bad_request", format!("scrollback_lines must be 0..={}", crate::config::MAX_SCROLLBACK))
                })? as usize),
            },
        })
    }
}

/// What every pane's process gets on top of the holder's environment, whichever way it was
/// started (a client's new tab or split, a restore after a restart, an agent resumed there):
/// what a terminal sets. The daemon may have been started by launchd or systemd at login with a
/// bare environment, so nothing here may come from it alone. A spawn's own `env` goes after,
/// and wins.
fn pane_env(extra: Vec<(String, String)>) -> Vec<(String, String)> {
    let mut env = vec![
        ("TERM".to_string(), "xterm-256color".to_string()),
        ("COLORTERM".into(), "truecolor".into()),
        ("TERM_PROGRAM".into(), "clotho".into()),
        ("TERM_PROGRAM_VERSION".into(), env!("CARGO_PKG_VERSION").into()),
    ];
    // A locale, as Terminal and other terminals set one: the daemon's own if it has one, else
    // a UTF-8 one (without it, programs fall back to ASCII).
    let has = |k: &str| std::env::var(k).is_ok_and(|v| !v.is_empty());
    if !["LANG", "LC_ALL", "LC_CTYPE"].iter().any(|k| has(k)) {
        env.push(("LANG".into(), default_lang().to_string()));
    }
    env.extend(extra);
    env
}

/// The UTF-8 locale for panes when the daemon has none: on macOS the user's region (as Terminal
/// does), else en_US.UTF-8; on Linux C.UTF-8 (in glibc and musl).
fn default_lang() -> &'static str {
    static LANG: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    LANG.get_or_init(|| {
        if cfg!(target_os = "macos") {
            let region = std::process::Command::new("/usr/bin/defaults")
                .args(["read", "-g", "AppleLocale"])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().split('@').next().unwrap_or_default().to_string())
                .map(|r| format!("{r}.UTF-8"))
                .filter(|l| Path::new("/usr/share/locale").join(l).is_dir());
            region.unwrap_or_else(|| "en_US.UTF-8".into())
        } else {
            "C.UTF-8".into()
        }
    })
}

fn param_u64(p: &Value, key: &str) -> std::result::Result<u64, RpcError> {
    p.get(key).and_then(Value::as_u64).ok_or_else(|| err("bad_request", format!("missing integer param `{key}`")))
}

/// A position (`index`): a non-negative integer; past the end is clamped by the caller.
fn param_index(p: &Value) -> std::result::Result<usize, RpcError> {
    let i = p.get("index").and_then(Value::as_u64).ok_or_else(|| err("bad_request", "index must be a non-negative integer"))?;
    Ok(usize::try_from(i).unwrap_or(usize::MAX))
}

fn param_size(p: &Value) -> std::result::Result<(u16, u16), RpcError> {
    let cols = param_u64(p, "cols")?.clamp(2, 1000) as u16;
    let rows = param_u64(p, "rows")?.clamp(1, 1000) as u16;
    Ok((cols, rows))
}

pub fn socket_path(dir: &Path) -> PathBuf {
    dir.join(SOCKET_NAME)
}

/// Run the daemon in `dir` until stopped.
pub async fn serve(dir: PathBuf) -> Result<()> {
    platform::check_socket_path(&socket_path(&dir)).map_err(anyhow::Error::msg)?;
    platform::check_socket_path(&clotho_holder::socket_path(&dir)).map_err(anyhow::Error::msg)?;
    // The lock keeps a second serve out from the start. The socket is bound only once the
    // holder accepted us: a connectable socket tells `start` the daemon is up, which must not
    // happen for a serve that is about to refuse an incompatible holder and exit.
    let lock_path = dir.join("clothod.lock");
    let lock = clotho_proto::listen::lock(&lock_path).map_err(|e| anyhow!("clothod is already running in {} ({e})", dir.display()))?;
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
    // Tests: a serve that takes this long to come up (a slow recovery), once.
    let delay = dir.join("CLOTHOD_TEST_START_DELAY_MS");
    if let Some(ms) = std::fs::read_to_string(&delay).ok().and_then(|v| v.trim().parse::<u64>().ok()) {
        let _ = std::fs::remove_file(&delay);
        tokio::time::sleep(Duration::from_millis(ms)).await;
    }

    // A holder that is shutting down may still accept and then close without a welcome; retry.
    // A holder running another build that can upgrade in place is upgraded to ours first, so
    // the machine runs one build (shells are kept: same process, same PTYs).
    let own_exe = std::env::current_exe()?;
    let own_build = platform::build_id(&own_exe).unwrap_or_default();
    let mut attempt = 0;
    let mut tried_upgrade = false;
    let (mut hrd, mut hwr, first) = loop {
        let stream = connect_holder(&dir).await?;
        let (mut rd, mut wr) = stream.into_split();
        let hello = ToHolder::Hello { protocol: HOLDER_PROTOCOL, version: Some(env!("CARGO_PKG_VERSION").into()) };
        wr.write_all(&Frame::Json(serde_json::to_value(&hello)?).encode()).await?;
        let f = match read_frame(&mut rd).await {
            Ok(Some(f)) => f,
            Ok(None) | Err(_) if attempt < 25 => {
                attempt += 1;
                tokio::time::sleep(Duration::from_millis(200)).await;
                continue;
            }
            other => bail!("expected welcome from holder, got {other:?}"),
        };
        let upgradable = match &f {
            Frame::Json(v) => match serde_json::from_value::<FromHolder>(v.clone()) {
                Ok(FromHolder::Welcome { build: Some(b), upgrade_formats, .. }) => !upgrade_formats.is_empty() && b != own_build,
                _ => false,
            },
            _ => false,
        };
        if upgradable && !tried_upgrade && std::env::var_os("CLOTHOD_NO_HOLDER_UPGRADE").is_none() {
            tried_upgrade = true;
            let up = ToHolder::Upgrade { id: 1, exe: own_exe.to_string_lossy().into_owned() };
            wr.write_all(&Frame::Json(serde_json::to_value(&up)?).encode()).await?;
            // Success: the connection closes when the image is replaced. Failure: an Error.
            loop {
                match read_frame(&mut rd).await {
                    Ok(Some(Frame::Json(v))) => {
                        if let Ok(FromHolder::Error { id: 1, message }) = serde_json::from_value::<FromHolder>(v) {
                            eprintln!("clothod: holder kept its build: {message}");
                            break;
                        }
                    }
                    Ok(Some(_)) => {}
                    Ok(None) | Err(_) => {
                        eprintln!("clothod: holder upgraded itself in place to {own_build}");
                        break;
                    }
                }
            }
            continue; // reconnect: a fresh welcome (and recovery) from whichever image runs now
        }
        break (rd, wr, f);
    };
    let (htx, mut hrx) = mpsc::unbounded_channel::<Vec<u8>>();
    let htx = HolderTx { tx: htx, queued: Arc::new(AtomicUsize::new(0)) };
    let holder_queued = htx.queued.clone();
    let holder_writer = tokio::spawn(async move {
        while let Some(buf) = hrx.recv().await {
            // An empty buffer is the "flush and close" marker sent on exit.
            if buf.is_empty() || hwr.write_all(&buf).await.is_err() {
                break;
            }
            holder_queued.fetch_sub(buf.len(), Ordering::Relaxed);
        }
        let _ = hwr.shutdown().await;
    });

    let (instance, state, holder_info, holder_pid) = match Some(first) {
        Some(Frame::Json(v)) => match serde_json::from_value::<FromHolder>(v)? {
            FromHolder::Welcome { instance, state, pid, protocol, version, exe, build, upgrade_formats, namespace } => {
                // Outdated: not this build. Legacy holders (no in-place upgrade) stay so until
                // a full restart; the apps ask the user for it.
                let outdated = build.as_deref() != Some(own_build.as_str());
                let info = json!({"pid": pid, "version": version, "protocol": protocol, "exe": exe, "build": build,
                    "can_upgrade": !upgrade_formats.is_empty(), "outdated": outdated, "namespace": namespace});
                if !(HOLDER_PROTOCOL_MIN..=HOLDER_PROTOCOL).contains(&protocol) {
                    // Leave the holder and its shells alone: dropping the connection without
                    // sending anything else changes nothing there.
                    bail!(
                        "{INCOMPATIBLE}: the running PTY holder (pid {pid}, version {version}, holder protocol {protocol}, {}) \
                         cannot be driven by this clothod {} (holder protocols {HOLDER_PROTOCOL_MIN}..={HOLDER_PROTOCOL}). \
                         Its shells are untouched. To finish upgrading, restart sessions: `clothod shutdown` (ends every \
                         shell), then `clothod start`. Or keep using the old clothod: {}",
                        exe.as_deref().unwrap_or("unknown executable"),
                        env!("CARGO_PKG_VERSION"),
                        exe.as_deref().unwrap_or("?"),
                    );
                }
                eprintln!("clothod: connected to holder {pid} version {version} protocol {protocol} (instance {instance})");
                if let Some(ns) = platform::launchd_namespace() {
                    eprintln!("clothod: launchd namespace: serve {ns}, holder {}", namespace.as_deref().unwrap_or("unknown"));
                }
                (instance, state, info, pid)
            }
            other => bail!("expected welcome from holder, got {other:?}"),
        },
        other => bail!("expected welcome from holder, got {other:?}"),
    };

    let scrollback = crate::config::scrollback_lines();
    let replay_limit = crate::config::replay_limit_bytes();
    let min_turn_secs = crate::config::min_turn_secs();
    let min_turn_ms = env_ms("CLOTHOD_TEST_MIN_TURN_MS").map(|d| d.as_millis() as u64).unwrap_or(min_turn_secs * 1000);
    let stall_timeout_secs = crate::config::stall_timeout_secs();
    let stall_timeout_ms = env_ms("CLOTHOD_TEST_STALL_MS").map(|d| d.as_millis() as u64).unwrap_or(stall_timeout_secs * 1000);
    let state_base = if platform::ephemeral().is_some() { dir.clone() } else { platform::log_dir(&dir) };
    let machine_notify = NotifyPolicy {
        mode: Some(crate::config::notify_mode()),
        watch_once: false,
        snooze_until: crate::config::snooze_until(),
    };
    let d = Arc::new(Daemon {
        dir: dir.clone(),
        instance,
        build: own_build.clone(),
        holder_info,
        holder_pid,
        started_at: Instant::now(),
        replay_limit,
        holder: htx,
        model: Mutex::new(Model::default()),
        rev: AtomicU64::new(1),
        panes: Mutex::new(HashMap::new()),
        spawns: Mutex::new(HashMap::new()),
        scrollback: AtomicUsize::new(scrollback),
        recovered_scrollback: state
            .as_ref()
            .and_then(|s| s.get("meta"))
            .and_then(Value::as_object)
            .map(|m| {
                m.iter()
                    .filter_map(|(id, v)| {
                        let n = (v.get("scrollback_lines")?.as_u64()? as usize).min(crate::config::MAX_SCROLLBACK);
                        // State from before `scrollback_own`: a pane with another value than
                        // the config's asked for it.
                        let own = v.get("scrollback_own").and_then(Value::as_bool).unwrap_or(n != scrollback);
                        Some((id.parse().ok()?, (n, own)))
                    })
                    .collect()
            })
            .unwrap_or_default(),
        next_req: AtomicU64::new(1),
        clients: Mutex::new(HashMap::new()),
        next_client: AtomicU64::new(1),
        live: AtomicBool::new(false),
        dirty: AtomicBool::new(false),
        stop: Notify::new(),
        shutdown_all: AtomicBool::new(false),
        had_real_client: AtomicBool::new(false),
        colors_seq: AtomicU64::new(0),
        // Ephemeral (test) instances keep registrations with themselves, so they go away together.
        places: Mutex::new(HashMap::new()),
        push: crate::push::Push::load(&state_base),
        git: Mutex::new(GitCache::default()),
        gh_slots: Arc::new(tokio::sync::Semaphore::new(2)),
        git_slots: Arc::new(tokio::sync::Semaphore::new(2)),
        summary: crate::summary::Summarizer::new(&dir, crate::config::notification_rewrite()),
        me: std::sync::OnceLock::new(),
        desktop_seen: Mutex::new(None),
        min_turn_secs: AtomicU64::new(min_turn_secs),
        min_turn_ms: AtomicU64::new(min_turn_ms),
        machine_notify: Mutex::new(machine_notify),
        next_attention_id: AtomicU64::new(1),
        turns: Arc::new(crate::turns::TurnStore::new(state_base.join("turns"))),
        stall_timeout_secs: AtomicU64::new(stall_timeout_secs),
        stall_timeout_ms: AtomicU64::new(stall_timeout_ms),
        layout: crate::layout::path().map(|path| LayoutWriter {
            path,
            host: platform::hostname(),
            runtime_dir: dir.to_string_lossy().into_owned(),
            st: Mutex::new(LayoutState::default()),
        }),
    });
    let _ = d.me.set(Arc::downgrade(&d));
    // A push held at the Mac is stored with its pane as the hold begins, and gone from the
    // store as it ends: a restart holds it again for the time left, and never sends one twice.
    let weak = Arc::downgrade(&d);
    d.push.on_hold_change(move || {
        if let Some(d) = weak.upgrade() {
            d.persist_soon();
        }
    });

    // Recovery: panes with their snapshots and buffered output, up to `ready`.
    let started = Instant::now();
    loop {
        let frame = read_frame(&mut hrd).await?.ok_or_else(|| anyhow!("holder closed during recovery"))?;
        if let Frame::Json(v) = &frame {
            if matches!(serde_json::from_value::<FromHolder>(v.clone()), Ok(FromHolder::Ready)) {
                break;
            }
        }
        d.on_holder_frame(frame);
    }
    // A holder that never had a serve (it has no state, and no panes) means a fresh start: the
    // machine rebooted, or the holder died. Then, and only then, bring back the saved layout.
    // restore_model gives the holder a state right away, so a serve that starts after this one
    // (a crash mid-restore) adopts the holder instead of restoring a second time.
    let fresh = state.is_none() && d.panes.lock().unwrap().is_empty();
    let saved = match (&d.layout, fresh) {
        (Some(w), true) => match crate::layout::load(&w.path, &w.host, Path::new(&w.runtime_dir)) {
            crate::layout::Loaded::Ok(s) => Some(s),
            crate::layout::Loaded::Missing => None,
            crate::layout::Loaded::NotOurs(why) => {
                log(format_args!("layout: not restoring {}: {why}", w.path.display()));
                None
            }
            crate::layout::Loaded::Corrupt(to) => {
                log(format_args!("layout: {} was unreadable; moved it to {}", w.path.display(), to.display()));
                None
            }
        },
        _ => None,
    };
    if let (Some(w), false) = (&d.layout, fresh) {
        if let crate::layout::Loaded::Ok(s) = crate::layout::load(&w.path, &w.host, Path::new(&w.runtime_dir)) {
            let mut st = w.st.lock().unwrap();
            st.hints = s.panes.into_iter().filter_map(|(id, p)| Some((id.parse().ok()?, p.agent?))).collect();
            st.hints_until = Some(Instant::now() + Duration::from_secs(5));
        }
    }
    d.restore_model(state);
    // Replay may end inside a synchronized update. Apply it now and drop what it produced:
    // replies to replayed queries were answered by the previous process (or never will be),
    // and must not reach the application a second time once we are live.
    for p in d.panes.lock().unwrap().values() {
        let mut p = p.lock().unwrap();
        let dropped = p.vt.flush_sync();
        if dropped.iter().any(|e| matches!(e, VtEvent::Reply(_))) {
            eprintln!("clothod: pane {}: dropped replies to replayed queries", p.id);
        }
        if let Some(t) = p.vt.title() {
            p.title = Some(t.to_string());
        }
    }
    d.live.store(true, Ordering::SeqCst);
    let n = d.panes.lock().unwrap().len();
    eprintln!("clothod: recovered {n} panes in {:?}", started.elapsed());

    let reader = {
        let d = d.clone();
        tokio::spawn(async move {
            loop {
                match read_frame(&mut hrd).await {
                    Ok(Some(frame)) => d.on_holder_frame(frame),
                    Ok(None) => {
                        eprintln!("clothod: holder closed the connection");
                        break;
                    }
                    Err(e) => {
                        eprintln!("clothod: holder connection error: {e}");
                        break;
                    }
                }
            }
            // Without the holder there is nothing to serve. Exit; the next start reconnects
            // (or starts a fresh holder) and recovers.
            d.stop.notify_one();
        })
    };

    if let Some(saved) = saved {
        d.restore_layout(saved).await;
    }
    if let Some(w) = &d.layout {
        w.st.lock().unwrap().enabled = true;
        d.persist();
    }

    let sock = socket_path(&dir);
    let pid = format!("{}\n", std::process::id()).into_bytes();
    let mut listener = HealingListener::bind_locked(
        &sock,
        &lock_path,
        lock,
        vec![
            (dir.join("clothod.pid"), pid.clone()),
            (platform::log_dir(&dir).join("clothod.live"), pid),
            // For `clothod report` from panes whose environment doesn't name the socket.
            (platform::registry_dir().join(std::process::id().to_string()), sock.to_string_lossy().as_bytes().to_vec()),
        ],
    )
    .with_context(|| format!("binding {}", sock.display()))?;
    eprintln!("clothod {} listening on {}", std::process::id(), sock.display());

    tokio::spawn(ticker(d.clone()));

    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let stream = accepted?;
                if platform::peer_uid(stream.as_raw_fd()) != Some(platform::current_uid()) {
                    continue;
                }
                let d = d.clone();
                tokio::spawn(async move { d.serve_client(stream).await });
            }
            _ = d.stop.notified() => break,
        }
    }

    if let Some(ms) = std::env::var("CLOTHOD_TEST_SLOW_EXIT_MS").ok().and_then(|v| v.parse().ok()) {
        // Tests: a daemon that is slow to go away after its socket is gone (many panes to
        // snapshot, a loaded machine), as an upgrade's start can find it.
        let _ = std::fs::remove_file(&sock);
        tokio::time::sleep(Duration::from_millis(ms)).await;
    }
    listener.close();
    reader.abort();
    if d.shutdown_all.load(Ordering::SeqCst) {
        d.to_holder(&ToHolder::Shutdown);
    } else {
        // Leave the holder fresh snapshots so the next start replays little.
        let panes: Vec<_> = d.panes.lock().unwrap().values().cloned().collect();
        for p in panes {
            let mut p = p.lock().unwrap();
            if p.vt_seq != p.snap_seq {
                d.push_snapshot(&mut p);
            }
        }
        d.persist();
    }
    if let Some(w) = &d.layout {
        w.flush(true);
    }
    let _ = d.holder.send(Vec::new());
    let _ = tokio::time::timeout(Duration::from_secs(5), holder_writer).await;
    if d.shutdown_all.load(Ordering::SeqCst) && platform::ephemeral().is_some() {
        // Temporary instance: leave nothing behind once the holder is gone.
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline && clotho_proto::listen::lock(&dir.join("holder.lock")).is_err() {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
    Ok(())
}

async fn connect_holder(dir: &Path) -> Result<UnixStream> {
    let sock = clotho_holder::socket_path(dir);
    if let Ok(s) = UnixStream::connect(&sock).await {
        return Ok(s);
    }
    // A holder that lost its socket (temp cleaner) is told to rebind rather than replaced:
    // a second holder would orphan the first one's shells.
    if let Some(pid) = clotho_proto::listen::live_instance(&platform::log_dir(dir).join("holder.live")) {
        eprintln!("clothod: holder {pid} is running but its socket is gone; asking it to rebind");
        clotho_proto::listen::poke(pid);
    } else {
        spawn_holder(dir)?;
    }
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match UnixStream::connect(&sock).await {
            Ok(s) => return Ok(s),
            Err(e) if Instant::now() > deadline => return Err(e).context("holder did not come up"),
            Err(_) => tokio::time::sleep(Duration::from_millis(20)).await,
        }
    }
}

/// Start `clothod holder` detached from us (own session, stdio to a log file).
fn spawn_holder(dir: &Path) -> Result<()> {
    let exe = std::env::current_exe()?;
    let log_dir = platform::log_dir(dir);
    platform::ensure_private_dir(&log_dir)?;
    let log = std::fs::OpenOptions::new().create(true).append(true).open(log_dir.join("holder.log"))?;
    let mut cmd = std::process::Command::new(exe);
    cmd.arg("holder").arg("--runtime-dir").arg(dir);
    crate::detach(&mut cmd, log)?;
    cmd.spawn().context("starting holder")?;
    Ok(())
}

/// Largest OSC 52 copy passed on to clients, in bytes of UTF-8 text. Bigger ones are dropped
/// (and logged), not truncated: a partial copy would paste wrong without anyone noticing.
const MAX_CLIPBOARD: usize = 1 << 20;

/// A pane's application set the clipboard (OSC 52): tell every client attached to the pane.
fn send_clipboard(p: &Pane, selection: bool, text: &str) {
    if text.is_empty() || p.subs.is_empty() {
        return;
    }
    if text.len() > MAX_CLIPBOARD {
        eprintln!("clothod: pane {}: dropped a {} byte OSC 52 copy (limit {MAX_CLIPBOARD})", p.id, text.len());
        return;
    }
    let target = if selection { "selection" } else { "clipboard" };
    let frame = Frame::Json(json!({"event": "pane.clipboard", "data": {"pane": p.id, "target": target, "text": text}})).encode();
    for s in p.subs.values() {
        s.client.control(frame.clone());
    }
}

impl Daemon {
    fn to_holder(&self, msg: &ToHolder) {
        let v = serde_json::to_value(msg).expect("holder messages serialize");
        let _ = self.holder.send(Frame::Json(v).encode());
    }

    fn pane(&self, id: u64) -> Option<Arc<Mutex<Pane>>> {
        self.panes.lock().unwrap().get(&id).cloned()
    }

    fn event_clients(&self) -> Vec<Arc<Client>> {
        self.clients.lock().unwrap().values().filter(|c| c.events.load(Ordering::Relaxed)).cloned().collect()
    }

    fn broadcast(&self, event: &str, data: Value) {
        let frame = Frame::Json(json!({"event": event, "data": data})).encode();
        for c in self.event_clients() {
            c.control(frame.clone());
        }
    }

    fn next_rev(&self) -> u64 {
        self.rev.fetch_add(1, Ordering::SeqCst) + 1
    }

    /// `pane` event for event subscribers, plus the pane's own subscribers (they need `exited`).
    fn pane_event(&self, p: &Pane) {
        self.pane_event_inner(p, true);
    }

    /// Transient `pane` event (title spinner churn, progress bar): notifies clients without
    /// marking `Daemon.dirty` so the holder state and layout file aren't rewritten every second.
    fn pane_event_transient(&self, p: &Pane) {
        self.pane_event_inner(p, false);
    }

    fn pane_event_inner(&self, p: &Pane, mark_dirty: bool) {
        let mut data = p.json();
        data["rev"] = json!(self.next_rev());
        let frame = Frame::Json(json!({"event": "pane", "data": data})).encode();
        let mut sent = Vec::new();
        for c in self.event_clients() {
            sent.push(c.id);
            c.control(frame.clone());
        }
        for s in p.subs.values() {
            if !sent.contains(&s.client.id) {
                s.client.control(frame.clone());
            }
        }
        if mark_dirty {
            self.dirty.store(true, Ordering::Relaxed);
        }
    }

    fn state_json_locked(&self, model: &Model, rev: u64) -> Value {
        let panes: Vec<Value> = model
            .panes()
            .iter()
            .filter_map(|id| self.pane(*id))
            .map(|p| p.lock().unwrap().json())
            .collect();
        json!({
            "rev": rev,
            "focus": model.focus,
            "workspaces": model.workspaces,
            "panes": panes,
        })
    }

    fn state_json(&self) -> Value {
        let model = self.model.lock().unwrap();
        self.state_json_locked(&model, self.rev.load(Ordering::SeqCst))
    }

    /// Model changed: bump `rev` and enqueue full `state` under `self.model` lock so `state`,
    /// `focus.changed`, and `layout.delta` are strictly serialized in monotonic `rev` order.
    fn model_changed(&self) {
        {
            let model = self.model.lock().unwrap();
            let rev = self.next_rev();
            let frame = Frame::Json(json!({"event": "state", "data": self.state_json_locked(&model, rev)})).encode();
            for c in self.event_clients() {
                c.control(frame.clone());
            }
        }
        self.persist();
    }

    /// Enqueue a `focus.changed` delta (for `sync.delta` clients) or full `state` (for legacy
    /// clients) while the caller holds `self.model` lock. Caller must drop the lock and then
    /// call `self.persist()`.
    fn enqueue_focus_changed_locked(&self, model: &Model) {
        let rev = self.next_rev();
        let clients = self.event_clients();
        let mut delta_frame: Option<Vec<u8>> = None;
        let mut state_frame: Option<Vec<u8>> = None;
        for c in clients {
            if c.sync_delta.load(Ordering::Relaxed) {
                let f = delta_frame.get_or_insert_with(|| {
                    Frame::Json(json!({
                        "event": "focus.changed",
                        "data": {
                            "rev": rev,
                            "workspace": model.focus.workspace,
                            "tab": model.focus.tab,
                            "pane": model.focus.pane,
                        }
                    }))
                    .encode()
                });
                c.control(f.clone());
            } else {
                let f = state_frame.get_or_insert_with(|| {
                    Frame::Json(json!({"event": "state", "data": self.state_json_locked(model, rev)})).encode()
                });
                c.control(f.clone());
            }
        }
    }

    /// Enqueue a `layout.delta` (for `sync.delta` clients) or full `state` (for legacy clients)
    /// while the caller holds `self.model` lock. Caller must drop the lock and then call
    /// `self.persist()`.
    fn enqueue_layout_changed_locked(&self, model: &Model, workspace: u64, tab: u64, layout: &crate::model::Node) {
        let rev = self.next_rev();
        let clients = self.event_clients();
        let mut delta_frame: Option<Vec<u8>> = None;
        let mut state_frame: Option<Vec<u8>> = None;
        for c in clients {
            if c.sync_delta.load(Ordering::Relaxed) {
                let f = delta_frame.get_or_insert_with(|| {
                    Frame::Json(json!({
                        "event": "layout.delta",
                        "data": {
                            "rev": rev,
                            "workspace": workspace,
                            "tab": tab,
                            "layout": layout,
                        }
                    }))
                    .encode()
                });
                c.control(f.clone());
            } else {
                let f = state_frame.get_or_insert_with(|| {
                    Frame::Json(json!({"event": "state", "data": self.state_json_locked(model, rev)})).encode()
                });
                c.control(f.clone());
            }
        }
    }

    /// Drop closed/exited pane ids from every client's `client.presence.focused_panes`.
    fn prune_client_presence_panes(&self, panes: &[u64]) {
        if panes.is_empty() {
            return;
        }
        let clients = self.clients.lock().unwrap();
        for c in clients.values() {
            if let Some(cp) = c.presence.lock().unwrap().as_mut() {
                cp.focused_panes.retain(|id| !panes.contains(id));
            }
        }
    }

    /// Store the model (and pane titles/cwds) in the holder.
    fn persist(&self) {
        self.dirty.store(false, Ordering::Relaxed);
        let model = self.model.lock().unwrap().clone();
        *self.places.lock().unwrap() = model
            .workspaces
            .iter()
            .flat_map(|w| {
                let ws_notify = NotifyPolicy { mode: w.notify_mode, watch_once: w.watch_once, snooze_until: w.snooze_until };
                w.tabs.iter().flat_map(move |t| {
                    t.panes().into_iter().map(move |p| {
                        (
                            p,
                            Place {
                                workspace_id: Some(w.id),
                                workspace: Some(w.name.clone()),
                                tab: t.title.clone(),
                                active_pane: Some(t.active_pane),
                                workspace_notify: ws_notify,
                            },
                        )
                    })
                })
            })
            .collect();
        let meta: HashMap<String, Value> = self
            .panes
            .lock()
            .unwrap()
            .iter()
            .map(|(id, p)| {
                let p = p.lock().unwrap();
                let muted = p.agent.as_ref().filter(|a| a.muted).map(|a| json!({"kind": a.kind, "pid": a.pid, "session": a.session}))
                    .or_else(|| p.muted_agent.as_ref().map(|(k, pid, s)| json!({"kind": k, "pid": pid, "session": s})));
                (id.to_string(), json!({"title": p.title, "cwd": p.cwd, "scrollback_lines": p.vt.scrollback(), "scrollback_own": p.own_scrollback,
                    "agent_muted": muted, "agent_history": p.history, "restored": p.restored,
                    "notify_mode": p.notify.mode, "watch_once": p.notify.watch_once, "snooze_until": p.notify.snooze_until,
                    // Its push is held at the Mac until then (unix seconds); see `restore_model`.
                    "push_held_until": self.push.held_until(*id),
                    // Push waiting in its rewrite window or review batch; see `restore_model`.
                    "push_pending": self.push.is_pending_unsent(*id),
                    "agent": p.agent.as_ref().filter(|a| (a.source == "hook" && a.pid.is_some()) || a.pane_bound).map(Agent::saved)}))
            })
            .collect();
        if let Some(w) = &self.layout {
            w.offer(self.saved_layout(&model, w));
        }
        let mn = *self.machine_notify.lock().unwrap();
        let state = json!({
            "model": model,
            "meta": meta,
            "next_attention_id": self.next_attention_id.load(Ordering::SeqCst),
            "machine_notify": {"notify_mode": mn.mode, "watch_once": mn.watch_once, "snooze_until": mn.snooze_until},
        });
        self.to_holder(&ToHolder::SetState { state });
    }

    /// The layout file's view of `model`: structure, and each pane's cwd, command, size and
    /// resumable agent session.
    fn saved_layout(&self, model: &Model, w: &LayoutWriter) -> crate::layout::Saved {
        let mut panes = HashMap::new();
        for id in model.panes() {
            let Some(p) = self.pane(id) else { continue };
            let p = p.lock().unwrap();
            let cwd = p.cwd.clone().or_else(|| p.polled_cwd.clone()).or_else(|| platform::process_cwd(p.pid).map(|c| c.to_string_lossy().into_owned()));
            let mut agent = p
                .agent
                .as_ref()
                .filter(|a| crate::kinds::resumable(&a.kind))
                .map(|a| crate::layout::SavedAgent { kind: a.kind.clone(), session: a.session.clone().filter(|s| crate::layout::safe_session(s)) });
            let has_session = agent.as_ref().is_some_and(|a| a.session.is_some());
            {
                let mut st = w.st.lock().unwrap();
                if !st.hints.is_empty() {
                    let early = st.hints_until.is_some_and(|t| Instant::now() < t);
                    match (&p.agent, has_session) {
                        // Its own session (a hook reported one): the hint is done.
                        (Some(_), true) => {
                            st.hints.remove(&id);
                        }
                        (Some(a), false) => {
                            if st.hints.get(&id).is_some_and(|h| h.kind == a.kind) {
                                agent = st.hints.get(&id).cloned();
                            } else {
                                st.hints.remove(&id);
                            }
                        }
                        (None, _) if early => agent = st.hints.get(&id).cloned(),
                        (None, _) => {
                            st.hints.remove(&id);
                        }
                    }
                }
                match &agent {
                    // The same agent, there all along since its session was known (a restored
                    // one starting again without hooks): it keeps that session.
                    Some(a) if a.session.is_none() && st.agents.get(&id).is_some_and(|(k, gone)| gone.is_none() && k.kind == a.kind && k.session.is_some()) => {
                        agent = st.agents.get(&id).map(|(k, _)| k.clone());
                    }
                    Some(a) => {
                        st.agents.insert(id, (a.clone(), None));
                    }
                    None => {
                        let quiet = agent_gone_quiet();
                        if let Some((a, gone)) = st.agents.get_mut(&id) {
                            if gone.get_or_insert_with(Instant::now).elapsed() < quiet {
                                agent = Some(a.clone());
                            } else {
                                st.agents.remove(&id);
                            }
                        }
                    }
                }
            }
            panes.insert(
                id.to_string(),
                crate::layout::SavedPane {
                    cwd,
                    command: p.command.clone(),
                    cols: p.cols,
                    rows: p.rows,
                    agent,
                    notify_mode: p.notify.mode,
                    watch_once: p.notify.watch_once,
                    snooze_until: p.notify.snooze_until,
                },
            );
        }
        w.st.lock().unwrap().agents.retain(|id, _| panes.contains_key(&id.to_string()));
        crate::layout::Saved {
            version: crate::layout::VERSION,
            host: w.host.clone(),
            runtime_dir: w.runtime_dir.clone(),
            saved_at: 0.0,
            model: model.clone(),
            panes,
        }
    }

    /// Bring back a saved layout into a fresh holder: a new shell per pane in its cwd, typing
    /// the resume line for a pane whose agent had a session. Panes that fail to start are left
    /// out; nothing is retried.
    async fn restore_layout(self: &Arc<Self>, saved: crate::layout::Saved) {
        let at = unix_now();
        let mut model = saved.model;
        let mut map = HashMap::new();
        let mut resumed = 0;
        // Panes per (agent kind, cwd): an agent without a known session is continued (its latest
        // conversation in that folder) only if no other saved pane had that kind there, with a
        // session or without; otherwise two panes could open the same conversation.
        let mut sharing: HashMap<(String, String), usize> = HashMap::new();
        for sp in saved.panes.values() {
            if let (Some(a), Some(cwd)) = (&sp.agent, &sp.cwd) {
                *sharing.entry((a.kind.clone(), cwd.clone())).or_default() += 1;
            }
        }
        for old in model.panes() {
            let sp = saved.panes.get(&old.to_string()).cloned().unwrap_or_default();
            let cwd = sp.cwd.clone().filter(|c| Path::new(c).is_dir());
            let alone = |kind: &str| cwd.as_ref().is_some_and(|c| sharing.get(&(kind.to_string(), c.clone())) == Some(&1));
            let command = if crate::layout::is_shell(&sp.command) { sp.command } else { default_shell() };
            let (cols, rows) = if sp.cols >= 2 && sp.rows >= 2 { (sp.cols, sp.rows) } else { (80, 24) };
            let opts = SpawnOpts { command, cwd: cwd.clone(), env: Vec::new(), cols, rows, scrollback: None };
            let new = match self.spawn_pane(opts).await {
                Ok(n) => n,
                Err(e) => {
                    log(format_args!("layout: pane {old} not restored: {}", e.message));
                    continue;
                }
            };
            map.insert(old, new);
            let mut continued = false;
            let line = sp.agent.as_ref().and_then(|a| {
                crate::layout::resume_line(a).or_else(|| {
                    // Only in the saved cwd itself (never $HOME instead), and alone there.
                    let l = crate::layout::continue_line(&a.kind).filter(|_| a.session.is_none() && alone(&a.kind))?;
                    continued = true;
                    Some(l.to_string())
                })
            });
            let agent = sp.agent.filter(|_| line.is_some());
            if let (Some(a), Some(w)) = (&agent, &self.layout) {
                // Kept while it starts again, as after an agent left (a second reboot soon after).
                w.st.lock().unwrap().agents.insert(new, (a.clone(), None));
            }
            if let Some(p) = self.pane(new) {
                let mut p = p.lock().unwrap();
                p.restored = Some(json!({"at": at, "agent": agent.as_ref().map(|a| &a.kind), "session": agent.as_ref().and_then(|a| a.session.as_ref()), "continued": continued}));
                p.notify = NotifyPolicy { mode: sp.notify_mode, watch_once: sp.watch_once, snooze_until: sp.snooze_until };
            }
            if let Some(line) = line {
                resumed += 1;
                let d = self.clone();
                tokio::spawn(async move { d.type_when_ready(new, line).await });
            }
        }
        model.remap_panes(&map);
        let n = model.panes().len();
        *self.model.lock().unwrap() = model;
        self.model_changed();
        log(format_args!("layout: restored {n} panes ({resumed} resuming an agent) in {} workspaces, saved at {}", self.model.lock().unwrap().workspaces.len(), saved.saved_at as u64));
    }

    /// Type `line` into a new pane once its shell is up: it printed (a prompt) and went quiet,
    /// or 5 s passed.
    async fn type_when_ready(&self, pane: u64, line: String) {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            tokio::time::sleep(Duration::from_millis(50)).await;
            let Some(p) = self.pane(pane) else { return };
            let p = p.lock().unwrap();
            if p.exited.is_some() {
                return;
            }
            if (p.ring.end() > 0 && p.last_output.elapsed() >= Duration::from_millis(300)) || Instant::now() >= deadline {
                break;
            }
        }
        let _ = self.holder.send(Frame::Input { pane, data: line.into_bytes() }.encode());
    }

    fn restore_model(&self, state: Option<Value>) {
        let state = state.unwrap_or(Value::Null);
        if let Some(next_id) = state.get("next_attention_id").and_then(Value::as_u64) {
            self.next_attention_id.fetch_max(next_id, Ordering::SeqCst);
        }
        if let Some(mn) = state.get("machine_notify").and_then(Value::as_object) {
            let mut cur = self.machine_notify.lock().unwrap();
            if let Some(m) = mn.get("notify_mode").and_then(Value::as_str).and_then(NotifyMode::parse) {
                cur.mode = Some(m);
            }
            if let Some(w) = mn.get("watch_once").and_then(Value::as_bool) {
                cur.watch_once = w;
            }
            if let Some(s) = mn.get("snooze_until").and_then(Value::as_f64).filter(|t| t.is_finite() && *t >= 0.0) {
                cur.snooze_until = Some(s);
            }
        }
        // Panes whose push was held at the Mac when the previous process stopped, and when
        // each hold ends (unix seconds).
        let mut held_pushes: Vec<(u64, f64)> = Vec::new();
        // Panes whose unheld push was waiting in the rewrite window / batch when serve stopped.
        let mut pending_pushes: Vec<u64> = Vec::new();
        let mut model: Model = state.get("model").cloned().and_then(|m| serde_json::from_value(m).ok()).unwrap_or_default();
        if let Some(Value::Object(meta)) = state.get("meta") {
            for (id, m) in meta {
                let Some(p) = id.parse().ok().and_then(|id| self.pane(id)) else { continue };
                let mut p = p.lock().unwrap();
                if p.title.is_none() {
                    p.title = m.get("title").and_then(Value::as_str).map(String::from);
                }
                if p.cwd.is_none() {
                    p.cwd = m.get("cwd").and_then(Value::as_str).map(String::from);
                }
                p.restored = m.get("restored").filter(|r| r.is_object()).cloned();
                p.notify = NotifyPolicy {
                    mode: m.get("notify_mode").and_then(Value::as_str).and_then(NotifyMode::parse),
                    watch_once: m.get("watch_once").and_then(Value::as_bool).unwrap_or(false),
                    snooze_until: m.get("snooze_until").and_then(Value::as_f64).filter(|t| t.is_finite() && *t >= 0.0),
                };
                // The hook-reported agent, while its process lives: a restart (an upgrade) keeps
                // what it reported, its session above all, instead of waiting for its next hook.
                // Taken back as it was, without events or pushes: nothing changed.
                if p.agent.is_none() {
                    if let Some(a) = m.get("agent").and_then(Agent::from_saved).filter(|a| a.pane_bound || a.pid.is_some_and(platform::process_alive)) {
                        if let Some(aid) = a.attention_id {
                            self.next_attention_id.fetch_max(aid.saturating_add(1), Ordering::SeqCst);
                        }
                        if a.muted {
                            p.muted_agent = None;
                        }
                        // It was settling: the time left runs on (none left: it rises at once),
                        // so a restart never loses the alert.
                        if a.settling {
                            let left = Duration::try_from_secs_f64(a.since + settle().as_secs_f64() - unix_now()).unwrap_or_default();
                            self.arm_settle(p.id, a.since, left, false);
                        }
                        // Its push was held at the Mac: held again below, for the time left.
                        if let Some(until) = m.get("push_held_until").and_then(Value::as_f64).filter(|_| a.attention && !a.quiet && !a.muted) {
                            held_pushes.push((p.id, until));
                        } else if m.get("push_pending").and_then(Value::as_bool) == Some(true) && a.attention && !a.quiet && !a.muted && !a.settling {
                            pending_pushes.push(p.id);
                        }
                        if a.attention && a.tier == AlertTier::Action {
                            self.push.set_action_pane(p.id, true);
                        }
                        // Which page its picker shows was not stored: read from the screen.
                        if a.question.is_some() {
                            p.question_dirty = Some(Instant::now());
                        }
                        p.agent = Some(a);
                    }
                }
                if let Some(a) = m.get("agent_muted").filter(|a| a.is_object()) {
                    if let Some(kind) = a.get("kind").and_then(Value::as_str) {
                        let pid = a.get("pid").and_then(Value::as_u64).map(|v| v as u32);
                        // Only while that process lives: otherwise it's gone, and so is the mute.
                        if pid.is_none_or(platform::process_alive) {
                            p.muted_agent = Some((kind.into(), pid, a.get("session").and_then(Value::as_str).map(String::from)));
                        }
                    }
                }
                if let Some(Value::Array(h)) = m.get("agent_history") {
                    let skip = h.len().saturating_sub(HISTORY_MAX);
                    let mut restored: VecDeque<Value> = h.iter().skip(skip).filter(|e| e.is_object()).cloned().collect();
                    // Anything logged since this serve started comes after.
                    restored.extend(p.history.drain(..));
                    while restored.len() > HISTORY_MAX {
                        restored.pop_front();
                    }
                    p.history = restored;
                }
                // Recovery built the VT with the default; a pane spawned with its own keeps it.
                if let Some(n) = m.get("scrollback_lines").and_then(Value::as_u64) {
                    if p.own_scrollback {
                        p.vt.set_scrollback((n as usize).min(crate::config::MAX_SCROLLBACK));
                    }
                }
            }
        }
        let held: Vec<(u64, bool)> = {
            let panes = self.panes.lock().unwrap();
            panes.iter().map(|(id, p)| (*id, p.lock().unwrap().exited.is_some())).collect()
        };
        // Panes the model lost track of (e.g. spawned just before a crash) get their own tabs.
        for (id, exited) in &held {
            if *exited {
                model.remove_pane(*id);
                self.panes.lock().unwrap().remove(id);
                self.to_holder(&ToHolder::Forget { pane: *id });
            } else if !model.contains_pane(*id) {
                let ws = match model.workspaces.iter().find(|w| w.name == "recovered") {
                    Some(w) => w.id,
                    None => model.create_workspace(Some("recovered".into()), *id).0,
                };
                if !model.contains_pane(*id) {
                    model.create_tab(ws, *id);
                }
            }
        }
        for id in model.panes() {
            if !held.iter().any(|(h, _)| *h == id) {
                model.remove_pane(id);
            }
        }
        // Load persisted JSONL turn timelines for surviving panes and prune any orphaned files.
        let live_ids: HashSet<u64> = {
            let panes = self.panes.lock().unwrap();
            for (&id, pp) in panes.iter() {
                pp.lock().unwrap().turns = self.turns.load_pane(id);
            }
            panes.keys().copied().collect()
        };
        self.turns.prune_orphans(&live_ids);
        *self.model.lock().unwrap() = model;
        self.persist();
        // After `persist`, which tells where each pane is (the alert names its Workspace and
        // Tab). A restart never loses a held push: the phone hears when the hold ends unless
        // the pane is seen or stops asking first, and at once if it ended meanwhile. The hold
        // never grows: at most `at_mac()` from now, whatever the clock did.
        let max_hold = focused_hold().max(action_hold()).max(review_hold());
        for (id, until) in held_pushes {
            let Some(pp) = self.pane(id) else { continue };
            let p = pp.lock().unwrap();
            let Some(a) = p.agent.as_ref().filter(|a| a.attention) else { continue };
            let left = Duration::try_from_secs_f64(until - unix_now()).unwrap_or_default().min(max_hold);
            self.push.restore_held(id, self.alert_of(&p, a), left);
        }
        // A push that was waiting in the 6 s rewrite window (or review batch) on restart is
        // resumed cleanly instead of dropped (STATUS.md).
        for id in pending_pushes {
            let Some(pp) = self.pane(id) else { continue };
            let mut p = pp.lock().unwrap();
            let Some(mut a) = p.agent.clone().filter(|a| a.attention && !a.quiet && !a.muted) else { continue };
            let mut rewrite_rx = None;
            if a.rewrite.is_none() && !a.untrusted_text() {
                if let Some(rx) = self.summary.start(a.summary_input()) {
                    a.rewrite_pending = true;
                    a.rewrite_tried = true;
                    p.rewrite_rx = Some((a.since, rx.clone()));
                    rewrite_rx = Some(rx);
                }
            }
            let alert = self.alert_of(&p, &a);
            p.agent = Some(a);
            if let (Some(rx), Some(a_ref)) = (rewrite_rx.clone(), p.agent.as_ref()) {
                self.await_rewrite(id, a_ref, rx);
            }
            self.push.restore_pending(id, alert, rewrite_rx);
        }
    }

    /// Latest cached git `changes` summary for pane `p`.
    fn pane_git_changes(&self, p: &Pane) -> Option<Value> {
        if let Some(loc) = &p.git_loc {
            if let Some(c) = self.git.lock().unwrap().changes.get(&loc.gitdir).and_then(|e| e.value.as_ref()).and_then(|s| s.changes.clone()) {
                return Some(c);
            }
        }
        p.git.as_ref()?.get("changes").cloned()
    }

    /// Compact git diff summary for encrypted push `gc` (e.g. "+128 -32 · 6f", <= 32 chars).
    fn compact_git_summary(&self, p: &Pane) -> Option<String> {
        let changes = self.pane_git_changes(p)?;
        let fmt_group = |g: &Value| -> Option<String> {
            let files = g.get("files").and_then(Value::as_u64)?;
            let added = g.get("added").and_then(Value::as_u64).unwrap_or(0);
            let removed = g.get("removed").and_then(Value::as_u64).unwrap_or(0);
            if files == 0 && added == 0 && removed == 0 {
                return None;
            }
            let s = format!("+{added} -{removed} · {files}f");
            if s.chars().count() <= 32 {
                Some(s)
            } else {
                Some(format!("+{added} -{removed}").chars().take(32).collect())
            }
        };
        fmt_group(changes.get("uncommitted")?).or_else(|| changes.get("branch").and_then(fmt_group))
    }

    /// The push alert for the pane's agent as it is now.
    fn alert_of(&self, p: &Pane, a: &Agent) -> crate::push::Alert {
        let Place { workspace_id, workspace, tab, active_pane, .. } = self.places.lock().unwrap().get(&p.id).cloned().unwrap_or_default();
        let dir = p.cwd.clone().or_else(|| a.pid.and_then(platform::process_cwd).map(|c| c.display().to_string()));
        // The Tab as the apps name it: the user's title, else its active pane's title or
        // folder. Another pane's lock is only tried (this one is held, and two alerts could
        // otherwise wait on each other): if it is busy, the alerting pane names the Tab.
        let own = |p: &Pane| (p.title.clone(), p.cwd.clone().or_else(|| p.polled_cwd.clone()).or_else(|| platform::process_cwd(p.pid).map(|c| c.display().to_string())));
        let (title, cwd) = match active_pane.filter(|id| *id != p.id).and_then(|id| self.pane(id)) {
            Some(other) => other.try_lock().map(|o| own(&o)).unwrap_or_else(|_| own(p)),
            None => own(p),
        };
        let cwd = cwd.or_else(|| dir.clone());
        // Pane titles come from the pane's output: no control characters reach the record.
        let tab = clotho_vt::printable(&crate::push::shown_title(tab.as_deref(), title.as_deref(), cwd.as_deref()), 200);
        let dir = dir.and_then(|d| std::path::Path::new(&d).file_name().map(|n| n.to_string_lossy().into_owned()));
        // Strictly FIFO: oldest queued permission request first.
        let head_req = a.requests.first().filter(|_| a.state == "waiting");
        let choices = head_req
            .map(|r| r.choices.clone())
            .filter(|c| !c.is_empty())
            .unwrap_or_else(|| a.choices.clone());
        let req_kind = head_req.map(|r| {
            match r.req_kind {
                "question" => "q",
                "plan" => "p",
                _ => "t",
            }
            .to_string()
        });
        let questions = if a.state == "waiting" {
            let src = head_req.map(|r| r.questions.as_slice()).filter(|q| !q.is_empty()).unwrap_or(a.questions.as_slice());
            crate::push::PushQuestion::from_agent_questions(src)
        } else {
            Vec::new()
        };
        let message = a
            .message
            .as_deref()
            .filter(|m| head_req.is_none() || !is_permission_boilerplate(m))
            .map(String::from);
        // Policy hints if a pending rewrite downgrades `done` from `needs_user=true` -> `false`.
        let (drop_if_not_needed, quiet_if_not_needed, active_if_not_needed) =
            if a.state == "done" && a.needs_user_fixed.is_none() && a.rewrite_pending {
                if a.active_review {
                    (None, self.user_present_at(p) || a.present_at_done, true)
                } else {
                    let (t, active, reason, _) = self.classify_turn(p, a, false, unix_now());
                    match t {
                        AlertTier::Passive => (Some(reason.unwrap_or("passive")), false, false),
                        AlertTier::Review => (None, self.user_present_at(p) || a.present_at_done, active),
                        AlertTier::Action => (None, false, false),
                    }
                }
            } else {
                (None, false, false)
            };
        crate::push::Alert {
            kind: a.kind.clone(),
            state: a.state.clone(),
            message,
            since: a.since,
            prompt: a.prompt.clone(),
            tool: head_req.map(|r| r.tool.clone()).or(a.tool.clone()).filter(|_| a.state == "waiting"),
            tool_input: head_req.map(|r| r.summary.clone()).unwrap_or(a.tool_input.clone()).filter(|_| a.state == "waiting"),
            request: head_req.map(|r| r.id.clone()),
            duration: a.turn_started.filter(|_| a.state != "waiting").map(|t| (a.since - t).max(0.0).round() as u64),
            workspace_id,
            workspace,
            tab: Some(tab),
            project: dir,
            summary: a.summary(),
            needs_user: a.needs_user,
            tier: Some(a.tier),
            active_review: a.active_review,
            src: Some(a.source.into()),
            plain: a.untrusted_text(),
            replyable: Some(a.replyable()),
            git_changes: self.compact_git_summary(p),
            choices,
            req_kind,
            questions,
            ny: None,
            batch: Vec::new(),
            drop_if_not_needed,
            quiet_if_not_needed,
            active_if_not_needed,
        }
    }

    // ---- holder side -------------------------------------------------------------------

    fn on_holder_frame(&self, frame: Frame) {
        match frame {
            Frame::Output { pane, seq, data } => match self.pane(pane) {
                Some(p) => self.on_output(&mut p.lock().unwrap(), seq, &data),
                None => eprintln!("clothod: dropped {} bytes of output for unknown pane {pane} at {seq}", data.len()),
            },
            Frame::Snapshot { pane, seq, cols, rows, data } => {
                // Only during recovery: the stored snapshot to rebuild the VT from.
                if let Some(p) = self.pane(pane) {
                    let mut p = p.lock().unwrap();
                    if seq >= p.ring.start() && seq <= p.ring.start() + RING_CAPACITY as u64 {
                        let mut vt = Vt::with_scrollback(cols, rows, p.vt.scrollback());
                        vt.feed(&data);
                        p.vt = vt;
                        p.vt_seq = seq;
                        p.snap_seq = seq;
                        p.title = p.vt.title().map(String::from);
                        p.replay_resizes.retain(|r| r.0 > seq);
                    } else {
                        eprintln!("clothod: pane {pane}: stored snapshot at {seq} is outside the buffer, replaying buffer only");
                    }
                }
            }
            Frame::Json(v) => match serde_json::from_value::<FromHolder>(v) {
                Ok(msg) => self.on_holder_msg(msg),
                Err(e) => eprintln!("clothod: bad message from holder: {e}"),
            },
            _ => {}
        }
    }

    fn on_holder_msg(&self, msg: FromHolder) {
        match msg {
            FromHolder::Pane(info) => {
                // Recovery: the VT starts blank at the buffer start, at the size the buffer's
                // oldest bytes were written at; a stored snapshot (next frame) replaces it.
                // A pane that follows the setting gets the current one, which may have changed
                // since it was stored.
                let (scrollback, own) = match self.recovered_scrollback.get(&info.pane) {
                    Some(&(n, true)) => (n, true),
                    _ => (self.scrollback.load(Ordering::Relaxed), false),
                };
                let mut p = Pane::new(&info, scrollback, own, self.replay_limit);
                let start = info.seq_start;
                let initial = info.resizes.iter().filter(|r| r.0 <= start).last().copied();
                if let Some((_, c, r)) = initial {
                    p.vt = Vt::with_scrollback(c, r, scrollback);
                }
                p.replay_resizes = info.resizes.iter().filter(|r| r.0 > start).copied().collect();
                p.snap_seq = start;
                self.panes.lock().unwrap().insert(info.pane, Arc::new(Mutex::new(p)));
            }
            FromHolder::Spawned { id, pane } => {
                let waiter = self.spawns.lock().unwrap().remove(&id);
                let own = waiter.as_ref().and_then(|w| w.1);
                let mut p = Pane::new(&pane, own.unwrap_or_else(|| self.scrollback.load(Ordering::Relaxed)), own.is_some(), self.replay_limit);
                // Its applications may ask for colors before anyone types in it.
                self.refresh_palette(&mut p);
                self.panes.lock().unwrap().insert(pane.pane, Arc::new(Mutex::new(p)));
                if let Some((tx, _)) = waiter {
                    let _ = tx.send(Ok(pane));
                }
            }
            FromHolder::Error { id, message } => {
                if let Some((tx, _)) = self.spawns.lock().unwrap().remove(&id) {
                    let _ = tx.send(Err(message));
                }
            }
            FromHolder::Exited { pane, status } => self.on_exit(pane, status),
            FromHolder::Welcome { .. } | FromHolder::Ready => {}
        }
    }

    fn on_output(&self, p: &mut Pane, seq: u64, data: &[u8]) {
        let (mut seq, mut data) = (seq, data);
        let end = p.ring.end();
        if seq < end {
            // Overlap (can only happen around recovery): keep what is new.
            let skip = (end - seq) as usize;
            if skip >= data.len() {
                return;
            }
            data = &data[skip..];
            seq = end;
        } else if seq > end {
            eprintln!("clothod: pane {}: output gap {end}..{seq}", p.id);
            p.ring.reset(seq);
            p.vt_seq = p.vt_seq.max(seq);
        }
        p.ring.push(data);
        let now = Instant::now();
        p.last_output = now;
        p.agent_last_activity = now;
        // The picker may have turned its page (an answer typed in the terminal, say).
        if p.question_dirty.is_none() && p.agent.as_ref().is_some_and(|a| a.question.is_some()) {
            p.question_dirty = Some(now);
        }
        if self.live.load(Ordering::Relaxed) && !data.is_empty() {
            if let Some(mut a) = p.agent.clone().filter(|a| a.stalled) {
                a.state = "running".into();
                a.stalled = false;
                a.stalled_alerted = false;
                a.message = None;
                a.attention = false;
                self.set_agent(p, Some(a));
            } else if let Some(a) = p.agent.as_mut().filter(|a| a.stalled_alerted && a.state == "running") {
                a.stalled_alerted = false;
            }
        }

        // Feed the VT what it hasn't seen, applying recorded resizes at their positions.
        let mut events = Vec::new();
        let mut pos = seq;
        while pos < seq + data.len() as u64 {
            if pos < p.vt_seq {
                pos = p.vt_seq.min(seq + data.len() as u64);
                continue;
            }
            let mut upto = seq + data.len() as u64;
            while let Some(&(rseq, cols, rows)) = p.replay_resizes.first() {
                if rseq <= pos {
                    p.vt.resize(cols, rows);
                    p.replay_resizes.remove(0);
                } else {
                    upto = upto.min(rseq);
                    break;
                }
            }
            let slice = &data[(pos - seq) as usize..(upto - seq) as usize];
            events.extend(p.vt.feed(slice));
            pos = upto;
            p.vt_seq = upto;
        }
        self.on_vt_events(p, events);

        if !p.subs.is_empty() {
            let frame = Frame::Output { pane: p.id, seq, data: data.to_vec() }.encode();
            let mut lagged = Vec::new();
            for (cid, s) in p.subs.iter_mut() {
                if s.lagging {
                    continue;
                }
                if s.client.queued.load(Ordering::Relaxed) > CLIENT_HIGH {
                    s.client.full.store(true, Ordering::Relaxed);
                    s.lagging = true;
                    lagged.push(*cid);
                    continue;
                }
                s.client.output(frame.clone());
            }
            for cid in lagged {
                self.watch_lagging(p.id, cid);
            }
        }

        if self.live.load(Ordering::Relaxed) && p.vt_seq - p.snap_seq >= SNAPSHOT_FORCE {
            self.push_snapshot(p);
        }
    }

    fn on_vt_events(&self, p: &mut Pane, events: Vec<VtEvent>) {
        let live = self.live.load(Ordering::Relaxed);
        let mut title_changed = false;
        let mut cwd_changed = false;
        for ev in events {
            match ev {
                VtEvent::Reply(bytes) => {
                    // Replies to queries in replayed output were answered long ago.
                    if live {
                        let _ = self.holder.send(Frame::Input { pane: p.id, data: bytes }.encode());
                    }
                }
                VtEvent::Title(t) => {
                    if p.title != t {
                        p.title = t;
                        title_changed = true;
                    }
                }
                VtEvent::Cwd(c) => {
                    if p.cwd.as_deref() != Some(&c) {
                        p.cwd = Some(c);
                        cwd_changed = true;
                    }
                }
                VtEvent::Bell if p.agent.as_ref().is_some_and(|a| a.source == "detected") => {
                    // A real terminal bell from a detected agent: it wants the user.
                    if live {
                        let mut a = p.agent.clone().unwrap();
                        if a.state != "waiting" {
                            a.state = "waiting".into();
                            a.message = None;
                            a.message_from_output = false;
                            a.osc_blocked = false;
                            a.guess = false;
                            self.set_agent(p, Some(a.clone()));
                        }
                        a.osc_blocked = false;
                        a.attention = true;
                        self.set_agent(p, Some(a));
                        self.broadcast("bell", json!({"pane": p.id}));
                    }
                }
                VtEvent::Bell => {
                    if live {
                        self.broadcast("bell", json!({"pane": p.id}));
                    }
                }
                // Replayed output after a restart copied long ago: never again.
                VtEvent::Clipboard { selection, text } => {
                    if live {
                        send_clipboard(p, selection, &text);
                    }
                }
                // Replayed output after a restart asked long ago: nothing alerts again, and what
                // it left (a waiting agent) came back with the stored state.
                VtEvent::Notify { .. } | VtEvent::Progress(_) | VtEvent::Status(_) | VtEvent::ShellMark(_) if !live => {}
                VtEvent::Notify { title, body } => {
                    let message = match (title, body) {
                        (Some(t), Some(b)) => format!("{t}: {b}"),
                        (Some(t), None) | (None, Some(t)) => t,
                        (None, None) => continue,
                    };
                    let message = clotho_vt::printable(&message, clotho_vt::MAX_NOTIFY_BODY);
                    self.osc_state(p, OscReport { state: "waiting", message: Some(message), notification: true, ..OscReport::default() });
                }
                VtEvent::Progress(progress) => self.osc_progress(p, progress),
                VtEvent::Status(status) => self.osc_status(p, status),
                VtEvent::ShellMark(mark) => self.on_shell_mark(p, mark),
            }
        }
        if live && (title_changed || cwd_changed) {
            // Title spinner churn notifies clients without dirtying persisted state every second.
            self.pane_event_inner(p, cwd_changed);
        }
    }

    /// Opt-in OSC 133 shell integration (`A`/`B`/`C`/`D;exit`, feature `pane.commands`).
    /// Strictly replay-gated by caller (`live == true`). Long non-agent commands raise an
    /// untrusted `source: "osc"` alert (never sent to any summarizer, rate-limited by `p.osc`).
    fn on_shell_mark(&self, p: &mut Pane, mark: clotho_vt::ShellMark) {
        use clotho_vt::ShellMarkKind;
        match mark.kind {
            ShellMarkKind::PromptStart => {
                p.active_command = None;
            }
            ShellMarkKind::CommandStart => {}
            ShellMarkKind::OutputStart => {
                let row_start = if mark.col > 0 { mark.abs_row.saturating_add(1) } else { mark.abs_row };
                p.active_command = Some(ActiveCommand {
                    command: mark.command,
                    started_at: unix_now(),
                    row_start,
                });
            }
            ShellMarkKind::CommandEnd { exit_code } => {
                let Some(active) = p.active_command.take() else { return };
                let ended_at = unix_now();
                let row_end = if mark.col > 0 {
                    mark.abs_row.saturating_add(1)
                } else {
                    mark.abs_row.max(active.row_start)
                };
                let index = p.next_command_index;
                p.next_command_index = p.next_command_index.saturating_add(1);
                if p.commands.len() >= COMMAND_MARKS_MAX {
                    p.commands.pop_front();
                }
                p.commands.push_back(CommandMark {
                    index,
                    command: active.command.clone(),
                    started_at: active.started_at,
                    ended_at: Some(ended_at),
                    exit_code,
                    row_start: active.row_start,
                    row_end,
                });

                // Only alert when the pane has NO active hooked agent.
                if p.agent.as_ref().is_some_and(|a| a.source == "hook" && !a.pane_bound && !a.seen) {
                    return;
                }
                let (_, watch, _) = self.effective_policy(p, ended_at);
                let elapsed_ms = ((ended_at - active.started_at).max(0.0) * 1000.0) as u64;
                let min_ms = self.min_turn_ms.load(Ordering::Relaxed);
                if watch.is_none() && elapsed_ms < min_ms {
                    return;
                }
                if !p.osc.rise() {
                    p.osc.drop_one();
                    return;
                }
                let cmd_label = active
                    .command
                    .as_deref()
                    .map(|c| clotho_vt::printable(c, 160))
                    .filter(|c| !c.is_empty());
                let (state, message, needs_user_fixed) = match exit_code {
                    Some(code) if code != 0 => {
                        let msg = match cmd_label {
                            Some(c) => format!("{c} exited with code {code}"),
                            None => format!("Command exited with code {code}"),
                        };
                        ("error", clotho_vt::printable(&msg, 300), Some(true))
                    }
                    _ => {
                        let msg = match cmd_label {
                            Some(c) => format!("{c} finished"),
                            None => "Command finished".to_string(),
                        };
                        ("done", clotho_vt::printable(&msg, 300), Some(false))
                    }
                };
                // A previous completed shell command is replaced cleanly by this new one so
                // attention rises fresh.
                if p.agent.as_ref().is_some_and(|a| a.seen || (a.source == "osc" && a.kind == "shell")) {
                    self.set_agent(p, None);
                }
                let mut a = Agent::blank("shell", state, "osc");
                a.message = Some(message);
                a.message_from_output = true;
                a.pane_bound = true;
                a.turn_started = Some(active.started_at);
                a.needs_user_fixed = needs_user_fixed;
                a.set_owner(owner::resolve(p.pid, None, None));
                p.osc.agent_idle = 0;
                self.set_agent(p, Some(a));
            }
        }
    }

    /// An OSC 7501 report (Program Status Protocol) from the pane's output.
    ///
    /// The query (`OSC 7501;?`) is answered only when the pane's foreground program (never the
    /// pane's own shell) is a kind known to speak the protocol (`kinds::speaks_psp`), and for
    /// tests under `CLOTHOD_TEST_PSP_ANSWER=1`. Nothing else is answered: a program told the
    /// terminal speaks the protocol starts reporting through it, and what the other hooked
    /// agents do then (report twice?) is not known.
    fn osc_status(&self, p: &mut Pane, s: clotho_vt::Psp) {
        use clotho_vt::PspState;
        if s.query {
            let forced = std::env::var("CLOTHOD_TEST_PSP_ANSWER").is_ok_and(|v| v == "1");
            let speaks = || platform::foreground(p.pid).filter(|f| f.pgrp != p.pid).and_then(|f| agent_kind(&f.names)).is_some_and(crate::kinds::speaks_psp);
            if forced || speaks() {
                let reply = b"\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\".to_vec();
                let _ = self.holder.send(Frame::Input { pane: p.id, data: reply }.encode());
            }
            return;
        }
        // A report without a state is none.
        let Some(state) = s.state else { return };
        let kind = s.app.as_deref().map(crate::kinds::normalise);
        let base = OscReport { kind, ..OscReport::default() };
        let report = match state {
            PspState::Working => OscReport { state: "running", ..base },
            PspState::Blocked => {
                let why = match s.kind.as_deref() {
                    Some("permission") => Some("Needs your permission"),
                    Some("question") => Some("Has a question for you"),
                    Some("auth") => Some("Needs you to sign in"),
                    _ => None,
                };
                OscReport { state: "waiting", message: s.msg.or(why.map(String::from)), exit_clears: true, ..base }
            }
            PspState::Done => OscReport { state: "done", message: s.msg, ..base },
            PspState::Error => OscReport { state: "error", message: s.msg, ..base },
            // Idle is no news and nothing to acknowledge: it ends with its program.
            PspState::Idle => OscReport { state: "done", silent: true, exit_clears: true, ..base },
            PspState::Clear => OscReport { clear: true, ..base },
        };
        self.osc_state(p, report);
        // Progress goes with working and blocked. Each report stands for the whole record: one
        // that ends the work ends its progress; a working one without a number leaves what
        // there is (OSC 9;4 may be setting it).
        match (state, s.progress) {
            (PspState::Working | PspState::Blocked, Some(n)) => self.osc_progress(p, Some(clotho_vt::Progress { state: clotho_vt::ProgressState::Running, percent: Some(n) })),
            (PspState::Working | PspState::Blocked, None) => {}
            _ => self.osc_progress(p, None),
        }
    }

    /// What the pane's output asks for (a notification, or an OSC 7501 state), within the
    /// pane's limits.
    ///
    /// - A hook-reported agent speaks for itself: nothing here touches it. The exception is a
    ///   kind that speaks OSC 7501 (`kinds::speaks_psp`) and whose hooks do not cover every
    ///   lifecycle state (Antigravity lacks a permission hook; Codex's `notify` hook only reports
    ///   turn completion): its own OSC 7501 reports fill those gaps (`osc_hook_blocked`).
    /// - A detected agent whose own OSC 7501 report arrives (`app` matches its kind) becomes its
    ///   own reporter: the pane's agent turns into one of source `osc` with the reported state.
    ///   Any other detected agent takes a notification or `blocked` like a BEL, and clears a
    ///   non-notification `blocked` wait when the matching `working`, `idle`, or `clear` arrives.
    /// - Otherwise the pane gets, or keeps, an agent of source `osc`. While that is a known agent
    ///   and its program runs, a plain notification is ignored: its 7501 state already said it.
    /// - `idle` (a `silent` done) ends the program's own `blocked` and clears its attention. It
    ///   never touches an alert: a raised `done` or `error`, or a notification's wait, stays.
    /// - A `done` from an `osc` agent of a known agent kind that has not worked
    ///   (`Agent::worked`) is read as `idle`. Any other program's first `done` is a `done`: a
    ///   script that only ever prints `done` alerts.
    ///
    /// Limits: a notification the rise bucket refuses is dropped whole. An OSC 7501 state it
    /// refuses is held (`OscLimit::held`) and applied by `osc_tick` once the bucket refills,
    /// unless a newer report came first.
    fn osc_state(&self, p: &mut Pane, mut r: OscReport) {
        let speaks = crate::kinds::speaks_psp;
        let known_osc = |k: &str| speaks(k) || crate::kinds::known(k);
        // The program states its own status over OSC 7501: its notification says nothing more.
        // (A status the user has seen still stands for its running program.) Only while that
        // program runs: once it is gone, what it left in the pane (its `done` or `error`) is
        // over like a status the user has seen, and the notification is another program's.
        let left = r.notification && p.agent.as_ref().is_some_and(|a| a.source == "osc" && known_osc(&a.kind));
        if left && p.agent.as_ref().is_some_and(|a| owner::known_alive(p.pid, a.owner())) {
            return;
        }
        // A status the user has seen (`seen`) is over: this report starts afresh. Its program
        // is most likely the one reporting again, so its owner is kept when nothing better is
        // known (never a program that is gone).
        let seen = p.agent.clone().filter(|a| a.seen || left);
        let seen_owner = seen.as_ref().filter(|a| a.source == "osc" && !left).map(Agent::owner);
        let cur = p.agent.clone().filter(|a| !a.seen && !left);
        // A hook-reported agent whose own OSC 7501 report this is (`clear` may omit `app`).
        let own_hook = |a: &Agent| !r.notification && speaks(&a.kind) && (r.kind.as_deref() == Some(a.kind.as_str()) || (r.clear && r.kind.is_none()));
        // A detected agent whose own OSC 7501 report this is: it takes over below.
        let own_detected = |a: &Agent| !r.notification && !r.clear && r.kind.as_deref() == Some(a.kind.as_str());
        match cur.as_ref().map(|a| a.source) {
            Some("hook") => {
                let a = cur.unwrap();
                if !a.pane_bound && own_hook(&a) {
                    self.osc_hook_blocked(p, a, r);
                }
                return;
            }
            Some("detected") if !own_detected(cur.as_ref().unwrap()) => {
                let mut a = cur.unwrap();
                if !r.notification && (r.state == "running" || (r.state == "done" && r.silent) || r.clear) {
                    if a.osc_blocked {
                        a.osc_blocked = false;
                        a.message = None;
                        a.message_from_output = false;
                        a.attention = false;
                        if r.state == "running" {
                            a.state = "running".into();
                            a.guess = false;
                        } else {
                            a.guess = true;
                        }
                        self.set_agent(p, Some(a));
                    }
                    return;
                }
                // Only what calls the user; detection goes on guessing the rest.
                if r.state != "waiting" || r.clear {
                    return;
                }
                if a.attention && a.message == r.message {
                    return;
                }
                let allowed = if a.attention { p.osc.update() } else { p.osc.rise() };
                if !allowed {
                    p.osc.drop_one();
                    return;
                }
                // The text is the pane's output, whatever the agent: never for the model.
                a.message_from_output = true;
                a.osc_blocked = !r.notification;
                if a.state != "waiting" {
                    a.state = "waiting".into();
                    a.message = r.message.clone();
                    a.guess = false;
                    self.set_agent(p, Some(a.clone()));
                }
                a.message = r.message;
                a.guess = false;
                a.attention = true;
                self.set_agent(p, Some(a));
                return;
            }
            _ => {}
        }
        // The detected agent that becomes its own reporter (None for any other pane).
        let detected = cur.clone().filter(|a| a.source == "detected");
        let osc = cur.filter(|a| a.source == "osc");
        if r.clear {
            p.osc.held = None;
            if osc.is_some() || seen_owner.is_some() {
                self.set_agent(p, None);
            }
            return;
        }
        let was_held = r.held_owner.is_some();
        // Whether the program has worked: its own `working` in this agent's life, in the agent
        // the user has seen that this report replaces, in a report the flip limit still holds,
        // or in the detected agent it takes over from (never detection's guess).
        let worked = osc.as_ref().is_some_and(|a| a.worked)
            || seen.as_ref().is_some_and(|a| a.source == "osc" && a.worked && !left)
            || p.osc.held.as_ref().is_some_and(|h| h.state == "running")
            || detected.as_ref().is_some_and(|a| !a.guess && a.state == "running");
        // The kind the report is for: the one it names, else the pane's `osc` agent's (or the
        // seen one's that it replaces).
        let rests_first = r.kind.as_deref().or(osc.as_ref().or(seen.as_ref().filter(|a| a.source == "osc" && !left)).map(|a| a.kind.as_str())).is_some_and(known_osc);
        // A `done` before any work ended nothing: the program is at rest. Only for a known agent
        // kind (interactive agents may print `done` where they mean `idle`, as they start):
        // any other program's `done` is its whole report, and alerts. A held `done` was judged
        // when it arrived.
        if r.state == "done" && !r.silent && !r.notification && !was_held && !worked && rests_first {
            r = OscReport { silent: true, exit_clears: true, message: None, ..r };
        }
        // Idle never touches an alert: a `done` or an `error` the user has not seen, or a
        // notification's wait (not the program's own `blocked`, which its idle ends), stays as
        // it is, with its text. It is still the program's newest word over a held report.
        if r.silent && osc.as_ref().is_some_and(|a| a.attention && (matches!(a.state.as_str(), "done" | "error") || (a.state == "waiting" && !a.exit_clears))) {
            if !was_held {
                p.osc.held = None;
            }
            return;
        }
        if osc.as_ref().is_some_and(|a| a.state == r.state && a.message == r.message && a.silent == r.silent) {
            // The program says again what the pane shows: that is its newest word, and an
            // older report still held is not applied over it.
            if !r.notification && !was_held {
                p.osc.held = None;
            }
            return;
        }
        let up = osc.as_ref().or(detected.as_ref()).is_some_and(|a| a.attention);
        let alerts = matches!(r.state, "waiting" | "done" | "error") && !r.silent;
        let owner = r.held_owner.unwrap_or_else(|| owner::resolve(p.pid, None, osc.as_ref().map(Agent::owner).or(seen_owner)));
        if !alerts {
            if !p.osc.flip() {
                p.osc.held = Some(OscReport { held_owner: Some(owner), ..r });
                return;
            }
        } else if up {
            if !p.osc.update() {
                p.osc.drop_one();
                return;
            }
        } else if !p.osc.rise() {
            // Counted once per report, not at every try of a held one.
            if !was_held {
                p.osc.drop_one();
            }
            // A state report is not lost to the bucket: it waits for the refill (`osc_tick`),
            // unless a newer report replaces it. A notification is dropped whole.
            if !r.notification {
                p.osc.held = Some(OscReport { held_owner: Some(owner), ..r });
            }
            return;
        }
        p.osc.held = None;
        // A held report of a state that ends with its program, whose program has exited since,
        // is dropped. What the pane shows is left alone: that program's own status went with
        // it (`detect_agent`), and an alert raised since is not this report's to remove.
        if was_held && (r.exit_clears || r.state == "running") && owner.group().is_some_and(|g| !platform::process_group_running(g)) {
            return;
        }
        let mut a = osc.unwrap_or_else(|| Agent::blank("other", r.state, "osc"));
        // Work it reports now, or a turn's end (only taken as one after work, above).
        a.worked = worked || r.state == "running" || (r.state == "done" && !r.silent);
        // What the detected agent leaves to the `osc` one that replaces it (`detect_agent`
        // carries the same the other way). The agent's own word that it works or rests clears
        // any earlier detection/BEL attention instead of carrying it forward.
        if let Some(o) = &detected {
            if r.state == "running" || r.silent {
                a.attention = false;
            } else {
                (a.attention, a.quiet, a.needs_user, a.tier, a.attention_id) = (o.attention, o.quiet, o.needs_user.filter(|_| o.attention), o.tier, o.attention_id);
                // Detection often reads a quiet agent as waiting before its own report says so:
                // the same state from the agent itself is news (as a hook taking over is).
                if r.state == "waiting" {
                    a.attention = true;
                }
            }
        }
        if let Some(kind) = r.kind {
            a.kind = kind;
        }
        a.state = r.state.into();
        a.message = r.message;
        a.set_owner(owner);
        p.osc.agent_idle = 0;
        a.pane_bound = true;
        a.exit_clears = r.exit_clears;
        a.silent = r.silent;
        a.needs_user_fixed = r.silent.then_some(false);
        if seen.is_some() {
            self.set_agent(p, None);
        }
        self.set_agent(p, Some(a));
    }

    /// An OSC 7501 report by a hook-reported agent `a` of a kind that speaks the protocol, naming
    /// itself (`osc_state` checked that). Its hooks do not cover every state, so:
    /// - `blocked` makes it wait, with the report's text (the pane's output: never for the
    ///   model), within the pane's rise and update limits. A refused rise is held, as in
    ///   `osc_state`;
    /// - `working`, while it waits because of such a report, sets it running again and clears
    ///   attention as a hook's `running` does. For a kind whose hook only reports turn completion
    ///   (Codex: `!hooks_report_session_start`), `working` also starts a new turn from `done`,
    ///   `error`, `starting`, or any wait (keeping `session`);
    /// - `idle` (or `clear`), while it waits because of such a report — or while a turn-end-only
    ///   hooked agent is `running` — ends that wait/turn: it rests, as a `done` that raises
    ///   nothing (`silent`), closing any open turn (`close_turn_at_rest`);
    /// - `error`, for a turn-end-only hooked agent, raises an error alert (within the pane's
    ///   limits, plain text).
    ///
    /// Everything else is ignored whole: the hooks say it.
    fn osc_hook_blocked(&self, p: &mut Pane, mut a: Agent, r: OscReport) {
        let was_held = r.held_owner.is_some();
        let notify_only = !crate::kinds::hooks_report_session_start(&a.kind);
        // A newer report of its own replaces a held one.
        p.osc.held = None;
        if r.clear {
            if (a.osc_blocked && a.state == "waiting") || (notify_only && a.state == "running") {
                a.state = "done".into();
                a.silent = true;
                a.needs_user_fixed = Some(false);
                a.message = None;
                a.message_from_output = false;
                a.osc_blocked = false;
                a.settling = false;
                a.stalled = false;
                let prompt = a.prompt.take();
                (a.tool, a.tool_input) = (None, None);
                a.choices.clear();
                a.questions.clear();
                a.question = None;
                self.set_agent(p, Some(a));
                self.close_turn_at_rest(p, prompt);
            }
            return;
        }
        match r.state {
            "waiting" => {
                if a.state == "waiting" && a.attention && a.message == r.message {
                    return;
                }
                if a.attention {
                    if !p.osc.update() {
                        p.osc.drop_one();
                        return;
                    }
                } else if !p.osc.rise() {
                    if !was_held {
                        p.osc.drop_one();
                    }
                    let owner = r.held_owner.unwrap_or_else(|| owner::resolve(p.pid, None, None));
                    p.osc.held = Some(OscReport { held_owner: Some(owner), ..r });
                    return;
                }
                a.message_from_output = true;
                a.osc_blocked = true;
                a.stalled = false;
                // It may rest after an earlier wait of its own (`idle`): this one is a real
                // wait again, and rises as one.
                a.silent = false;
                a.needs_user_fixed = None;
                if a.state != "waiting" {
                    a.state = "waiting".into();
                    a.message = r.message.clone();
                    self.set_agent(p, Some(a.clone()));
                }
                a.message = r.message;
                a.attention = true;
                self.set_agent(p, Some(a));
            }
            "running" if a.osc_blocked && a.state == "waiting" => {
                p.agent_last_activity = Instant::now();
                a.state = "running".into();
                a.message = None;
                a.message_from_output = false;
                a.osc_blocked = false;
                // What it asked was answered: nothing of the question is left to show or answer.
                a.choices.clear();
                a.questions.clear();
                a.question = None;
                self.set_agent(p, Some(a));
            }
            "running" if notify_only => {
                p.agent_last_activity = Instant::now();
                if a.state == "running" {
                    return;
                }
                a.state = "running".into();
                a.silent = false;
                a.needs_user_fixed = None;
                a.settling = false;
                a.stalled = false;
                a.stalled_alerted = false;
                a.osc_blocked = false;
                a.message = None;
                a.message_from_output = false;
                a.tail = None;
                a.prompt = None;
                (a.tool, a.tool_input) = (None, None);
                a.choices.clear();
                a.questions.clear();
                a.question = None;
                a.last_turn_id = None;
                a.turn_started = Some(unix_now());
                a.turn_git_token = self.pane_git_changes(p).and_then(|c| c.get("token").and_then(Value::as_str).map(String::from));
                self.set_agent(p, Some(a));
            }
            // Not `running`: no hook follows a rest, and the stall check would alert on it.
            "done" if r.silent && ((a.osc_blocked && a.state == "waiting") || (notify_only && a.state == "running")) => {
                a.state = "done".into();
                a.silent = true;
                a.needs_user_fixed = Some(false);
                a.message = None;
                a.message_from_output = false;
                a.osc_blocked = false;
                a.settling = false;
                a.stalled = false;
                // The turn it waited in is over: nothing of it is left on an agent at rest.
                let prompt = a.prompt.take();
                (a.tool, a.tool_input) = (None, None);
                a.choices.clear();
                a.questions.clear();
                a.question = None;
                self.set_agent(p, Some(a));
                self.close_turn_at_rest(p, prompt);
            }
            "error" if notify_only => {
                if a.state == "error" && a.attention && a.message == r.message {
                    return;
                }
                if a.attention {
                    if !p.osc.update() {
                        p.osc.drop_one();
                        return;
                    }
                } else if !p.osc.rise() {
                    if !was_held {
                        p.osc.drop_one();
                    }
                    let owner = r.held_owner.unwrap_or_else(|| owner::resolve(p.pid, None, None));
                    p.osc.held = Some(OscReport { held_owner: Some(owner), ..r });
                    return;
                }
                a.message_from_output = true;
                a.osc_blocked = false;
                a.stalled = false;
                a.settling = false;
                a.silent = false;
                a.needs_user_fixed = None;
                if a.state != "error" {
                    a.state = "error".into();
                    a.message = r.message.clone();
                    self.set_agent(p, Some(a.clone()));
                }
                a.message = r.message;
                a.attention = true;
                self.set_agent(p, Some(a));
            }
            _ => {}
        }
    }

    /// Closes the pane's open turn for a hook-reported agent that went to rest without a hook
    /// saying so (its own OSC 7501 `idle`, `osc_hook_blocked`): the record a turn's end writes
    /// (`agent_report_with_turn`), as `done`, `passive`, with no summary or reply, and its
    /// `agent.turn` event. Never an alert. No diff delta: nothing here waits for git. The
    /// agent keeps `turn_started`, so a `Stop` hook that still follows updates this record
    /// instead of adding one.
    fn close_turn_at_rest(&self, p: &mut Pane, prompt: Option<String>) {
        let Some(mut act) = p.turns.active.take() else { return };
        // The tool it waited on never ran to an end: the wait was cancelled.
        if let Some(pt) = act.pending_tool.take() {
            act.tools.push(crate::turns::TurnTool { name: pt.name, input: pt.input, ok: false, ms: Some(pt.started.elapsed().as_millis() as u64) });
        }
        let turn = crate::turns::Turn {
            turn_id: act.turn_id,
            session: act.session.or_else(|| p.agent.as_ref().and_then(|a| a.session.clone())),
            prompt: act.prompt.or(prompt),
            started_at: act.started_at,
            ended_at: Some(unix_now()),
            state: "done".into(),
            tier: AlertTier::Passive,
            summary: None,
            full_reply: None,
            tools: act.tools,
            diff_delta: None,
        };
        let (finalized, plan) = p.turns.push_finalized(turn);
        if let Some(a) = p.agent.as_mut() {
            a.last_turn_id = Some(finalized.turn_id);
        }
        self.turns.persist(p.id, plan);
        self.broadcast("agent.turn", json!({"pane": p.id, "turn": finalized.lightweight_json()}));
    }

    /// The program in the pane reports progress (None: it ended). It is the pane's `progress`,
    /// whatever agent the pane has, and makes none: clients that know nothing of it see
    /// nothing. Never an alert, an `agent` event or a history entry: a `pane` event, at most
    /// one per `OSC_PROGRESS_EVERY` (the end at once).
    fn osc_progress(&self, p: &mut Pane, progress: Option<clotho_vt::Progress>) {
        if p.progress == progress {
            return;
        }
        p.progress_owner = match progress {
            Some(_) => owner::resolve(p.pid, None, p.progress.map(|_| p.progress_owner)),
            None => Owner::Unknown,
        };
        p.osc.progress_idle = 0;
        p.progress = progress;
        if progress.is_none() || p.osc.progress_at.is_none_or(|t| t.elapsed() >= OSC_PROGRESS_EVERY) {
            self.progress_event(p);
        } else {
            p.osc.progress_dirty = true;
        }
    }

    fn progress_event(&self, p: &mut Pane) {
        p.osc.progress_at = Some(Instant::now());
        p.osc.progress_dirty = false;
        self.pane_event_transient(p);
    }

    /// Once a second: what the pane's limits held back.
    fn osc_tick(&self, p: &mut Pane) {
        if p.osc.progress_dirty && p.osc.progress_at.is_none_or(|t| t.elapsed() >= OSC_PROGRESS_EVERY) {
            self.progress_event(p);
        }
        if let Some(r) = p.osc.held.take() {
            self.osc_state(p, r);
        }
        // Counted, never quoted: the text is the program's.
        if p.osc.dropped > 0 && p.osc.dropped_since.is_none_or(|t| t.elapsed() >= osc_refill()) {
            log(format_args!("osc dropped pane={} count={}", p.id, p.osc.dropped));
            p.osc.dropped = 0;
            p.osc.dropped_since = None;
        }
    }

    /// Snapshot a pane's VT. Taking it applies a held synchronized update, whose replies (to
    /// live queries) go out like any others.
    fn snapshot(&self, p: &mut Pane, scrollback: Option<usize>) -> Vec<u8> {
        let data = p.vt.snapshot(scrollback);
        let events = p.vt.take_events();
        self.on_vt_events(p, events);
        data
    }

    fn push_snapshot(&self, p: &mut Pane) {
        let data = self.snapshot(p, None);
        let frame = Frame::Snapshot { pane: p.id, seq: p.vt_seq, cols: p.vt.cols(), rows: p.vt.rows(), data };
        let _ = self.holder.send(frame.encode());
        p.snap_seq = p.vt_seq;
        p.snap_at = Instant::now();
    }

    fn on_exit(&self, pane: u64, status: ExitStatus) {
        let Some(p) = self.pane(pane) else { return };
        let place = self.model.lock().unwrap().locate(pane);
        let how = match status {
            ExitStatus::Code(c) => format!("exit status {c}"),
            ExitStatus::Signal(s) => format!("signal {s}"),
        };
        match place {
            Some((ws, tab)) => log(format_args!("pane {pane} ended ({how}); its tab {tab} in workspace {ws} loses it")),
            None => log(format_args!("pane {pane} ended ({how})")),
        }
        let resolved = {
            let mut p = p.lock().unwrap();
            let resolved = p.agent.as_ref().filter(|a| a.attention).map(|a| (a.attention_id, a.quiet));
            p.exited = Some(status);
            p.paste_tx = None;
            p.paste_pending = 0;
            self.pane_event(&p);
            resolved
        };
        self.panes.lock().unwrap().remove(&pane);
        self.prune_client_presence_panes(&[pane]);
        self.turns.remove_pane(pane);
        if let Some(w) = &self.layout {
            w.st.lock().unwrap().last_exit = Some(Instant::now());
        }
        self.push.pane_gone(pane);
        if let Some((aid, quiet)) = resolved {
            self.broadcast("agent.resolved", json!({"pane": pane, "attention_id": aid}));
            if !quiet {
                self.push.notify_cleared(pane);
            }
        }
        self.to_holder(&ToHolder::Forget { pane });
        let removed = self.model.lock().unwrap().remove_pane(pane);
        if removed {
            self.model_changed();
        }
    }

    /// A client fell behind on a pane: once its queue drains, send a fresh snapshot.
    fn watch_lagging(&self, pane: u64, client: u64) {
        let Some(p) = self.pane(pane) else { return };
        let c = self.clients.lock().unwrap().get(&client).cloned();
        let Some(c) = c else { return };
        let holder = self.holder.clone();
        tokio::spawn(async move {
            while c.queued.load(Ordering::Relaxed) > CLIENT_LOW {
                if c.tx.is_closed() {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let mut p = p.lock().unwrap();
            let p = &mut *p;
            let mut clips = Vec::new();
            if let Some(s) = p.subs.get_mut(&client) {
                if s.lagging {
                    s.lagging = false;
                    s.client.json(json!({"event": "pane.resync", "data": {"pane": p.id}}));
                    let data = p.vt.snapshot(Some(DEFAULT_SCROLLBACK));
                    for ev in p.vt.take_events() {
                        match ev {
                            VtEvent::Reply(bytes) => {
                                let _ = holder.send(Frame::Input { pane: p.id, data: bytes }.encode());
                            }
                            // From a held synchronized update the snapshot just applied: live.
                            VtEvent::Clipboard { selection, text } => clips.push((selection, text)),
                            _ => {}
                        }
                    }
                    s.client.output(encode_snapshot_for(&s.client, p.id, p.vt_seq, p.vt.cols(), p.vt.rows(), data));
                }
            }
            for (selection, text) in clips {
                send_clipboard(p, selection, &text);
            }
        });
    }

    fn resize(&self, p: &mut Pane, cols: u16, rows: u16) {
        if (cols, rows) == (p.cols, p.rows) {
            return;
        }
        p.cols = cols;
        p.rows = rows;
        p.vt.resize(cols, rows);
        p.peek_resized = true;
        if p.agent.as_ref().is_some_and(|a| a.question.is_some()) {
            p.question_dirty.get_or_insert_with(Instant::now);
        }
        let seq = p.vt_seq;
        self.to_holder(&ToHolder::Resize { pane: p.id, cols, rows, seq });
        let frame = Frame::Json(json!({"event": "pane.resized", "data": {"pane": p.id, "cols": cols, "rows": rows, "seq": seq}})).encode();
        for s in p.subs.values() {
            s.client.control(frame.clone());
        }
        let mut data = p.json();
        data["rev"] = json!(self.next_rev());
        self.broadcast("pane", data);
    }

    /// The client whose viewport sets the size, while it still shows the pane.
    fn size_owner(p: &Pane) -> Option<u64> {
        p.size_client.filter(|c| p.subs.contains_key(c))
    }

    /// `client` focused the pane: its viewport (if it gave one) becomes the pane's size.
    fn focus_size(&self, p: &mut Pane, client: u64) {
        p.size_client = Some(client);
        if let Some((cols, rows)) = p.subs.get(&client).and_then(|s| s.viewport) {
            self.resize(p, cols, rows);
        }
    }

    /// `client` gave a new viewport: it resizes the pane only if that client owns the size, or
    /// nobody showing the pane does (then it takes it). Anyone else's is only recorded.
    fn apply_viewport_policy(&self, p: &mut Pane, client: u64) {
        match Self::size_owner(p) {
            Some(owner) if owner != client => {}
            _ => self.focus_size(p, client),
        }
    }

    fn input(&self, client: &Client, pane: u64, data: Vec<u8>) {
        let Some(p) = self.pane(pane) else { return };
        let mut p = p.lock().unwrap();
        let seen = self.input_locked(&mut p, client, data);
        drop(p);
        if seen {
            self.persist();
        }
    }

    /// `input` for a pane whose lock the caller holds: `data` goes to the pane as one write.
    /// True when the caller must `persist()` once the lock is released (a restored pane's note
    /// went).
    fn input_locked(&self, p: &mut Pane, client: &Client, data: Vec<u8>) -> bool {
        let pane = p.id;
        // Typing, or the app gaining focus: the user is at that Mac. Not the other reports a
        // terminal sends by itself: losing focus, or mouse motion from a pointer drifting over
        // a pane with mouse reporting on.
        if client.mac.load(Ordering::Relaxed) && (typed(&data) || data == b"\x1b[I") {
            *self.desktop_seen.lock().unwrap() = Some((Instant::now(), client.id));
        }
        // Typing in the pane: they have seen what it wanted (a held push is dropped).
        if typed(&data) {
            self.push.seen(pane);
        }
        if acts_on_program(&data, p.vt.mouse_reporting()) {
            p.last_written_at = Some(Instant::now());
        }
        let client = client.id;
        // Input never clears an agent's attention: opening a pane alone sends focus reports and
        // mouse motion. A reply makes the agent work again, and that clears it (set_agent).
        // Input marks the user present, but never picks the size: focus does (`pane.focus`).
        p.last_input_at = Some(Instant::now());
        p.last_input_client = Some(client);
        self.use_colors_of(p, client);
        // The user typing in a restored pane has seen it: the note goes (stored at once, so a
        // serve restart doesn't bring it back).
        let seen = p.restored.is_some() && typed(&data);
        if seen {
            p.restored = None;
            self.pane_event(p);
        }
        let _ = self.holder.send(Frame::Input { pane, data }.encode());
        seen
    }

    /// Queue pasted bytes for `pane` (feature `pane.paste`): records user presence like `input()`,
    /// sends small idle pastes (`<= 4 KiB`) immediately in one frame, and streams larger or
    /// back-to-back pastes asynchronously in paced 4 KiB chunks in strict per-pane FIFO order
    /// without blocking the client loop or starving interactive keystrokes.
    fn enqueue_paste(&self, client: &Client, pane: u64, payload: Vec<u8>) -> std::result::Result<(), RpcError> {
        let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
        if payload.is_empty() {
            return Ok(());
        }
        if client.mac.load(Ordering::Relaxed) {
            *self.desktop_seen.lock().unwrap() = Some((Instant::now(), client.id));
        }
        self.push.seen(pane);
        let seen = {
            let mut p = pp.lock().unwrap();
            if p.exited.is_some() || p.closing {
                return Err(err("not_found", format!("pane {pane} is closed")));
            }
            p.last_input_at = Some(Instant::now());
            p.last_input_client = Some(client.id);
            self.use_colors_of(&mut p, client.id);
            let seen = p.restored.is_some();
            if seen {
                p.restored = None;
                self.pane_event(&p);
            }
            p.last_written_at = Some(Instant::now());
            if p.paste_pending == 0 && payload.len() <= crate::paste::PASTE_CHUNK_SIZE {
                let _ = self.holder.send(Frame::Input { pane, data: payload }.encode());
            } else {
                let mut payload = Some(payload);
                for _ in 0..2 {
                    if p.paste_tx.as_ref().is_none_or(mpsc::Sender::is_closed) {
                        let (tx, rx) = mpsc::channel(crate::paste::PASTE_QUEUE_CAP);
                        p.paste_tx = Some(tx);
                        let daemon = self.me.get().cloned().unwrap_or_default();
                        let holder = self.holder.clone();
                        let pane_weak = Arc::downgrade(&pp);
                        tokio::spawn(run_paste_worker(daemon, holder, pane, pane_weak, rx));
                    }
                    let tx = p.paste_tx.as_ref().unwrap();
                    match tx.try_send(payload.take().unwrap()) {
                        Ok(()) => {
                            p.paste_pending += 1;
                            break;
                        }
                        Err(mpsc::error::TrySendError::Full(_)) => {
                            return Err(err("busy", "paste queue full for pane"));
                        }
                        Err(mpsc::error::TrySendError::Closed(returned)) => {
                            payload = Some(returned);
                            p.paste_tx = None;
                        }
                    }
                }
                if payload.is_some() {
                    return Err(err("internal", "paste worker unavailable"));
                }
            }
            seen
        };
        if seen {
            self.persist();
        }
        Ok(())
    }

    /// Mac presence relative to pane `p`:
    /// - `FocusedPane`: a connected Mac client has `client.presence` `focused` on `p`, or a
    ///   legacy Mac client without explicit presence typed in `p` within `presence()` while still
    ///   within `presence_ttl()`.
    /// - `AtMac`: a connected Mac client is `focused` (on another pane) or `present` (another app
    ///   frontmost, screen unlocked), or legacy `desktop_seen` is fresh.
    /// - `Away`: Mac is explicitly `away`, stale, or absent.
    fn mac_presence(&self, p: &Pane) -> MacPresence {
        let ttl = presence_ttl();
        let clients = self.clients.lock().unwrap();
        let mut at_mac = false;
        for c in clients.values() {
            if !c.mac.load(Ordering::Relaxed) {
                continue;
            }
            if let Some(cp) = c.presence.lock().unwrap().as_ref() {
                if cp.updated_at.elapsed() >= ttl {
                    continue;
                }
                match cp.state {
                    PresenceState::Focused if cp.focused_panes.contains(&p.id) => return MacPresence::FocusedPane,
                    PresenceState::Focused | PresenceState::Present => at_mac = true,
                    PresenceState::Away => {}
                }
            }
        }
        // Legacy Mac fallback (`client.active` or typing without newer `client.presence`).
        if let Some((at, cid)) = *self.desktop_seen.lock().unwrap() {
            if at.elapsed() < ttl {
                if let Some(c) = clients.get(&cid) {
                    let overridden = c.presence.lock().unwrap().as_ref().is_some_and(|cp| cp.updated_at >= at);
                    if !overridden {
                        if p.user_present() && p.last_input_client == Some(cid) {
                            return MacPresence::FocusedPane;
                        }
                        at_mac = true;
                    }
                }
            }
        }
        if at_mac { MacPresence::AtMac } else { MacPresence::Away }
    }

    /// Whether the user is actively viewing pane `p` on any connected client (used to make
    /// Tier-2 `review` turns quiet).
    fn user_present_at(&self, p: &Pane) -> bool {
        let ttl = presence_ttl();
        let clients = self.clients.lock().unwrap();
        for c in clients.values() {
            if let Some(cp) = c.presence.lock().unwrap().as_ref() {
                if cp.updated_at.elapsed() < ttl && cp.state == PresenceState::Focused && cp.focused_panes.contains(&p.id) {
                    return true;
                }
            }
        }
        if p.user_present() {
            let superseded = p.last_input_client.and_then(|cid| clients.get(&cid)).is_some_and(|c| {
                c.presence.lock().unwrap().as_ref().is_some_and(|cp| p.last_input_at.is_none_or(|t| cp.updated_at >= t))
            });
            if !superseded {
                return true;
            }
        }
        false
    }

    /// How long a remote iOS push for `p` is held based on Mac presence and alert tier:
    /// - Mac focused on `p`: `review` is quiet; `action` holds 20s (`focused_hold`) then escalates.
    /// - Mac focused on another pane or `present`: `action` holds 45s (`action_hold`), `review` holds 120s (`review_hold`).
    /// - Mac `away` or absent: 0s hold (`None`).
    fn hold_for(&self, p: &Pane, tier: AlertTier) -> Option<Duration> {
        let d = match (self.mac_presence(p), tier) {
            (MacPresence::FocusedPane, AlertTier::Action) => focused_hold(),
            (MacPresence::FocusedPane, AlertTier::Review | AlertTier::Passive) => return None,
            (MacPresence::AtMac, AlertTier::Action) => action_hold(),
            (MacPresence::AtMac, AlertTier::Review) => review_hold(),
            (MacPresence::AtMac, AlertTier::Passive) => return None,
            (MacPresence::Away, _) => return None,
        };
        (!d.is_zero()).then_some(d)
    }

    fn min_turn_duration(&self) -> Duration {
        Duration::from_millis(self.min_turn_ms.load(Ordering::Relaxed))
    }

    /// Effective `(mode, watch_once_scope, snoozed)` for pane `p` by inheriting
    /// pane -> workspace -> machine.
    fn effective_policy(&self, p: &Pane, now: f64) -> (NotifyMode, Option<WatchScope>, bool) {
        let ws = self.places.lock().unwrap().get(&p.id).map(|pl| pl.workspace_notify).unwrap_or_default();
        let m = *self.machine_notify.lock().unwrap();
        let mode = p.notify.mode.or(ws.mode).or(m.mode).unwrap_or(NotifyMode::Smart);
        let watch = if p.notify.watch_once {
            Some(WatchScope::Pane)
        } else if ws.watch_once {
            Some(WatchScope::Workspace)
        } else if m.watch_once {
            Some(WatchScope::Machine)
        } else {
            None
        };
        let snoozed = [p.notify.snooze_until, ws.snooze_until, m.snooze_until].into_iter().flatten().any(|t| t > now);
        (mode, watch, snoozed)
    }

    /// Classify an alerting state (`waiting`, `error`, or `done`) into `(tier, active_review,
    /// passive_drop_reason, watch_scope_to_disarm)`.
    fn classify_turn(&self, p: &Pane, a: &Agent, needs_user: bool, now: f64) -> (AlertTier, bool, Option<&'static str>, Option<WatchScope>) {
        if a.muted {
            return (AlertTier::Passive, false, Some("muted"), None);
        }
        let (mode, watch, snoozed) = self.effective_policy(p, now);
        if mode == NotifyMode::Muted {
            return (AlertTier::Passive, false, Some("muted"), None);
        }
        if snoozed {
            return (AlertTier::Passive, false, Some("snoozed"), None);
        }
        if a.silent || matches!(a.state.as_str(), "running" | "starting") {
            return (AlertTier::Passive, false, None, None);
        }
        if a.state == "waiting" {
            return (AlertTier::Action, false, None, None);
        }
        if a.state == "error" {
            return (AlertTier::Action, watch.is_some(), None, watch);
        }
        if a.state == "done" {
            if needs_user {
                return (AlertTier::Action, watch.is_some(), None, watch);
            }
            if watch.is_some() {
                return (AlertTier::Review, true, None, watch);
            }
            if mode == NotifyMode::NotifyDone {
                return (AlertTier::Review, true, None, None);
            }
            if mode == NotifyMode::ActionOnly {
                return (AlertTier::Passive, false, Some("action_only"), None);
            }
            let min_dur = self.min_turn_duration();
            let turn_long_enough = if min_dur.is_zero() {
                true
            } else if let Some(ts) = a.turn_started {
                (a.since - ts).max(0.0) >= min_dur.as_secs_f64()
            } else {
                // Unknown turn start (e.g. Codex `notify`-only or standalone report): don't filter.
                true
            };
            let current_token = self.pane_git_changes(p).and_then(|c| c.get("token").and_then(Value::as_str).map(String::from));
            let git_delta = match (&a.turn_git_token, &current_token) {
                (Some(before), Some(after)) => before != after,
                _ => false,
            };
            if turn_long_enough || git_delta {
                return (AlertTier::Review, false, None, None);
            }
            return (AlertTier::Passive, false, Some("trivial turn"), None);
        }
        (AlertTier::Passive, false, None, None)
    }

    /// Auto-disarm `watch_once` after firing once.
    fn disarm_watch(&self, p: &mut Pane, scope: WatchScope) {
        match scope {
            WatchScope::Pane => {
                p.notify.watch_once = false;
                self.persist_soon();
            }
            WatchScope::Workspace => {
                let wid = {
                    let mut places = self.places.lock().unwrap();
                    let wid = places.get(&p.id).and_then(|pl| pl.workspace_id);
                    if let Some(wid) = wid {
                        for pl in places.values_mut() {
                            if pl.workspace_id == Some(wid) {
                                pl.workspace_notify.watch_once = false;
                            }
                        }
                    }
                    wid
                };
                if let (Some(wid), Some(me)) = (wid, self.me.get().and_then(std::sync::Weak::upgrade)) {
                    tokio::spawn(async move {
                        let changed = {
                            let mut m = me.model.lock().unwrap();
                            if let Some(w) = m.workspace_mut(wid) {
                                let was = w.watch_once;
                                w.watch_once = false;
                                was
                            } else {
                                false
                            }
                        };
                        if changed {
                            me.model_changed();
                        }
                    });
                }
            }
            WatchScope::Machine => {
                self.machine_notify.lock().unwrap().watch_once = false;
                self.broadcast("settings", self.settings_json());
                self.persist_soon();
            }
        }
    }

    /// The colors applications in the pane get when they ask (OSC 4/10/11/12): those of the
    /// client last using it (typing or subscribing), else of the client that set colors last,
    /// else none (the terminal's dark defaults). Only connected clients count.
    fn pane_palette(&self, p: &Pane) -> Option<Arc<clotho_vt::Palette>> {
        let clients = self.clients.lock().unwrap();
        let colors = |c: &Arc<Client>| c.colors.lock().unwrap().clone();
        if let Some(c) = p.colors_client.and_then(|id| clients.get(&id)).and_then(colors) {
            return Some(c.0);
        }
        clients.values().filter_map(colors).max_by_key(|c| c.1).map(|c| c.0)
    }

    /// Apply the pane's palette to its terminal; an application that asked for mode 2031 is
    /// told when that switches between dark and light.
    fn refresh_palette(&self, p: &mut Pane) {
        let palette = self.pane_palette(p);
        if let Some(note) = p.vt.set_palette(palette) {
            self.on_vt_events(p, vec![VtEvent::Reply(note)]);
        }
    }

    fn use_colors_of(&self, p: &mut Pane, client: u64) {
        if p.colors_client != Some(client) {
            p.colors_client = Some(client);
            self.refresh_palette(p);
        }
    }

    fn refresh_palettes(&self) {
        let panes: Vec<_> = self.panes.lock().unwrap().values().cloned().collect();
        for p in panes {
            self.refresh_palette(&mut p.lock().unwrap());
        }
    }

    /// `hello.colors` / `client.colors`: null clears them.
    fn set_client_colors(&self, client: &Client, v: Option<&Value>) -> std::result::Result<(), RpcError> {
        let palette = match v {
            None | Some(Value::Null) => None,
            Some(v) => Some(Arc::new(parse_palette(v).map_err(|e| err("bad_request", format!("colors: {e}")))?)),
        };
        let seq = self.colors_seq.fetch_add(1, Ordering::Relaxed) + 1;
        *client.colors.lock().unwrap() = palette.map(|p| (p, seq));
        self.refresh_palettes();
        Ok(())
    }

    // ---- periodic work -----------------------------------------------------------------

    /// Replace a pane's agent. A new state gets a fresh `since` and, for waiting/done/error,
    /// `attention`. Sends `pane` (any change) and `agent` (appeared, gone, or new state).
    fn set_agent(&self, p: &mut Pane, mut new: Option<Agent>) {
        if new.is_none() {
            // The agent went away: nothing is left to answer its requests.
            p.retire(|_| true);
            for (_, pend) in p.pending.drain() {
                let _ = pend.tx.send(json!({"retired": true}));
            }
        }
        let old = p.agent.clone();
        let from = old.as_ref().map(|a| a.state.clone());
        let mut rewrite = None;
        // The rewrite's run starts here (None: none started); its end is awaited below.
        let mut started = None;
        let mut disarm: Option<WatchScope> = None;
        if let Some(a) = new.as_mut() {
            // Muting belongs to this agent: kept while it's the same one, restored after a
            // restart when it shows up again, gone with a new one.
            let restored = p.muted_agent.take().is_some_and(|(kind, pid, session)| {
                Agent { kind, pid, session, ..a.clone() }.same_as(&a.kind, a.pid, a.session.as_deref())
            });
            a.muted = restored || old.as_ref().is_some_and(|o| o.muted && o.same_as(&a.kind, a.pid, a.session.as_deref()));
            // A state that raised nothing (`silent`) reported again as one that may is news too.
            let changed = old.as_ref().map(|o| (&o.state, o.silent)) != Some((&a.state, a.silent));
            // A hook taking over from detection is news even in the same state: detection often
            // reads a quiet agent as waiting before its hook says it waits for permission.
            let hook_took_over = a.source == "hook" && old.as_ref().is_some_and(|o| o.source != "hook");
            let had = old.as_ref().is_some_and(|o| o.attention);
            let now = unix_now();
            a.since = match &old {
                Some(o) if !changed => o.since,
                _ => now,
            };
            // A second `done` with new text after an earlier `done` was dropped as passive
            // re-evaluates whether the updated reply needs the user.
            let re_evaluate_done = a.state == "done"
                && a.source != "detected"
                && !had
                && !a.settling
                && !a.silent
                && old.as_ref().is_some_and(|o| !o.settling && (o.message != a.message || o.tail != a.tail || o.needs_user_fixed != a.needs_user_fixed));
            // What the reporter said about its finished step stands.
            if let Some(fixed) = a.needs_user_fixed.filter(|_| a.state == "done") {
                a.needs_user = Some(fixed);
            }
            if changed || hook_took_over || re_evaluate_done {
                // Raised only by exact signals: a hook's report of waiting/done/error, or a BEL
                // (handled by the caller). Cleared only by the agent working again, told by a
                // hook or by Claude's title, never by a guess from output (or by input: the
                // user looking at a pane sends focus and mouse reports; see `input`). Also
                // cleared by agent.ack and when the agent goes away.
                // The pane's own output (`osc`) is as exact as a hook.
                let hook = a.source != "detected";
                let working = !a.guess && matches!(a.state.as_str(), "running" | "starting");
                a.present_at_done = a.state == "done" && self.user_present_at(p);
                // Waiting and errors need the user. A finished turn may: the rewrite says (or
                // the guess below, once attention is up).
                if hook && matches!(a.state.as_str(), "waiting" | "error") {
                    a.needs_user = Some(true);
                } else if a.state != "done" {
                    a.needs_user = None;
                }
                if hook && matches!(a.state.as_str(), "waiting" | "done" | "error") && !a.silent {
                    let provisional_nu = if a.state == "done" {
                        a.needs_user.unwrap_or_else(|| crate::summary::needs_user_guess(a.message.as_deref(), a.tail.as_deref()))
                    } else {
                        true
                    };
                    let (class_tier, active_rev, drop_reason, watch_scope) = self.classify_turn(p, a, provisional_nu, now);
                    if class_tier == AlertTier::Passive {
                        if !had {
                            if let Some(reason) = drop_reason {
                                self.push.dropped(p.id, &a.kind, &a.state, a.needs_user.or(Some(provisional_nu)), reason);
                            }
                        }
                        a.attention = false;
                        a.settling = false;
                        a.tier = AlertTier::Passive;
                        a.active_review = false;
                    } else {
                        // A hook's `done` settles first (`settle()`): agents often go on by
                        // themselves right after a turn ends, and that is no reason to call the
                        // user. Waiting, errors, and already-exited OSC 133 shell commands raise
                        // at once; so does `done` when settling is off.
                        let settle_now = a.state == "done" && !had && !settle().is_zero() && !(a.source == "osc" && a.kind == "shell");
                        let raise = !settle_now;
                        a.attention = raise || (had && !working);
                        a.settling = settle_now;
                        a.tier = if settle_now { AlertTier::Passive } else { class_tier };
                        a.active_review = !settle_now && active_rev;
                        if !settle_now && a.attention && !had {
                            disarm = watch_scope;
                        }
                    }
                } else {
                    // Idle (`silent`) ends the program's own wait: the user answered it. And
                    // the program's own first word that it rests stands over what detection
                    // read from its output (a BEL), so an idle agent never has attention.
                    let rests = a.silent && old.as_ref().is_some_and(|o| o.state == "waiting" || (o.source == "detected" && a.source == "osc"));
                    let osc_unblocked = !a.osc_blocked && old.as_ref().is_some_and(|o| o.source == "detected" && o.osc_blocked);
                    a.attention = had && !working && !rests && !osc_unblocked;
                    a.settling = false;
                    a.active_review = false;
                    a.tier = if a.attention {
                        old.as_ref().map(|o| o.tier).filter(|t| *t != AlertTier::Passive).unwrap_or(AlertTier::Action)
                    } else {
                        AlertTier::Passive
                    };
                }
            } else if a.attention {
                if had && a.guess {
                    // Detection's output-only guess never clears or reclassifies an already-raised
                    // attention (e.g. a BEL followed by redraw output).
                    a.tier = old.as_ref().map(|o| o.tier).filter(|t| *t != AlertTier::Passive).unwrap_or(AlertTier::Action);
                    a.active_review = old.as_ref().is_some_and(|o| o.active_review);
                } else {
                    let provisional_nu = a.needs_user.unwrap_or_else(|| a.state != "done" || crate::summary::needs_user_guess(a.message.as_deref(), a.tail.as_deref()));
                    let (class_tier, active_rev, drop_reason, watch_scope) = self.classify_turn(p, a, provisional_nu, now);
                    if class_tier == AlertTier::Passive {
                        if !had {
                            if let Some(reason) = drop_reason {
                                self.push.dropped(p.id, &a.kind, &a.state, a.needs_user.or(Some(provisional_nu)), reason);
                            }
                        }
                        a.attention = false;
                        a.settling = false;
                        a.tier = AlertTier::Passive;
                        a.active_review = false;
                    } else {
                        a.tier = class_tier;
                        a.active_review = active_rev;
                        if !had {
                            disarm = watch_scope;
                        }
                    }
                }
            } else {
                a.tier = AlertTier::Passive;
                a.active_review = false;
            }
            // Never unknown while attention is up.
            if a.attention && a.needs_user.is_none() {
                a.needs_user = Some(a.state != "done" || crate::summary::needs_user_guess(a.message.as_deref(), a.tail.as_deref()));
            }
            // The agent went on working before its `done` settled: that turn's end is no news.
            // Nor is it when the program went idle meanwhile (the user is typing in the pane).
            if let Some(o) = old.as_ref().filter(|o| o.settling && (matches!(a.state.as_str(), "running" | "starting") || (a.silent && !o.silent))) {
                self.push.dropped(p.id, &o.kind, &o.state, o.needs_user, "settled away");
            }
            // A Tier-2 `review` turn that ends while the user is at the pane is quiet (no banner,
            // no push). Tier-1 `action` (permission prompt, blocking question, error, or `done`
            // with `needs_user == true`) is never quiet: it alerts on Mac and holds remote iOS
            // push for 20s before escalating.
            let rose = a.attention && !had;
            a.quiet = if rose {
                a.tier == AlertTier::Review && (self.user_present_at(p) || a.present_at_done)
            } else {
                old.as_ref().is_some_and(|o| o.quiet)
            };
            // Stamp monotonic `attention_id` on each attention rise; clear when attention clears.
            a.attention_id = if rose {
                Some(self.next_attention_id.fetch_add(1, Ordering::SeqCst))
            } else if a.attention {
                old.as_ref().and_then(|o| o.attention_id).or(a.attention_id)
            } else {
                None
            };
            // A rewrite belongs to its state and text (the message and the reply's end): kept
            // while they are, gone with them.
            match old.as_ref().filter(|o| o.state == a.state && o.message == a.message && o.tail == a.tail && o.since == a.since) {
                Some(o) => (a.rewrite, a.rewrite_pending, a.rewrite_tried) = (o.rewrite.clone(), o.rewrite_pending, o.rewrite_tried),
                None => (a.rewrite, a.rewrite_pending, a.rewrite_tried) = (None, false, false),
            }
            // Each non-passive rise that notifies gets its text rewritten (crate::summary), and
            // so does a turn's end as it starts to settle (unless the user is at the pane: its
            // rise will be quiet), so the text and the label are there when it rises. Passive
            // turns skip Haiku rewrite altogether.
            let entered = a.settling && !old.as_ref().is_some_and(|o| o.settling && o.since == a.since);
            // Never for text from the pane's output (an `osc` agent's, or a notification a
            // detected agent took): it is shown as it came, and not sent to a model.
            if ((rose && !a.quiet && a.tier != AlertTier::Passive) || (entered && !a.present_at_done)) && !a.rewrite_tried && !a.untrusted_text() {
                started = self.summary.start(a.summary_input());
                a.rewrite_pending = started.is_some();
                a.rewrite_tried = started.is_some();
            }
            // The push for a rise waits for the rewrite still under way.
            if !a.rewrite_pending {
                p.rewrite_rx = None;
            } else if let Some(rx) = &started {
                p.rewrite_rx = Some((a.since, rx.clone()));
            }
            if rose && !a.quiet && a.rewrite_pending {
                rewrite = p.rewrite_rx.as_ref().filter(|(since, _)| *since == a.since).map(|(_, rx)| rx.clone());
            }
        } else {
            p.rewrite_rx = None;
        }
        // A question that can be answered from now on (it arrived, or the agent's own `blocked`
        // did): what an earlier screen showed says nothing about it, so it is read again.
        let offered = |a: &Agent| a.question.as_ref().filter(|q| a.answerable(q)).map(|q| q.id.clone());
        if let Some(a) = new.as_mut() {
            let id = offered(a);
            if id.is_some() && id != old.as_ref().and_then(offered) {
                if let Some(q) = a.question.as_mut() {
                    q.shown = None;
                }
                p.question_dirty = Some(Instant::now());
                p.question_doubt = None;
            }
        }
        if new == old {
            return;
        }
        p.agent = new;
        if let Some(scope) = disarm {
            self.disarm_watch(p, scope);
        }
        // Keep `ny` (current Tier-1 `action` panes on this machine) strictly synchronized.
        self.push.set_action_pane(p.id, p.agent.as_ref().is_some_and(|a| a.attention && a.tier == AlertTier::Action));
        // Leaving the settle window (the agent works again or went away, the rise, an ack) is
        // stored at once, as entering it is: a daemon killed right after must not come back
        // with a window to finish, and push for a working agent or push a second time.
        if old.as_ref().is_some_and(|o| o.settling) && !p.agent.as_ref().is_some_and(|a| a.settling) {
            self.persist_soon();
        }
        if let (Some(rx), Some(a)) = (started, p.agent.as_ref()) {
            self.await_rewrite(p.id, a, rx);
        }
        // Settling starts its timer, once for that `done` (a second report of it keeps it).
        if let Some(a) = p.agent.as_ref().filter(|a| a.settling) {
            if !old.as_ref().is_some_and(|o| o.settling && o.since == a.since) {
                self.arm_settle(p.id, a.since, settle(), true);
            }
        }
        // Live Activities following this pane: kind, state, times, and the detail a
        // notification carries (the tool and its input; the summary when it waits or ends).
        self.push.agent(p.id, p.agent.as_ref().and_then(Agent::live));
        match (&old, &p.agent) {
            (Some(o), None) => p.record("gone", Some(&o.state), Some(o)),
            // Detection's output-only guesses flip with every redraw: an agent's arrival is
            // logged, its guessed states are not.
            (Some(o), Some(a)) if a.guess && o.guess && o.kind == a.kind => {}
            (_, Some(a)) => {
                let event = if from.as_deref() != Some(a.state.as_str()) {
                    "state"
                } else if old.as_ref().is_some_and(|o| o.attention != a.attention) {
                    "attention"
                } else {
                    "update"
                };
                p.record(event, from.as_deref(), None);
            }
            (None, None) => {}
        }
        let attention = |a: &Option<Agent>| a.as_ref().is_some_and(|a| a.attention);
        let cleared_resolved = if attention(&old) != attention(&p.agent) {
            let alert = p.agent.as_ref().map(|a| self.alert_of(p, a));
            let quiet = p.agent.as_ref().is_some_and(|a| a.quiet);
            let hold = p.agent.as_ref().filter(|a| a.attention).and_then(|a| self.hold_for(p, a.tier));
            self.push.attention(p.id, attention(&p.agent), alert, quiet, rewrite, hold);
            if attention(&old) && !attention(&p.agent) {
                old.as_ref().map(|o| (o.attention_id, o.quiet))
            } else {
                None
            }
        } else {
            if let (Some(o), Some(a)) = (&old, &p.agent) {
                // Attention stays up and the agent says something else (a second `done`): a push
                // for this rise that has not gone out yet (held, waiting for its rewrite or for the
                // per-pane interval) goes out with the new text and its label.
                // Only for a state that alerts: detection's output-only guess (`running` while
                // attention stays up) is not what the push says.
                let alerts = !a.guess && matches!(a.state.as_str(), "waiting" | "done" | "error");
                let other_text = o.state != a.state || o.message != a.message || o.tail != a.tail;
                if a.attention && alerts && (other_text || o.needs_user != a.needs_user || o.tier != a.tier) {
                    self.push.refresh(p.id, self.alert_of(p, a), other_text);
                }
            }
            None
        };
        // A state change, or attention newly raised in the same state (a hook taking over).
        let transition = from.as_deref() != p.agent.as_ref().map(|a| a.state.as_str()) || (!attention(&old) && attention(&p.agent));
        self.pane_event(p);
        if transition {
            self.broadcast("agent", json!({"pane": p.id, "agent": p.agent.as_ref().map(Agent::json), "from": from}));
        }
        if let Some((aid, was_quiet)) = cleared_resolved {
            self.broadcast("agent.resolved", json!({"pane": p.id, "attention_id": aid}));
            if !was_quiet {
                self.push.notify_cleared(p.id);
            }
        }
    }

    /// When the rewrite started for `a` ends: its text becomes the agent's `summary` and its
    /// label the agent's `needs_user` (a `pane` event, and Live Activities follow), if the agent
    /// is still in that state with that text (message and tail). A failed rewrite only clears
    /// `summary_pending`.
    /// Clients hear (`settings`) when the run changed whether rewrites work.
    fn await_rewrite(&self, pane: u64, a: &Agent, mut rx: RewriteRx) {
        let Some(me) = self.me.get().and_then(std::sync::Weak::upgrade) else { return };
        let (state, message, tail, since) = (a.state.clone(), a.message.clone(), a.tail.clone(), a.since);
        let health = |d: &Daemon| {
            let h = d.summary.health_json();
            (h["state"].clone(), h["reason"].clone())
        };
        let before = health(self);
        tokio::spawn(async move {
            let done = rx.wait_for(Option::is_some).await.ok().and_then(|v| v.clone());
            if health(&me) != before {
                me.broadcast("settings", me.settings_json());
            }
            let Some(pp) = me.pane(pane) else { return };
            let mut p = pp.lock().unwrap();
            let Some(mut a) = p.agent.clone().filter(|a| a.state == state && a.message == message && a.tail == tail && a.since == since && a.rewrite_pending) else { return };
            a.rewrite_pending = false;
            let mut downgraded_resolved: Option<(Option<u64>, &'static str)> = None;
            let mut became_quiet = false;
            if let Some(r) = done {
                a.rewrite = Some(r.text);
                // The model's label decides for a finished turn; waiting and errors stay true.
                if a.state == "done" && a.needs_user_fixed.is_none() {
                    a.needs_user = r.needs_user.or(a.needs_user);
                    if a.attention {
                        if a.needs_user == Some(true) {
                            a.tier = AlertTier::Action;
                        } else if a.active_review {
                            a.tier = AlertTier::Review;
                            if me.user_present_at(&p) || a.present_at_done {
                                a.quiet = true;
                                became_quiet = true;
                            }
                        } else {
                            let (new_tier, new_active, drop_reason, _) = me.classify_turn(&p, &a, false, unix_now());
                            match new_tier {
                                AlertTier::Passive => {
                                    let old_aid = a.attention_id;
                                    a.attention = false;
                                    a.tier = AlertTier::Passive;
                                    a.attention_id = None;
                                    a.active_review = false;
                                    downgraded_resolved = Some((old_aid, drop_reason.unwrap_or("passive")));
                                }
                                AlertTier::Review => {
                                    a.tier = AlertTier::Review;
                                    a.active_review = new_active;
                                    if me.user_present_at(&p) || a.present_at_done {
                                        a.quiet = true;
                                        became_quiet = true;
                                    }
                                }
                                AlertTier::Action => {
                                    a.tier = AlertTier::Action;
                                }
                            }
                        }
                    }
                }
            }
            let is_action = a.attention && a.tier == AlertTier::Action;
            let live = a.live();
            let completed_rewrite = a.rewrite.is_some();
            if completed_rewrite {
                if let Some(tid) = a.last_turn_id {
                    let new_summary = a.summary();
                    let new_tier = a.tier;
                    let changed = p
                        .turns
                        .query(Some(tid.saturating_sub(1)), 50)
                        .into_iter()
                        .find(|t| t.turn_id == tid)
                        .is_some_and(|t| t.summary != new_summary || t.tier != new_tier);
                    if changed {
                        if let Some((_, plan)) = p.turns.update_turn(tid, |t| {
                            t.summary = new_summary;
                            t.tier = new_tier;
                        }) {
                            me.turns.persist(pane, plan);
                        }
                    }
                }
            }
            p.agent = Some(a);
            p.rewrite_rx = None;
            if completed_rewrite {
                me.persist_soon();
            }
            if let Some((old_aid, reason)) = downgraded_resolved {
                let already_sent = me.push.downgrade_to_passive(pane, reason);
                me.push.agent(pane, live);
                me.pane_event(&p);
                me.broadcast("agent.resolved", json!({"pane": pane, "attention_id": old_aid}));
                if already_sent {
                    me.push.notify_cleared(pane);
                }
            } else {
                if became_quiet {
                    me.push.seen(pane);
                }
                me.push.set_action_pane(pane, is_action);
                me.push.agent(pane, live);
                me.pane_event(&p);
            }
        });
    }

    /// Store the state now, from a task: `persist` locks every pane, so it can't run under a
    /// pane's lock. Marked dirty again after, so the next tick stores once more: a store that
    /// started earlier (entering the window) may have reached the holder after this one.
    fn persist_soon(&self) {
        let Some(me) = self.me.get().and_then(std::sync::Weak::upgrade) else { return };
        tokio::spawn(async move {
            me.persist();
            me.dirty.store(true, Ordering::Relaxed);
        });
    }

    /// Start the timer of a settling `done` (the agent's `since` names it): `finish_settle`
    /// after `wait`. `save`: store the state first (not waiting for the next tick), so a restart
    /// right after the turn ended still finds it settling.
    fn arm_settle(&self, pane: u64, since: f64, wait: Duration, save: bool) {
        let Some(me) = self.me.get().and_then(std::sync::Weak::upgrade) else { return };
        tokio::spawn(async move {
            if save {
                me.persist();
            }
            tokio::time::sleep(wait).await;
            me.finish_settle(pane, since);
        });
    }

    /// The settle time of the `done` reported at `since` passed. If the agent is still there,
    /// done and settling (it didn't go on, wasn't acknowledged or cleared), its attention rises
    /// now: an `agent` event with `from` equal to its state, a `pane` event, and the push.
    fn finish_settle(&self, pane: u64, since: f64) {
        let Some(pp) = self.pane(pane) else { return };
        let mut p = pp.lock().unwrap();
        let Some(mut a) = p.agent.clone().filter(|a| a.state == "done" && a.settling && a.since == since) else { return };
        a.settling = false;
        a.attention = true;
        // The rewrite's label if it came in time (a later one still replaces the guess).
        a.needs_user = a.needs_user.or_else(|| Some(crate::summary::needs_user_guess(a.message.as_deref(), a.tail.as_deref())));
        self.set_agent(&mut p, Some(a));
        if let Some((tid, tier, summary)) = p.agent.as_ref().and_then(|a| a.last_turn_id.map(|id| (id, a.tier, a.summary()))) {
            if let Some((_, plan)) = p.turns.update_turn(tid, |t| {
                t.tier = tier;
                if summary.is_some() {
                    t.summary = summary;
                }
            }) {
                self.turns.persist(pane, plan);
            }
        }
    }

    /// `agent.mute`: set or clear the pane's agent's `muted`. Muting clears attention.
    fn mute(&self, p: &mut Pane, on: bool) {
        let Some(old) = p.agent.clone() else { return };
        if old.muted == on {
            return;
        }
        let mut a = old.clone();
        a.muted = on;
        if on {
            // Muted while it settled: nothing rises later, and the log says why.
            if a.settling {
                self.push.dropped(p.id, &a.kind, &a.state, a.needs_user, "muted");
            }
            a.attention = false;
            a.settling = false;
            a.tier = AlertTier::Passive;
            a.attention_id = None;
            a.active_review = false;
        }
        p.agent = Some(a);
        p.record(if on { "mute" } else { "unmute" }, Some(&old.state), None);
        if old.attention && on {
            self.push.set_action_pane(p.id, false);
            self.push.attention(p.id, false, None, false, None, None);
        }
        self.pane_event(p);
        self.broadcast("agent", json!({"pane": p.id, "agent": p.agent.as_ref().map(Agent::json), "from": old.state}));
        if old.attention && on {
            self.broadcast("agent.resolved", json!({"pane": p.id, "attention_id": old.attention_id}));
            if !old.quiet {
                self.push.notify_cleared(p.id);
            }
        }
    }

    /// Detection (no hooks): who is in the foreground of the pane's terminal, and is it busy.
    fn detect_agent(&self, p: &mut Pane) {
        if p.exited.is_some() {
            return;
        }
        let fg = platform::foreground(p.pid).filter(|f| f.pgrp != p.pid);
        // Progress ends with its owner (`crate::owner` has the rule).
        if p.progress.is_some() && !owner::still_owned(p.pid, &mut p.progress_owner, &mut p.osc.progress_idle) {
            self.osc_progress(p, None);
        }
        if !p.agent.as_ref().is_some_and(Agent::ends_with_owner) {
            p.osc.agent_idle = 0;
        }
        // Hook-reported agents: only clear them once their process is gone.
        if let Some(a) = p.agent.as_ref().filter(|a| a.source == "hook" && !a.pane_bound) {
            if a.pid.is_some_and(|pid| !platform::process_alive(pid)) {
                self.set_agent(p, None);
            }
            return;
        }
        let kind = fg.as_ref().and_then(|f| agent_kind(&f.names));
        // Agents that belong to the pane (`pane_bound`): what calls the user stays after the
        // reporter exited; work (and an OSC 7501 `blocked`, and what the user has seen) ends
        // with its owner.
        // A known agent in the foreground takes over from one (a program's `osc` status, a
        // script's report), unless that already names itself as that kind (its own reports are
        // exact; detection would only guess).
        if let Some(a) = p.agent.as_ref().filter(|a| a.pane_bound) {
            if !kind.is_some_and(|k| k != a.kind) {
                if a.ends_with_owner() {
                    let mut owner = a.owner();
                    if !owner::still_owned(p.pid, &mut owner, &mut p.osc.agent_idle) {
                        self.set_agent(p, None);
                    } else if let Some(a) = p.agent.as_mut().filter(|a| a.owner() != owner) {
                        // A job took it: stored with the pane at the next save, no event.
                        a.set_owner(owner);
                    }
                }
                return;
            }
        }
        // What a pane-bound agent leaves to the detected one that replaces it.
        let carried = p.agent.as_ref().filter(|a| a.pane_bound).cloned();
        match (kind, p.agent.clone()) {
            (None, Some(_)) => self.set_agent(p, None),
            (None, None) => {}
            (Some(kind), current) => {
                let busy = p.last_output.elapsed() < AGENT_ACTIVE;
                let mut a = current.filter(|a| a.kind == kind && a.source == "detected").unwrap_or(Agent { pid: fg.as_ref().map(|f| f.pgrp), ..Agent::blank(kind, "starting", "detected") });
                if let Some(o) = &carried {
                    (a.attention, a.quiet, a.needs_user, a.tier, a.attention_id) = (o.attention, o.quiet, o.needs_user.filter(|_| o.attention), o.tier, o.attention_id);
                }
                // Another process of that kind (quit and started again): not the same agent.
                let pgrp = fg.as_ref().map(|f| f.pgrp);
                if a.pid != pgrp {
                    a.pid = pgrp;
                    a.session = None;
                    p.session_probe = None;
                }
                // No hook tells a detected Claude Code's session: its own record does.
                if kind == "claude" && p.session_probe.is_none_or(|t| t.elapsed() >= CLAUDE_SESSION_PROBE) {
                    p.session_probe = Some(Instant::now());
                    if let Some(s) = a.pid.and_then(crate::agents::claude_session_of) {
                        a.session = Some(s);
                    }
                }
                let fresh = a.state == "starting" && p.agent.is_none();
                if !fresh {
                    // Claude Code's title says it best: a spinner glyph while it works, ✳ when
                    // idle. Otherwise quiet after activity reads as waiting (a BEL also sets it).
                    let (state, guess) = match (kind, title_activity(p.title.as_deref())) {
                        ("claude", Some(working)) => (if working { "running" } else { "waiting" }, false),
                        _ => (if busy { "running" } else { "waiting" }, true),
                    };
                    if a.state != state {
                        a.state = state.into();
                        // A guess clears nothing: what raised attention (a notification's
                        // text) stays with it.
                        if !(guess && a.attention) {
                            a.message = None;
                            a.message_from_output = false;
                        }
                    }
                    a.guess = guess;
                }
                if let Some(o) = carried.filter(|o| o.attention) {
                    a.message_from_output = o.untrusted_text();
                    a.message = o.message;
                }
                self.set_agent(p, Some(a));
            }
        }
    }

    /// Configurable stalled-agent detection (feature `agent.rich`): if a hooked agent stays
    /// `running` with neither PTY output nor hook/tool events for >= `stall_timeout_ms`, raise a
    /// Tier-1 `action` stalled alert once per silence window. Cleared when output, tool, or state
    /// resumes (or via `agent.ack`, without re-firing until activity resumes).
    fn check_stall(&self, p: &mut Pane) {
        let timeout_ms = self.stall_timeout_ms.load(Ordering::Relaxed);
        if timeout_ms == 0 || p.exited.is_some() {
            return;
        }
        let Some(a) = p.agent.as_ref() else { return };
        if a.source != "hook" || a.pane_bound || a.state != "running" || a.stalled_alerted || a.muted {
            return;
        }
        if p.agent_last_activity.elapsed() < Duration::from_millis(timeout_ms) {
            return;
        }
        let mut stalled = a.clone();
        stalled.state = "waiting".into();
        stalled.stalled = true;
        stalled.stalled_alerted = true;
        stalled.message = Some("Agent appears stalled (no output or tool activity)".into());
        stalled.attention = true;
        self.set_agent(p, Some(stalled));
    }

    /// A session that began and was asked nothing comes to rest. The agents' hooks say when a
    /// session starts (`starting`), when a prompt or a tool does, and when a turn ends, but
    /// none says "at the prompt, with nothing asked": a local slash command fires no hook, and
    /// nor does sitting there. So a hook-reported agent whose `starting` is its own hook's
    /// session start (`Agent::session_start`), and that no other report has followed for
    /// `start_rest()`, becomes what it is: at rest, as an OSC 7501 `idle` is (`done` and
    /// `silent`, `idle` for clients). Nothing ended, so nothing rises, settles, is rewritten or
    /// pushed, and no turn is recorded. The next hook report starts a turn as it does from any
    /// `done` (`agent_report_with_turn`), and nothing of the rest is left on that agent.
    ///
    /// Left alone: a script's or a person's `starting` (not marked, or pane-bound: it ends
    /// with its owner), an agent with attention up or a permission request open, and a Claude
    /// Code whose title shows its spinner (it works, whatever its hooks did not say: looked at
    /// again at every tick, so it rests once the title does).
    fn rest_after_start(&self, p: &mut Pane) {
        let starting = |a: &Agent| a.session_start && a.state == "starting" && a.source == "hook" && !a.pane_bound;
        let Some(a) = p.agent.as_ref().filter(|a| starting(a)) else {
            p.session_start_at = None;
            return;
        };
        if p.exited.is_some() {
            return;
        }
        // Restored with the pane: the time starts with the first look.
        if p.session_start_at.get_or_insert_with(Instant::now).elapsed() < start_rest() {
            return;
        }
        if a.attention || !a.requests.is_empty() || (a.kind == "claude" && title_activity(p.title.as_deref()) == Some(true)) {
            return;
        }
        let mut rest = a.clone();
        rest.state = "done".into();
        rest.silent = true;
        rest.needs_user_fixed = Some(false);
        rest.session_start = false;
        rest.settling = false;
        rest.message = None;
        rest.message_from_output = false;
        p.session_start_at = None;
        self.set_agent(p, Some(rest));
    }

    fn agent_report_fast(&self, p: &Value) -> RpcResult {
        let (res, work) = self.agent_report_with_turn(p, None)?;
        if let (Some(work), Some(me)) = (work, self.me.get().and_then(std::sync::Weak::upgrade)) {
            // Spawn git baseline/delta off the RPC reply path so `clothod report` (500ms hook
            // timeout) never stalls on repository I/O or global `git_slots` contention.
            tokio::spawn(async move {
                me.run_turn_git_work(work).await;
            });
        }
        Ok(res)
    }

    async fn run_turn_git_work(&self, work: TurnGitWork) {
        use crate::{changes, git};
        match work {
            TurnGitWork::SnapshotBaseline { pane, turn_id, loc, tx } => {
                let slots = self.git_slots.clone();
                let snap = tokio::time::timeout(Duration::from_millis(1200), async {
                    let _slot = slots.acquire_owned().await.ok()?;
                    let head_text = std::fs::read_to_string(loc.gitdir.join("HEAD")).unwrap_or_default();
                    let head = git::head_sha(&loc.commondir, &head_text);
                    let branch = match git::parse_head(&head_text) {
                        git::Head::Branch(b) => Some(b),
                        _ => None,
                    };
                    let base = git::base_ref(&loc.commondir, branch.as_deref()).map(|(name, sha)| changes::Base { name, sha });
                    let repo = crate::gitrun::Repo::open(&loc.root).await.ok()?;
                    changes::turn_snapshot(&repo, head.as_deref(), base.as_ref()).await
                })
                .await
                .ok()
                .flatten();
                if let (Some(snap_clone), Some(pp)) = (snap.clone(), self.pane(pane)) {
                    let mut pp = pp.lock().unwrap();
                    if let Some(active) = pp.turns.active.as_mut().filter(|a| a.turn_id == turn_id) {
                        active.git_baseline = Some(snap_clone);
                    }
                }
                let _ = tx.send(Some(snap));
            }
            TurnGitWork::FinalizeDelta { pane, turn_id, loc, baseline, baseline_rx } => {
                let baseline = match baseline {
                    Some(b) => Some(b),
                    None => match baseline_rx {
                        Some(mut rx) => tokio::time::timeout(Duration::from_millis(1500), rx.wait_for(Option::is_some))
                            .await
                            .ok()
                            .and_then(|r| r.ok())
                            .and_then(|v| v.clone().flatten()),
                        None => None,
                    },
                };
                let delta = if let Some(baseline) = baseline {
                    let slots = self.git_slots.clone();
                    tokio::time::timeout(Duration::from_millis(1500), async {
                        let _slot = slots.acquire_owned().await.ok()?;
                        let head_text = std::fs::read_to_string(loc.gitdir.join("HEAD")).unwrap_or_default();
                        let head = git::head_sha(&loc.commondir, &head_text);
                        let branch = match git::parse_head(&head_text) {
                            git::Head::Branch(b) => Some(b),
                            _ => None,
                        };
                        let base = git::base_ref(&loc.commondir, branch.as_deref()).map(|(name, sha)| changes::Base { name, sha });
                        let repo = crate::gitrun::Repo::open(&loc.root).await.ok()?;
                        changes::turn_diff_delta(&repo, &baseline, head.as_deref(), base.as_ref(), crate::turns::MAX_DIFF_PATHS).await
                    })
                    .await
                    .ok()
                    .flatten()
                } else {
                    None
                };
                let ev = if let Some(pp) = self.pane(pane) {
                    let mut pp = pp.lock().unwrap();
                    if let Some(d) = delta {
                        if let Some((updated, plan)) = pp.turns.update_turn(turn_id, |t| {
                            t.diff_delta = Some(d);
                        }) {
                            self.turns.persist(pane, plan);
                            Some(updated.lightweight_json())
                        } else {
                            None
                        }
                    } else {
                        pp.turns
                            .query(Some(turn_id.saturating_sub(1)), 50)
                            .into_iter()
                            .find(|t| t.turn_id == turn_id)
                            .map(|t| t.lightweight_json())
                    }
                } else {
                    None
                };
                if let Some(turn_json) = ev {
                    self.broadcast("agent.turn", json!({"pane": pane, "turn": turn_json}));
                }
            }
        }
    }

    /// Resolve git location for pane `pp` if available and usable (skips reftable and cached `no_git`).
    fn turn_git_loc(&self, pp: &Pane) -> Option<crate::git::Location> {
        let cwd = pp
            .cwd
            .clone()
            .or_else(|| pp.polled_cwd.clone())
            .or_else(|| platform::process_cwd(pp.pid).map(|c| c.to_string_lossy().into_owned()));
        let loc = if cwd == pp.git_cwd {
            pp.git_loc.clone()
        } else {
            cwd.as_deref().and_then(|c| crate::git::locate(Path::new(c)))
        }?;
        if unreadable_refs(&loc) {
            return None;
        }
        let no_git = self
            .git
            .lock()
            .unwrap()
            .changes
            .get(&loc.gitdir)
            .and_then(|e| e.value.as_ref())
            .is_some_and(|s| matches!(s.reason, Some("no_git" | "git_unsupported")));
        (!no_git).then_some(loc)
    }

    /// `agent.permission`: the agent asks permission for a tool call. It waits like a report of
    /// `waiting` with that tool, and adds a request whose answer goes to `rx` (sent back to the
    /// waiting hook when a client decides, or `{"retired": true}`).
    fn agent_permission(&self, client: u64, p: &Value) -> std::result::Result<tokio::sync::oneshot::Receiver<Value>, RpcError> {
        let tool = p.get("tool").and_then(Value::as_str).map(|t| clotho_vt::printable(t, AGENT_TOOL_NAME_MAX)).filter(|t| !t.is_empty()).ok_or_else(|| err("bad_request", "missing tool"))?;
        let key = p.get("key").and_then(Value::as_str).map(|k| clotho_vt::printable(k, 64)).filter(|k| !k.is_empty()).ok_or_else(|| err("bad_request", "missing key"))?;
        let summary = p.get("tool_input").and_then(Value::as_str).map(|t| clotho_vt::printable(t, AGENT_TOOL_MAX)).filter(|t| !t.is_empty());
        let req_kind = crate::agents::parse_req_kind(p, &tool);
        let questions = crate::agents::parse_questions(p);
        let mut choices = parse_choices(p);
        if choices.is_empty() {
            if let Some(first) = questions.first() {
                choices = first
                    .options
                    .iter()
                    .map(|o| clotho_vt::printable(&o.label, crate::agents::CHOICE_MAX))
                    .filter(|s| !s.is_empty())
                    .take(crate::agents::MAX_CHOICES)
                    .collect();
            }
        }
        let id = request_id();
        let (tx, rx) = tokio::sync::oneshot::channel();
        let mut params = p.clone();
        params["state"] = json!("waiting");
        let tool_for_pending = tool.clone();
        let (r, _) = self.agent_report_with_turn(
            &params,
            Some((
                Request { id, tool, summary, req_kind, key, choices, questions },
                Pending { tx, client, tool: tool_for_pending },
            )),
        )?;
        if let Some(why) = r.get("ignored").and_then(Value::as_str) {
            // A nested agent's, or one from a turn an Interrupt already ended (its dialog is gone).
            return Err(err("ignored", if why == "interrupted" { "the turn was interrupted" } else { "nested agent" }));
        }
        Ok(rx)
    }

    /// `agent.decide`: answer a pending request. Only the one the id names, only once.
    /// Strict FIFO: if the head request is answered and another request remains queued, promote
    /// the next queued request with a fresh `attention_id` and re-trigger notification/push.
    fn agent_decide(&self, p: &Value) -> RpcResult {
        let pane = param_u64(p, "pane")?;
        let id = p.get("request").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing request"))?;
        let decision = p.get("decision").and_then(Value::as_str).filter(|d| matches!(*d, "allow" | "deny")).ok_or_else(|| err("bad_request", "decision must be allow or deny"))?;
        let message = p.get("message").and_then(Value::as_str).map(|m| clotho_vt::printable(m, 300)).filter(|m| !m.is_empty());
        let answers = parse_answers(p)?;
        let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
        let mut pp = pp.lock().unwrap();
        let stale = || err("stale", "that request was already answered or is gone");
        let pend = pp.pending.remove(id).ok_or_else(stale)?;
        // Answering drops any held remote push for this pane immediately.
        self.push.seen(pane);
        if let Some(mut a) = pp.agent.clone() {
            let was_head = a.requests.first().is_some_and(|r| r.id == id);
            let old_aid = a.attention_id;
            let was_quiet = a.quiet;
            a.requests.retain(|r| r.id != id);
            if was_head && old_aid.is_some() {
                self.broadcast("agent.resolved", json!({"pane": pane, "attention_id": old_aid}));
            }
            if was_head && !a.requests.is_empty() && a.attention && !a.muted {
                // Next FIFO request becomes head: update active tool/choices/questions, stamp a fresh
                // `attention_id`, start a rewrite for it, and re-trigger remote push/attention.
                let next = a.requests[0].clone();
                a.tool = Some(next.tool);
                a.tool_input = next.summary;
                a.choices = next.choices;
                a.questions = next.questions;
                a.tier = AlertTier::Action;
                a.attention_id = Some(self.next_attention_id.fetch_add(1, Ordering::SeqCst));
                a.rewrite = None;
                a.rewrite_pending = false;
                a.rewrite_tried = false;
                pp.rewrite_rx = None;
                let mut rewrite_rx = None;
                if !a.quiet && !a.untrusted_text() {
                    if let Some(rx) = self.summary.start(a.summary_input()) {
                        a.rewrite_pending = true;
                        a.rewrite_tried = true;
                        pp.rewrite_rx = Some((a.since, rx.clone()));
                        rewrite_rx = Some(rx);
                    }
                }
                let state = a.state.clone();
                let live = a.live();
                let alert = self.alert_of(&pp, &a);
                let hold = self.hold_for(&pp, a.tier);
                let agent_json = a.json();
                let rewrite_for_await = rewrite_rx.clone();
                pp.agent = Some(a);
                if let (Some(rx), Some(a_ref)) = (rewrite_for_await, pp.agent.as_ref()) {
                    self.await_rewrite(pane, a_ref, rx);
                }
                self.push.set_action_pane(pane, true);
                self.push.agent(pane, live);
                self.push.retrigger(pane, alert, rewrite_rx, hold);
                self.pane_event(&pp);
                self.broadcast("agent", json!({"pane": pane, "agent": agent_json, "from": state}));
            } else {
                let clear_answered = was_head && a.requests.is_empty();
                self.set_agent(&mut pp, Some(a));
                if clear_answered {
                    // Keep `a.attention == true` per guardrail until agent resumes or user acks,
                    // but remove `pane` from `action_panes` so `/v1/clear` doesn't send both
                    // `cleared: [pane]` and `ny: [pane]`.
                    self.push.set_action_pane(pane, false);
                    if !was_quiet {
                        self.push.notify_cleared(pane);
                    }
                }
            }
        }
        let mut reply = json!({"decision": decision, "message": message});
        if decision == "allow" && pend.tool == "AskUserQuestion" {
            if let Some(ans) = answers.filter(|a| !a.is_empty()) {
                reply["answers"] = Value::Object(ans);
            }
        }
        pend.tx.send(reply).map_err(|_| stale())?;
        Ok(json!({}))
    }

    /// `agent.answer {pane, question, index?, option: N | options: [N] | text | skip: true}`:
    /// answer one question of Antigravity's `ask_question` picker by its keys (`crate::picker`).
    /// The keys are sent only while that very question is provably the one on the screen, all
    /// of it checked under the pane's lock at the moment of sending, and only once per
    /// question. Without `index` it is 0.1.40's request, for a call's only, single-select
    /// question; with it (feature `agent.answer.steps`) the answer is for question `index` of
    /// the call, which the screen's heading must show:
    /// - `bad_request`: `index` is not one of the call's questions;
    /// - `not_found`: no such pane, or it has exited or is closing;
    /// - `stale`: the pane's agent is not a hooked Antigravity asking `question`, that question
    ///   was answered from here already, the agent no longer waits on its own `blocked`, or
    ///   the picker shows another question than `index`;
    /// - `not_showing`: its `blocked` is still held by the pane's limits, Antigravity is not the
    ///   terminal's foreground program, the screen does not show the picker's list for this
    ///   call (the Write-in field is open, say), or a multi-select's boxes are not all there
    ///   and empty. The options are never read from the screen;
    /// - `unsupported`: the question can't be answered that way (without `index`: several
    ///   questions, multi-select; `option` or `text` for a multi-select, `options` for a
    ///   single-select; a question past the ones listed for clients; an option that isn't
    ///   there, text that is empty or too long);
    /// - `busy`: input was written to the pane (keys or a paste from any client, an answer from
    ///   here) and its screen has not caught up with it (`Pane::input_unsettled`), with or
    ///   without `index`: nothing is read from that screen, so this comes before `not_showing`
    ///   and before the `stale` of another page. Or another answer went to the pane within
    ///   `answer_gap()`.
    fn agent_answer(&self, client: &Client, p: &Value) -> RpcResult {
        use crate::picker::{self, Answer};
        let pane = param_u64(p, "pane")?;
        let id = p.get("question").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing question"))?;
        let mut picked = Vec::new();
        let answer = answer_given(p, &mut picked)?;
        let index = answer_index(p)?;
        let way = match answer {
            Answer::Option(_) => "option",
            Answer::Options(_) => "options",
            Answer::Text(_) => "text",
            Answer::Skip => "skip",
        };
        let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
        let mut pp = pp.lock().unwrap();
        if pp.exited.is_some() || pp.closing {
            return Err(err("not_found", format!("pane {pane} is closed")));
        }
        let stale = || err("stale", "that question was already answered or is gone");
        let not_showing = || err("not_showing", "the question is not on the pane's screen");
        let unsupported = || err("unsupported", "this question can't be answered that way from here");
        let mut a = pp.agent.clone().filter(|a| a.kind == "antigravity" && a.source == "hook" && !a.pane_bound).ok_or_else(stale)?;
        let q = a.question.clone().filter(|q| q.id == id).ok_or_else(stale)?;
        if let Some(i) = index.filter(|i| !(1..=q.count).contains(i)) {
            return Err(err("bad_request", format!("the call has no question {i}")));
        }
        // Without `index` the answer is for the call's only question.
        if q.answered.contains(&index.unwrap_or(1)) {
            return Err(stale());
        }
        // Its `blocked` has not been applied yet: the picker may not be drawn.
        if pp.osc.held.is_some() {
            return Err(not_showing());
        }
        if !a.answerable(&q) {
            return Err(stale());
        }
        let front = platform::foreground(pp.pid).filter(|f| a.pid == Some(f.pgrp) && agent_kind(&f.names) == Some("antigravity"));
        if front.is_none() {
            return Err(not_showing());
        }
        // A key written a moment ago (typed in the terminal, sent by a client, or an answer's
        // own) may have turned the page and the screen not show it yet: the heading read below
        // could be the one before, and a digit sent on its word would land on the next
        // question. Nothing is read until the output has followed that input and rested.
        if pp.input_unsettled() {
            return Err(err("busy", "input was just written to this pane, and its screen has not caught up"));
        }
        let screen = pp.vt.screen_text();
        let options = match index {
            // 0.1.40's request, as 0.1.40 took it.
            None => {
                if !picker::showing(&screen) {
                    return Err(not_showing());
                }
                if !a.answer_ways(&q).contains(&way) {
                    return Err(unsupported());
                }
                q.options
            }
            Some(i) => {
                // No step: a call of several questions reported without `steps`.
                let step = a.step_of(&q, i).ok_or_else(unsupported)?;
                // The page as the screen shows it now, not as it was when it last settled.
                let (shown, boxes) = a.page_on(&q, &screen).ok_or_else(not_showing)?;
                if shown != i {
                    return Err(stale());
                }
                if !a.step_ways(&q, i, Some(boxes)).contains(&way) {
                    // A multi-select that would take `options` from empty boxes, but whose boxes
                    // are checked or not all on screen: the digits would toggle from a start
                    // nobody knows.
                    let boxes_unknown = way == "options" && a.step_ways(&q, i, Some(picker::Boxes::Clear)).contains(&way) && boxes != picker::Boxes::None;
                    return Err(if boxes_unknown { not_showing() } else { unsupported() });
                }
                step.options
            }
        };
        let keys = picker::keys(pp.vt.input_modes(), options, &answer).map_err(|why| err("unsupported", why))?;
        if pp.last_answer_at.is_some_and(|at| at.elapsed() < answer_gap()) {
            return Err(err("busy", "an answer was just sent to this pane"));
        }
        // Marked before the keys go: whatever follows, no second answer is sent for it. The
        // page is about to turn: nothing is known to show until the screen is read again.
        if let Some(q) = a.question.as_mut() {
            q.answered.insert(index.unwrap_or(1));
            q.shown = None;
        }
        pp.last_answer_at = Some(Instant::now());
        let state = a.state.clone();
        self.set_agent(&mut pp, Some(a));
        pp.question_dirty = Some(Instant::now());
        pp.question_doubt = None;
        let seen = self.input_locked(&mut pp, client, keys);
        // `set_agent` sends `agent` only for a new state: this one tells clients the question
        // is no longer theirs to answer.
        self.broadcast("agent", json!({"pane": pane, "agent": pp.agent.as_ref().map(Agent::json), "from": state}));
        drop(pp);
        if seen {
            self.persist();
        }
        Ok(json!({}))
    }

    /// A tick's look at the picker of a pane whose agent holds an Antigravity question: once
    /// the pane's output has rested for `QUESTION_SETTLE` (or has not for `QUESTION_SETTLE_MAX`:
    /// an animating screen must not starve it), read which page the screen shows and tell
    /// clients when that changed. This is how an answer typed in the terminal moves the apps
    /// on to the next question. Nothing is read for a pane with no such question, or before
    /// the agent waits on its own `blocked`; nothing of it is stored.
    ///
    /// A reading that offers less than the one clients have (no page at all, or the same
    /// question with boxes that are not all on screen) counts only when the next read, a
    /// settle later, says the same: a frame caught half-drawn would take the step away and the
    /// next read bring it back. Every other reading counts at once: the same question with its
    /// boxes read in full, and another question whatever was read of its boxes (its heading
    /// proves the page turned, so the step clients have is over either way, and the read that
    /// follows the rest of the frame brings the boxes).
    ///
    /// The page is the screen's, not the agent's history: clients get an `agent` event, and no
    /// `pane` event or history entry is made of it (`set_agent` is not used).
    fn question_settle(&self, p: &mut Pane) {
        use crate::picker::Boxes;
        let Some(since) = p.question_dirty else { return };
        // Rested: no output for a while, and the mark is that old too (an answer's keys mark it
        // as they go, and agy has not redrawn yet: the page read at once would be the old one).
        let rested = p.last_output.elapsed() >= QUESTION_SETTLE && since.elapsed() >= QUESTION_SETTLE;
        if !rested && since.elapsed() < QUESTION_SETTLE_MAX {
            return;
        }
        p.question_dirty = None;
        let doubt = p.question_doubt.take();
        // Not offered yet: `set_agent` asks for the look once it is.
        let Some((a, q)) = p.agent.as_ref().and_then(|a| a.question.as_ref().filter(|q| a.answerable(q)).map(|q| (a, q))) else { return };
        let shown = a.page_on(q, &p.vt.screen_text());
        if shown == q.shown {
            return;
        }
        let less = match (q.shown, shown) {
            (Some(_), None) => true,
            (Some((had, _)), Some((index, Boxes::Unclear))) => had == index,
            _ => false,
        };
        if less && doubt != Some(shown) {
            p.question_doubt = Some(shown);
            p.question_dirty = Some(Instant::now());
            return;
        }
        let state = a.state.clone();
        if let Some(q) = p.agent.as_mut().and_then(|a| a.question.as_mut()) {
            q.shown = shown;
        }
        self.broadcast("agent", json!({"pane": p.id, "agent": p.agent.as_ref().map(Agent::json), "from": state}));
    }

    /// A client went away: requests whose hook waited on it can't be answered any more.
    fn retire_client_requests(&self, client: u64) {
        let panes: Vec<_> = self.panes.lock().unwrap().values().cloned().collect();
        for p in panes {
            let mut p = p.lock().unwrap();
            let gone: Vec<String> = p.pending.iter().filter(|(_, v)| v.client == client).map(|(k, _)| k.clone()).collect();
            if gone.is_empty() {
                continue;
            }
            for id in &gone {
                p.pending.remove(id);
            }
            if let Some(mut a) = p.agent.clone() {
                a.requests.retain(|r| !gone.contains(&r.id));
                if a.state == "waiting" {
                    if let Some(head) = a.requests.first() {
                        a.tool = Some(head.tool.clone());
                        a.tool_input = head.summary.clone();
                        a.choices = head.choices.clone();
                        a.questions = head.questions.clone();
                    }
                }
                self.set_agent(&mut p, Some(a));
            }
        }
    }

    fn agent_report_with_turn(&self, p: &Value, request: Option<(Request, Pending)>) -> std::result::Result<(Value, Option<TurnGitWork>), RpcError> {
        let pane = param_u64(p, "pane")?;
        let raw_state = p.get("state").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing state"))?;
        let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
        let mut pp = pp.lock().unwrap();
        // A pane id can exist in several daemons; the reporter proves it runs in this one's pane.
        if let Some(pid) = p.get("pid").and_then(Value::as_u64) {
            if !platform::process_in_session(pid as u32, pp.pid) {
                return Err(err("wrong_pane", format!("process {pid} is not in pane {pane} of this daemon")));
            }
        }
        // An agent run by the pane's agent (`claude -p` from a tool, an SDK app it is testing,
        // `codex exec`) has hooks too, and they report into this pane: they are not the agent the
        // user talks to, so their turns and exits must not move its state or push.
        if let Some(pid) = p.get("pid").and_then(Value::as_u64) {
            if nested_agent(pid as u32, pp.pid) {
                return Ok((json!({"ignored": "nested"}), None));
            }
        }
        // Claude Code's `Interrupt` (Esc, or something else stopped the turn): a `done` that
        // ended the turn early. The user's own stop comes to rest (`rest`): nothing ended that
        // they need to hear of, so it raises, settles and pushes nothing, as an OSC 7501 `idle`.
        let interrupted = raw_state == "done" && p.get("interrupted").and_then(Value::as_bool) == Some(true);
        let rest = interrupted && p.get("needs_user").and_then(Value::as_bool) == Some(false);
        // A stale Interrupt: Claude Code's docs say the next prompt can be sent while the
        // Interrupt hook still runs, so its report can come after the next `UserPromptSubmit`.
        // It is about a turn that already ended, and must neither end the new one nor retire
        // its requests (so this goes before `retire`). Told by the reporter's own time (`at`)
        // against the turn's start. Not by Claude's title spinner: the title lags right after
        // Esc, and that check would drop real interrupts.
        if interrupted {
            if let Some(at) = p.get("at").and_then(Value::as_f64) {
                let newer = pp.agent.as_ref().is_some_and(|a| {
                    a.source == "hook" && matches!(a.state.as_str(), "running" | "waiting" | "starting") && a.turn_started.is_some_and(|t| t > at)
                });
                if newer {
                    log(format_args!("interrupted: pane {pane} ignored, a newer turn is running"));
                    return Ok((json!({"ignored": "stale"}), None));
                }
            }
        }
        // The turn an Interrupt ended can still send hooks after it: each hook is a process of
        // its own, so the stopped tool's PostToolUse or PostToolUseFailure (`is_interrupt` or
        // not), a permission prompt's Notification or PermissionRequest can reach the daemon
        // after the Interrupt's report. Taken as they come, the first would start the turn again
        // (a `running` after a `done`), and it would run until the stall alert. So after an
        // Interrupt only a report of new work moves the agent; the rest are dropped, and change
        // neither its state nor its turns (`from_interrupted_turn` has the rule).
        if let Some(since) = pp.agent.as_ref().filter(|a| a.source == "hook" && !a.pane_bound && a.state == "done").and_then(|a| a.interrupted_at) {
            if from_interrupted_turn(p, raw_state, since) {
                let what = p.get("tool_event").and_then(Value::as_str).unwrap_or(raw_state);
                log(format_args!("interrupted: pane {pane} ignored a late `{what}` of the stopped turn"));
                return Ok((json!({"ignored": "interrupted"}), None));
            }
        }
        // Any real hook report resets stall inactivity timer.
        pp.agent_last_activity = Instant::now();
        // The turn moved on: requests it settled (the user answered in the terminal: a
        // PostToolUse for that very call), or all of them (a new prompt, the turn's end).
        if let Some(r) = p.get("retire").and_then(Value::as_str) {
            pp.retire(|q| r == "all" || q.key == r);
        }
        if raw_state == "clear" {
            pp.turns.active = None;
            self.set_agent(&mut pp, None);
            return Ok((json!({}), None));
        }
        if !AGENT_STATES.contains(&raw_state) {
            return Err(err("bad_request", format!("unknown agent state `{raw_state}`")));
        }
        // Bounded: these go into every agent event, the history and push records.
        // A name, whatever was sent: it is also printed in the decision log.
        let kind = p.get("kind").and_then(Value::as_str).map(crate::kinds::normalise);
        // A status the user has seen (`seen`) is over: this report starts afresh.
        let seen_owner = pp.agent.as_ref().filter(|a| a.seen && a.source == "hook").map(Agent::owner);
        if pp.agent.as_ref().is_some_and(|a| a.seen) {
            self.set_agent(&mut pp, None);
        }
        let prev = pp.agent.clone().filter(|a| a.source == "hook");
        // The agent is whatever owns the terminal while it reports.
        let fg = platform::foreground(pp.pid).filter(|f| f.pgrp != pp.pid);
        let pid = fg.as_ref().map(|f| f.pgrp).or(prev.as_ref().and_then(|a| a.pid));
        // Reported by an agent (it owns the terminal, ran the reporter, or the report names a
        // known kind: its hooks), or by anything else:
        // a script, a command typed at the prompt. The latter's report belongs to the pane
        // (`pane_bound`): it has no agent process whose exit would end it. A report that
        // continues a live agent's is that agent's.
        let is_agent = |pid: u32| agent_kind(&platform::process_names(pid)).is_some();
        let by_agent = fg.as_ref().is_some_and(|f| agent_kind(&f.names).is_some())
            || p.get("pid").and_then(Value::as_u64).map(|r| r as u32).is_some_and(|r| is_agent(r) || platform::ancestors(r, pp.pid).into_iter().any(is_agent));
        let kind = kind.or(prev.as_ref().map(|a| a.kind.clone())).unwrap_or_else(|| "other".into());
        let pane_bound = !by_agent && !crate::kinds::known(&kind) && !prev.as_ref().is_some_and(|a| !a.pane_bound && a.pid.is_some_and(platform::process_alive));
        // Tool event tracking (`pre` | `post` | `fail`) for Turn timeline & repeated failure escalation.
        let tool_event = p.get("tool_event").and_then(Value::as_str);
        let text = |k: &str, max: usize| p.get(k).and_then(Value::as_str).map(|t| clotho_vt::printable(t, max));
        let asked = text("prompt", AGENT_PROMPT_MAX);
        let raw_tool_name = text("tool", AGENT_TOOL_NAME_MAX).filter(|t| !t.is_empty());
        let antigravity = kind == "antigravity" && !pane_bound;
        // The PreToolUse of Antigravity's own `ask_question`: the call whose picker its `blocked`
        // is about. The two come from different places (a hook, the pane's output) and in
        // either order.
        let own_pre = antigravity
            && raw_state == "running"
            && asked.is_none()
            && tool_event == Some("pre")
            && raw_tool_name.as_deref() == Some(crate::agents::ANTIGRAVITY_ASK);
        // Its hooks moved on: a `blocked` of its own that the rise limit still holds (from
        // `osc_hook_blocked`, or from the `osc` agent this report replaces) is older than this
        // report and must not be applied over it. Except over `ask_question`'s own PreToolUse:
        // every hook report before this one dropped what was held then, so a `blocked` held now
        // came after the last of them and belongs to this call. It stays, is applied at the
        // refill, and offers the question then (`agent.answer` says `not_showing` until it is).
        let held_for_question = own_pre && pp.osc.held.as_ref().is_some_and(|h| h.state == "waiting");
        if !pane_bound && crate::kinds::speaks_psp(&kind) && !held_for_question {
            pp.osc.held = None;
        }
        // A script's status ends with its owner (`crate::owner` has the rule): a process group,
        // never the pane's own.
        let reporter = p.get("pid").and_then(Value::as_u64).map(|r| r as u32);
        let owner = pane_bound.then(|| owner::resolve(pp.pid, reporter, prev.as_ref().filter(|a| a.pane_bound).map(Agent::owner).or(seen_owner)));
        let pid = match owner {
            Some(o) => o.group(),
            None => pid,
        };
        if pane_bound {
            pp.osc.agent_idle = 0;
        }
        let fresh = raw_state == "starting";
        let resumed = raw_state == "running" && prev.as_ref().is_none_or(|a| !matches!(a.state.as_str(), "running" | "waiting") || a.stalled);
        let new_turn = asked.is_some() || resumed || fresh;
        let consecutive_tool_failures = match tool_event {
            Some("fail") => {
                let base = if new_turn { 0 } else { prev.as_ref().map(|a| a.consecutive_tool_failures).unwrap_or(0) };
                base.saturating_add(1)
            }
            Some("post") => 0,
            _ if new_turn || matches!(raw_state, "done" | "starting") => 0,
            _ => prev.as_ref().map(|a| a.consecutive_tool_failures).unwrap_or(0),
        };
        let escalated_failure = tool_event == Some("fail") && consecutive_tool_failures >= CONSECUTIVE_TOOL_FAILURE_THRESHOLD;
        // Antigravity's `ask_question` is still open (its picker is up, or about to be) and
        // this is another tool's event: a call made in the same model turn. It says nothing
        // about the question, so `questions` and `question` stay as they are, and with them the
        // `question_pending` guard. Not by `new_turn`: a tool event is never a turn's start for
        // the question, even when it resumes a stalled agent. They end with `ask_question`'s
        // own PostToolUse, any hook report that names no tool (the next model call, a prompt,
        // Stop), agy's `working` or `idle`, or the agent.
        let asking = prev.as_ref().filter(|a| {
            antigravity
                && a.asks_in_picker()
                && p.get("prompt").and_then(Value::as_str).is_none()
                && raw_state == "running"
                && matches!(tool_event, Some("pre" | "post" | "fail"))
                && raw_tool_name.as_deref().is_some_and(|t| t != crate::agents::ANTIGRAVITY_ASK)
        });
        // The wait its own `blocked` began is kept through the hook reports that say nothing
        // about its end: `ask_question`'s own PreToolUse (the `blocked` came first: the call
        // is stored, and offered at once), and another tool's event while a question is held
        // (`asking`). The agent stays `waiting` as it was (state, text, attention and
        // `osc_blocked`), so the question stays answerable; nothing rises or is pushed again.
        // Never a stalled wait (`check_stall` made that one, not its `blocked`), and three
        // failures in a row are still an `error`. agy's `working` or `idle`, `ask_question`'s
        // own PostToolUse, and every other hook report end the wait as before.
        let keeps_wait = !escalated_failure
            && (own_pre || asking.is_some())
            && prev.as_ref().is_some_and(|a| a.kind == "antigravity" && !a.pane_bound && a.state == "waiting" && a.osc_blocked && !a.stalled);
        let state = if escalated_failure {
            "error"
        } else if keeps_wait {
            "waiting"
        } else {
            raw_state
        };

        let prompt = match asked {
            Some(q) => Some(q).filter(|q| !q.is_empty()),
            None if new_turn => None,
            None => prev.as_ref().and_then(|a| a.prompt.clone()),
        };
        let raw_tool_input = text("tool_input", AGENT_TOOL_MAX).filter(|t| !t.is_empty());
        // A tool report brings both (the input may be absent); otherwise the turn's last stays.
        // An empty tool clears it (a wait that isn't about a tool).
        let (mut tool, mut tool_input, mut choices, mut questions) = match text("tool", AGENT_TOOL_NAME_MAX) {
            Some(t) if t.is_empty() => (None, None, Vec::new(), Vec::new()),
            Some(t) => (Some(t), raw_tool_input.clone(), parse_choices(p), asking.map_or_else(|| crate::agents::parse_questions(p), |a| a.questions.clone())),
            None if new_turn => (None, None, Vec::new(), Vec::new()),
            None => (
                prev.as_ref().and_then(|a| a.tool.clone()),
                prev.as_ref().and_then(|a| a.tool_input.clone()),
                if state == "waiting" {
                    let parsed = parse_choices(p);
                    if !parsed.is_empty() { parsed } else { prev.as_ref().map(|a| a.choices.clone()).unwrap_or_default() }
                } else {
                    Vec::new()
                },
                if state == "waiting" {
                    let parsed = crate::agents::parse_questions(p);
                    if !parsed.is_empty() { parsed } else { prev.as_ref().map(|a| a.questions.clone()).unwrap_or_default() }
                } else {
                    Vec::new()
                },
            ),
        };
        // Antigravity's question: from its `ask_question` PreToolUse alone (always a new call,
        // so nothing of it is answered or shown yet, whatever the report says), kept through another tool's events while
        // it is open (`asking`) and through a `waiting` report that names no tool, like
        // `questions`. Any other report (the answer's PostToolUse, the next model call, a new
        // turn, the turn's end) leaves none. Clients are offered it while the agent waits on
        // its own `blocked` (`answerable`), and `keeps_wait` above keeps that wait through the
        // reports that keep or bring the question.
        let question = match text("tool", AGENT_TOOL_NAME_MAX) {
            Some(_) if asking.is_some() => asking.and_then(|a| a.question.clone()),
            Some(t) if !t.is_empty() => p.get("question").filter(|_| antigravity && tool_event == Some("pre") && !questions.is_empty()).and_then(PendingQuestion::parse).map(|q| PendingQuestion { answered: BTreeSet::new(), shown: None, ..q }),
            None if !new_turn && state == "waiting" && antigravity && !questions.is_empty() => prev.as_ref().and_then(|a| a.question.clone()),
            _ => None,
        };
        // Never `choices` for Antigravity: the apps answer a choice by typing its label and
        // Enter, and in its picker Enter takes the highlighted option, whichever was typed.
        if kind == "antigravity" {
            choices.clear();
        }
        let now = unix_now();
        let turn_started = if fresh { None } else if new_turn { Some(now) } else { prev.as_ref().and_then(|a| a.turn_started) };
        let turn_git_token = if new_turn {
            self.pane_git_changes(&pp).and_then(|c| c.get("token").and_then(Value::as_str).map(String::from))
        } else {
            prev.as_ref().and_then(|a| a.turn_git_token.clone())
        };
        let requests: Vec<Request> = match request {
            Some((r, pend)) => {
                pp.pending.insert(r.id.clone(), pend);
                pp.agent.as_ref().map(|a| a.requests.clone()).unwrap_or_default().into_iter().chain([r]).collect()
            }
            None => pp.agent.as_ref().map(|a| a.requests.clone()).unwrap_or_default(),
        };
        // Strict FIFO: while waiting with queued permission requests, `tool`/`tool_input`/`choices`/`questions`
        // reflect the oldest queued request (`requests.first()`).
        if state == "waiting" {
            if let Some(head) = requests.first() {
                tool = Some(head.tool.clone());
                tool_input = head.summary.clone();
                choices = head.choices.clone();
                questions = head.questions.clone();
            }
        }
        // At rest, nothing of the turn it stopped is left to show or answer (as an OSC 7501
        // `idle` leaves none).
        if rest {
            (tool, tool_input) = (None, None);
            choices.clear();
            questions.clear();
        }
        let question = question.filter(|_| !rest);
        // What `set_agent` keeps only while the state stays: a second `done` keeps its timer.
        let same = prev.as_ref().filter(|a| a.state == state);
        // The end of the reply that finished the turn (its last AGENT_TAIL_MAX chars).
        let tail = p.get("tail").and_then(Value::as_str).filter(|_| state == "done").map(|t| {
            let skip = t.chars().count().saturating_sub(AGENT_TAIL_MAX);
            clotho_vt::printable(&t.chars().skip(skip).collect::<String>(), AGENT_TAIL_MAX)
        });
        let full_reply = p.get("full_reply").and_then(Value::as_str).and_then(crate::turns::sanitize_full_reply);
        let message: Option<String> = if escalated_failure {
            let tname = raw_tool_name.as_deref().or(tool.as_deref()).unwrap_or("tool");
            let detail = text("tool_error", 200)
                .filter(|s| !s.is_empty())
                .or_else(|| raw_tool_input.clone());
            let m = match detail {
                Some(d) => format!("Repeated tool failure ({consecutive_tool_failures}x): {tname} — {d}"),
                None => format!("Repeated tool failure ({consecutive_tool_failures}x): {tname}"),
            };
            Some(clotho_vt::printable(&m, 300))
        } else {
            let raw = p.get("message").and_then(Value::as_str).filter(|m| !m.is_empty()).map(|m| m.chars().take(500).collect::<String>());
            if state == "waiting" && !requests.is_empty() && raw.as_deref().is_some_and(is_permission_boilerplate) {
                // Suppress redundant "Claude needs your permission..." Notification boilerplate
                // when a structured PermissionRequest is already active so it is never concatenated
                // onto the tool/question prompt in notifications.
                None
            } else {
                raw
            }
        };
        // A kept wait keeps its text (its `blocked`'s) unless this report has its own.
        let message = if keeps_wait { message.or_else(|| prev.as_ref().and_then(|a| a.message.clone())) } else { message };
        // A reply's end belongs to its message: a second report with another message and no
        // `tail` has none.
        let tail = tail.filter(|t| !t.is_empty()).or_else(|| same.filter(|a| a.message == message).and_then(|a| a.tail.clone()));
        // A rest has no text: it is not a turn's end to tell of.
        let (message, tail) = if rest { (None, None) } else { (message, tail) };
        let (settling, present_at_done) = same.map(|a| (a.settling, a.present_at_done)).unwrap_or_default();
        // A finished turn's label belongs to its text: kept only while the message and its end
        // are the same. With other text it is unknown again, for the rewrite at the rise or the
        // heuristic to decide (`set_agent`): "All tests pass." followed by "Should I push?" is
        // not a plain Done. Waiting and errors always need the user.
        let needs_user = same.filter(|a| state != "done" || (a.message == message && a.tail == tail)).and_then(|a| a.needs_user);
        // The reporter's own label for a finished step (`needs_user`): kept like the label
        // above, for as long as the text is the same.
        let needs_user_fixed = p.get("needs_user").and_then(Value::as_bool).filter(|_| state == "done")
            .or_else(|| same.filter(|a| state == "done" && a.message == message && a.tail == tail).and_then(|a| a.needs_user_fixed));
        let session = p
            .get("session")
            .and_then(Value::as_str)
            .filter(|s| crate::layout::safe_session(s))
            .map(String::from)
            .or_else(|| prev.as_ref().and_then(|a| a.session.clone()));
        let last_turn_id = if new_turn { None } else { prev.as_ref().and_then(|a| a.last_turn_id) };

        // Update active turn timeline before `set_agent` so tool calls and turn boundaries stay ordered.
        let mut turn_work: Option<TurnGitWork> = None;
        if !pane_bound {
            if fresh {
                pp.turns.active = None;
            } else if new_turn || (pp.turns.active.is_none() && matches!(state, "running" | "waiting")) {
                let tid = pp.turns.start_turn(session.clone(), prompt.clone(), turn_started.unwrap_or(now), state);
                if let Some(loc) = self.turn_git_loc(&pp) {
                    let (tx, rx) = tokio::sync::watch::channel(None);
                    if let Some(active) = pp.turns.active.as_mut() {
                        active.git_baseline_rx = Some(rx);
                    }
                    turn_work = Some(TurnGitWork::SnapshotBaseline { pane, turn_id: tid, loc, tx });
                }
            } else if let Some(active) = pp.turns.active.as_mut() {
                active.state = state.into();
                if active.session.is_none() {
                    active.session = session.clone();
                }
                if active.prompt.is_none() {
                    active.prompt = prompt.clone();
                }
            }
            if let Some(ev @ ("pre" | "post" | "fail")) = tool_event {
                pp.turns.record_tool(ev, raw_tool_name.as_deref(), raw_tool_input.as_deref());
            }
        }

        // The agent's own hook said a session began (`clothod report` marks it): the one
        // `starting` that may never be followed, and so comes to rest. Only for the kinds whose
        // hooks clothod installs that report it, so that nothing else's `starting` (a script's,
        // a client's) is ever taken for one.
        let session_start =
            fresh && !pane_bound && crate::kinds::hooks_report_session_start(&kind) && p.get("session_start").and_then(Value::as_bool) == Some(true);
        let a = Agent {
            kind,
            state: state.into(),
            source: "hook",
            message,
            since: 0.0,
            attention: prev.as_ref().map(|a| a.attention).unwrap_or(false),
            // Only ids that are safe to type back as a resume line (layout::safe_session) are
            // kept; anything else is as if none was sent.
            session,
            pid,
            in_pane_group: owner == Some(Owner::Pane),
            guess: false,
            muted: false,
            quiet: false,
            prompt,
            tool,
            tool_input,
            turn_started,
            requests,
            rewrite: None,
            rewrite_pending: false,
            rewrite_tried: false,
            needs_user,
            settling,
            tail,
            present_at_done,
            pane_bound,
            needs_user_fixed,
            choices,
            questions,
            question,
            turn_git_token,
            consecutive_tool_failures,
            stalled: false,
            stalled_alerted: false,
            last_turn_id,
            session_start,
            // A kept wait is still its own `blocked`'s, with text that may be the pane's output.
            osc_blocked: keeps_wait,
            message_from_output: keeps_wait && prev.as_ref().is_some_and(|a| a.message_from_output),
            // At rest (`idle` for clients): `set_agent` raises, settles, rewrites and pushes
            // nothing for it, and clears what a wait had raised.
            silent: rest,
            // The stopped turn's own late hooks are told from new work by this time.
            interrupted_at: interrupted.then(|| p.get("at").and_then(Value::as_f64).unwrap_or(now)),
            ..Agent::blank("", "", "hook")
        };
        let before = keeps_wait.then(|| pp.agent.clone());
        // Each report of a session's start gives it the whole time before it rests.
        pp.session_start_at = a.session_start.then(Instant::now);
        self.set_agent(&mut pp, Some(a));
        if interrupted {
            log(format_args!("interrupted: pane {pane} {}", if rest { "at rest" } else { "stopped, needs the user" }));
        }
        // `set_agent` sends `agent` only for a new state: a kept wait has none, and what
        // clients show of it changed (the question to answer, the tool).
        if before.is_some_and(|b| b != pp.agent) {
            self.broadcast("agent", json!({"pane": pane, "agent": pp.agent.as_ref().map(Agent::json), "from": state}));
        }

        // Finalize turn record on `done` or `error` (non-pane-bound hooked agents).
        if !pane_bound && matches!(state, "done" | "error") {
            let (tier, summary, session_now, prompt_now, turn_started_now) = pp
                .agent
                .as_ref()
                .map(|a| (a.tier, a.summary(), a.session.clone(), a.prompt.clone(), a.turn_started))
                .unwrap_or((AlertTier::Passive, None, None, None, turn_started));
            let active = pp.turns.active.take();
            let duplicate_turn_id = if active.is_none() {
                turn_started_now.and_then(|ts| {
                    pp.turns
                        .last_finalized()
                        .filter(|last| (last.started_at - ts).abs() < 1e-3 && last.state == state)
                        .map(|last| last.turn_id)
                })
            } else {
                None
            };
            if let Some(dup_id) = duplicate_turn_id {
                if let Some((updated, plan)) = pp.turns.update_turn(dup_id, |t| {
                    t.ended_at = Some(now);
                    t.tier = tier;
                    if summary.is_some() {
                        t.summary = summary.clone();
                    }
                    if full_reply.is_some() {
                        t.full_reply = full_reply.clone();
                    }
                }) {
                    if let Some(a_mut) = pp.agent.as_mut() {
                        a_mut.last_turn_id = Some(updated.turn_id);
                    }
                    self.turns.persist(pane, plan);
                    self.broadcast("agent.turn", json!({"pane": pane, "turn": updated.lightweight_json()}));
                }
            } else {
                let (turn_id, started_at, tools, baseline, baseline_rx) = match active {
                    Some(mut act) => {
                        if let Some(pt) = act.pending_tool.take() {
                            act.tools.push(crate::turns::TurnTool {
                                name: pt.name,
                                input: pt.input,
                                // A tool an interrupt stopped never ran to an end.
                                ok: state != "error" && !interrupted,
                                ms: Some(pt.started.elapsed().as_millis() as u64),
                            });
                        }
                        (act.turn_id, act.started_at, act.tools, act.git_baseline, act.git_baseline_rx)
                    }
                    None => (pp.turns.alloc_id(), turn_started_now.unwrap_or(now), Vec::new(), None, None),
                };
                let turn = crate::turns::Turn {
                    turn_id,
                    session: session_now,
                    prompt: prompt_now,
                    started_at,
                    ended_at: Some(now),
                    state: state.into(),
                    tier,
                    summary,
                    full_reply,
                    tools,
                    diff_delta: None,
                };
                let (finalized, plan) = pp.turns.push_finalized(turn);
                if let Some(a_mut) = pp.agent.as_mut() {
                    a_mut.last_turn_id = Some(finalized.turn_id);
                }
                // Always persist the finalized turn immediately so a restart/timeout never drops it.
                self.turns.persist(pane, plan);
                if baseline.is_some() || baseline_rx.is_some() {
                    if let Some(loc) = self.turn_git_loc(&pp) {
                        turn_work = Some(TurnGitWork::FinalizeDelta {
                            pane,
                            turn_id: finalized.turn_id,
                            loc,
                            baseline,
                            baseline_rx,
                        });
                    } else {
                        self.broadcast("agent.turn", json!({"pane": pane, "turn": finalized.lightweight_json()}));
                    }
                } else {
                    self.broadcast("agent.turn", json!({"pane": pane, "turn": finalized.lightweight_json()}));
                }
            }
        }
        Ok((json!({}), turn_work))
    }

    fn tick(self: &Arc<Self>, snapshot_check: bool) {
        let panes: Vec<_> = self.panes.lock().unwrap().values().cloned().collect();
        for p in panes {
            let mut p = p.lock().unwrap();
            let events = p.vt.flush_expired_sync();
            if !events.is_empty() {
                self.on_vt_events(&mut p, events);
            }
            if self.live.load(Ordering::Relaxed) {
                self.check_stall(&mut p);
                self.rest_after_start(&mut p);
                self.question_settle(&mut p);
            }
            if snapshot_check && self.live.load(Ordering::Relaxed) {
                self.detect_agent(&mut p);
                self.osc_tick(&mut p);
                // Shells that don't report their directory (OSC 7; macOS zsh by default): a
                // `cd` changes nothing else the daemon sees, so look.
                if p.cwd.is_none() && p.exited.is_none() {
                    let now = platform::process_cwd(p.pid).map(|c| c.to_string_lossy().into_owned());
                    if now.is_some() && now != p.polled_cwd {
                        let first = p.polled_cwd.is_none();
                        p.polled_cwd = now;
                        if !first {
                            self.pane_event(&p);
                        }
                    }
                }
            }
            if snapshot_check {
                let behind = p.vt_seq - p.snap_seq;
                let quiet = p.last_output.elapsed() > Duration::from_millis(500);
                if behind > 0 && ((behind >= SNAPSHOT_SOFT && quiet) || p.snap_at.elapsed() >= SNAPSHOT_MAX_AGE) {
                    self.push_snapshot(&mut p);
                }
            }
        }
        if snapshot_check && self.live.load(Ordering::Relaxed) {
            self.refresh_git();
            self.send_peeks();
        }
        if snapshot_check && (self.dirty.load(Ordering::Relaxed) || self.layout.as_ref().is_some_and(|w| w.agent_gone_due())) {
            self.persist();
        }
        if let Some(w) = &self.layout {
            w.flush(false);
        }
    }

    /// Once a second: find each pane's work tree when its cwd changed, read every work tree in
    /// use once (HEAD, the branch's ref, origin), start the PR lookups and `changes` runs that
    /// are due, and send a `pane` event for every pane whose `git` changed.
    fn refresh_git(self: &Arc<Self>) {
        use crate::git;
        // Before the cache's lock (the clients map is never taken under it).
        let watched = !self.event_clients().is_empty();
        // Panes: (id, location, shown by a client, last output).
        let mut panes: Vec<(u64, Option<git::Location>, bool, Instant)> = Vec::new();
        for p in self.panes.lock().unwrap().values().cloned().collect::<Vec<_>>() {
            let mut p = p.lock().unwrap();
            if p.exited.is_some() {
                continue;
            }
            let cwd = p.cwd.clone().or_else(|| p.polled_cwd.clone());
            if cwd != p.git_cwd {
                p.git_loc = cwd.as_deref().and_then(|c| git::locate(Path::new(c)));
                p.git_cwd = cwd;
            }
            panes.push((p.id, p.git_loc.clone(), !p.subs.is_empty(), p.last_output));
        }
        let mut views: HashMap<PathBuf, Value> = HashMap::new();
        {
            let mut cache = self.git.lock().unwrap();
            let mut seen = std::collections::HashSet::new();
            for (_, loc, _, _) in &panes {
                let Some(loc) = loc else { continue };
                if !seen.insert(loc.gitdir.clone()) {
                    continue;
                }
                let head = std::fs::read_to_string(loc.gitdir.join("HEAD")).unwrap_or_default();
                let info = git::info(loc, &head);
                cache.repos.insert(loc.gitdir.clone(), info.clone());
                let here = |l: &Option<git::Location>| l.as_ref().is_some_and(|l| l.gitdir == loc.gitdir);
                let shown = panes.iter().any(|(_, l, shown, _)| *shown && here(l));
                let (pr, reason) = match (&info.remote, &info.branch) {
                    (None, _) => (None, Some("no_remote")),
                    (_, None) => (None, Some("detached")),
                    _ if info.default_branch => (None, Some("default_branch")),
                    (Some(remote), Some(branch)) => {
                        let key = (remote.clone(), branch.clone());
                        let due = match cache.prs.get(&key) {
                            None => true,
                            Some(e) => !e.running && shown && e.at.elapsed() >= pr_refresh(),
                        };
                        if due {
                            let entry = cache.prs.entry(key.clone()).or_insert(PrEntry { result: None, at: Instant::now(), running: false });
                            entry.running = true;
                            let d = self.clone();
                            tokio::spawn(async move { d.lookup_pr(key).await });
                        }
                        match cache.prs.get(&(remote.clone(), branch.clone())).and_then(|e| e.result.clone()) {
                            None => (None, Some("pending")),
                            Some(Ok(Some(pr))) => (Some(pr.json()), None),
                            Some(Ok(None)) => (None, Some("none")),
                            Some(Err(r)) => (None, Some(r)),
                        }
                    }
                };
                // The changes summary: marked dirty by what can be seen from here, read again by
                // a task of its own (git never runs under this lock, or a pane's).
                let head_sha = git::head_sha(&loc.commondir, &head);
                let branch = match git::parse_head(&head) {
                    git::Head::Branch(b) => Some(b),
                    _ => None,
                };
                let base = git::base_ref(&loc.commondir, branch.as_deref());
                let index = std::fs::metadata(loc.gitdir.join("index")).and_then(|m| m.modified()).ok();
                let key: ChangesKey = (head, head_sha.clone(), base.clone(), index);
                let output = panes.iter().filter(|(_, l, _, _)| here(l)).map(|(_, _, _, at)| *at).max();
                let entry = cache.changes.entry(loc.gitdir.clone()).or_insert(ChangesEntry { value: None, key: None, at: None, took: Duration::ZERO, running: false, dirty: true });
                if entry.key.as_ref() != Some(&key) {
                    entry.key = Some(key);
                    entry.dirty = true;
                }
                if entry.at.is_none_or(|at| output.is_some_and(|o| o > at) || at.elapsed() >= GIT_REFRESH_MAX) {
                    entry.dirty = true;
                }
                if unreadable_refs(loc) {
                    entry.value = Some(crate::changes::Summary::none("git_unsupported"));
                } else if entry.dirty && watched && !entry.running {
                    let no_git = entry.value.as_ref().is_some_and(|v| matches!(v.reason, Some("no_git" | "git_unsupported")));
                    let wait = if no_git { GIT_RETRY } else { git_refresh() }.max(entry.took * 10);
                    if entry.at.is_none_or(|at| at.elapsed() >= wait) {
                        entry.dirty = false;
                        entry.running = true;
                        entry.at = Some(Instant::now());
                        let (d, loc) = (self.clone(), loc.clone());
                        let base = base.map(|(name, sha)| crate::changes::Base { name, sha });
                        tokio::spawn(async move { d.refresh_changes(loc, head_sha, base).await });
                    }
                }
                let (changes, changes_reason) = match &entry.value {
                    None => (None, Some("pending")),
                    Some(s) => (s.changes.clone(), s.reason),
                };
                views.insert(
                    loc.gitdir.clone(),
                    json!({
                        "repo": info.repo, "root": info.root, "remote": info.remote, "branch": info.branch, "head": info.head,
                        "worktree": info.worktree.as_ref().map(|(name, path)| json!({"name": name, "path": path})),
                        "pr": pr, "pr_reason": reason,
                        "changes": changes, "changes_reason": changes_reason,
                    }),
                );
            }
            cache.repos.retain(|k, _| seen.contains(k));
            // A run still going for a work tree no pane is in finds no entry, and stores nothing.
            cache.changes.retain(|k, _| seen.contains(k));
            // Lookups nobody has needed for an hour go (results only: a running one stays).
            cache.prs.retain(|_, e| e.running || e.at.elapsed() < Duration::from_secs(3600));
        }
        for (id, loc, _, _) in panes {
            let view = loc.and_then(|l| views.get(&l.gitdir).cloned());
            let Some(p) = self.pane(id) else { continue };
            let mut p = p.lock().unwrap();
            if p.git != view {
                p.git = view;
                self.pane_event(&p);
            }
        }
    }

    /// One `gh` lookup (at most two at once); the next refresh_git shows its result.
    async fn lookup_pr(self: Arc<Self>, key: (String, String)) {
        let result = match self.gh_slots.clone().acquire_owned().await {
            Ok(_slot) => crate::git::lookup_pr(&key.0, &key.1, GH_TIMEOUT).await,
            Err(_) => Err("gh_error"),
        };
        // No gh at all is the normal case on many machines: not worth a line every refresh.
        match &result {
            Err(r) if *r != "no_gh" => log(format_args!("git: no PR for {} {}: {r}", key.0, clotho_vt::printable(&key.1, 80))),
            _ => {}
        }
        let mut cache = self.git.lock().unwrap();
        cache.prs.insert(key, PrEntry { result: Some(result), at: Instant::now(), running: false });
    }

    /// One `changes` run for a work tree (at most two git jobs at once); the next refresh_git
    /// shows its result.
    async fn refresh_changes(self: Arc<Self>, loc: crate::git::Location, head: Option<String>, base: Option<crate::changes::Base>) {
        let slots = self.git_slots.clone();
        let root = loc.root.clone();
        // A task of its own, so that whatever happens in it the entry stops saying `running`.
        let run = tokio::spawn(async move {
            let _slot = slots.acquire_owned().await.ok()?;
            let started = Instant::now();
            let summary = match crate::gitrun::Repo::open(&root).await {
                Ok(repo) => crate::changes::summary(&repo, head.as_deref(), base.as_ref()).await,
                Err(e) => crate::changes::Summary::none(crate::changes::reason(&e)),
            };
            Some((summary, started.elapsed()))
        });
        let (summary, took) = run.await.ok().flatten().unwrap_or((crate::changes::Summary::none("error"), Duration::ZERO));
        let mut cache = self.git.lock().unwrap();
        if let Some(e) = cache.changes.get_mut(&loc.gitdir) {
            // The reason once per change, not once per run.
            if summary.reason.is_some() && e.value.as_ref().is_none_or(|v| v.reason != summary.reason) && summary.reason != Some("no_git") {
                log(format_args!("git: no changes for {}: {}", clotho_vt::printable(&loc.root.to_string_lossy(), 200), summary.reason.unwrap_or_default()));
            }
            e.value = Some(summary);
            e.took = took;
            e.running = false;
        }
    }

    /// The work tree a pane is in right now (its cwd may have changed since the last refresh).
    fn pane_git_loc(&self, p: &Value) -> std::result::Result<crate::git::Location, RpcError> {
        let pane = param_u64(p, "pane")?;
        let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
        let pp = pp.lock().unwrap();
        let cwd = pp.cwd.clone().or_else(|| pp.polled_cwd.clone()).or_else(|| platform::process_cwd(pp.pid).map(|c| c.to_string_lossy().into_owned()));
        let loc = if cwd == pp.git_cwd { pp.git_loc.clone() } else { cwd.as_deref().and_then(|c| crate::git::locate(Path::new(c))) };
        loc.ok_or_else(|| err("not_a_repo", format!("pane {pane} is not in a git repository")))
    }

    /// `git.changes`, `git.diff`, and `git.commits`: run off the read loop (the caller spawns
    /// this), behind the same two slots as the summaries, within GIT_REQUEST in all.
    async fn git_request(&self, method: &str, p: &Value) -> RpcResult {
        use crate::{changes, git};
        let loc = self.pane_git_loc(p)?;
        let text = |key: &str, required: bool| -> std::result::Result<Option<String>, RpcError> {
            match p.get(key) {
                None | Some(Value::Null) if !required => Ok(None),
                Some(Value::String(s)) => Ok(Some(s.clone())),
                _ => Err(err("bad_request", format!("{key} must be a string"))),
            }
        };
        let number = |key: &str, default: u64| -> std::result::Result<u64, RpcError> {
            match p.get(key) {
                None | Some(Value::Null) => Ok(default),
                Some(v) => v.as_u64().ok_or_else(|| err("bad_request", format!("{key} must be a non-negative integer"))),
            }
        };
        // Everything about the request is checked before git runs.
        let default_limit = if method == "git.commits" { changes::DEFAULT_COMMITS_LIMIT as u64 } else { changes::DEFAULT_LIMIT as u64 };
        let limit = number("limit", default_limit)?;
        if method == "git.commits" && limit == 0 {
            return Err(err("bad_request", "limit must be at least 1"));
        }
        let diff = match method {
            "git.diff" => Some((text("path", true)?.unwrap_or_default(), text("group", true)?.unwrap_or_default(), text("old_path", false)?, number("context", changes::DEFAULT_CONTEXT)?)),
            _ => None,
        };
        if unreadable_refs(&loc) {
            return Err(err("git_unsupported", "this repository keeps its refs in a reftable, which clothod does not read"));
        }
        let slots = self.git_slots.clone();
        let work = async {
            let _slot = slots.acquire_owned().await.map_err(|_| ("git_failed", "the daemon is stopping".to_string()))?;
            let head_text = std::fs::read_to_string(loc.gitdir.join("HEAD")).unwrap_or_default();
            let head = git::head_sha(&loc.commondir, &head_text);
            let branch = match git::parse_head(&head_text) {
                git::Head::Branch(b) => Some(b),
                _ => None,
            };
            let base = git::base_ref(&loc.commondir, branch.as_deref()).map(|(name, sha)| changes::Base { name, sha });
            let repo = crate::gitrun::Repo::open(&loc.root).await.map_err(|e| changes::error(&e))?;
            match method {
                "git.diff" => {
                    let (path, group, old_path, context) = diff.as_ref().unwrap();
                    changes::diff(&repo, head.as_deref(), base.as_ref(), group, path, old_path.as_deref(), *context).await
                }
                "git.commits" => {
                    let mut v = changes::commits(&repo, head.as_deref(), base.as_ref(), usize::try_from(limit).unwrap_or(usize::MAX)).await?;
                    let info = git::info(&loc, &head_text);
                    v["root"] = json!(info.root);
                    v["branch"] = json!(info.branch);
                    v["head"] = json!(info.head);
                    Ok(v)
                }
                _ => {
                    let mut v = changes::list(&repo, head.as_deref(), base.as_ref(), usize::try_from(limit).unwrap_or(usize::MAX)).await?;
                    let info = git::info(&loc, &head_text);
                    v["root"] = json!(info.root);
                    v["branch"] = json!(info.branch);
                    v["head"] = json!(info.head);
                    Ok(v)
                }
            }
        };
        // Past the budget the job is dropped, which kills its git (the runner's guard).
        let result = match tokio::time::timeout(GIT_REQUEST, work).await {
            Ok(r) => r,
            Err(_) => Err(("timeout", "git took too long".to_string())),
        };
        let v = result.map_err(|(code, message)| err(code, clotho_vt::printable(&message, 500)))?;
        if method == "git.changes" {
            // The list was just read: the panes' summary follows it without a run of its own.
            if let Some(e) = self.git.lock().unwrap().changes.get_mut(&loc.gitdir) {
                e.value = Some(summary_of(&v));
            }
        }
        Ok(v)
    }

    /// `worktree.list` and `worktree.remove` (feature `git.v2`): run off the read loop, strictly
    /// through hardened `gitrun.rs`.
    async fn worktree_request(&self, client: &Client, method: &str, p: &Value) -> RpcResult {
        let loc = self.pane_git_loc(p)?;
        match method {
            "worktree.list" => {
                let items = crate::worktree::list(&loc.root).await.map_err(|(code, msg)| err(code, msg))?;
                let worktrees: Vec<Value> = items
                    .into_iter()
                    .map(|w| {
                        let short_head = w.head.as_deref().map(|h| h[..h.len().min(7)].to_string());
                        json!({
                            "path": w.path.to_string_lossy(),
                            "head": short_head,
                            "branch": w.branch,
                            "detached": w.detached,
                            "bare": w.bare,
                            "locked": w.locked,
                            "prunable": w.prunable,
                            "is_main": w.is_main,
                        })
                    })
                    .collect();
                Ok(json!({"worktrees": worktrees}))
            }
            "worktree.remove" => {
                let path = p
                    .get("path")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| err("bad_request", "missing path"))?;
                let force = match p.get("force") {
                    None | Some(Value::Null) => false,
                    Some(v) => v.as_bool().ok_or_else(|| err("bad_request", "force must be true or false"))?,
                };
                let removed = crate::worktree::remove(&loc.root, Path::new(path), force).await.map_err(|(code, msg)| {
                    log(format_args!("{} could not remove worktree {}: {code}", client.label(), clotho_vt::printable(path, 200)));
                    err(code, msg)
                })?;
                let removed_path = removed.path.to_string_lossy().into_owned();
                log(format_args!(
                    "{} removed worktree {} (force={force})",
                    client.label(),
                    clotho_vt::printable(&removed_path, 300)
                ));
                Ok(json!({"removed": true, "path": removed_path, "branch": removed.branch}))
            }
            _ => Err(err("unknown_method", format!("unknown method `{method}`"))),
        }
    }

    /// `tab.create` and `workspace.create` with `worktree`: make the worktree beside the repo
    /// `cwd` is in, then the Tab or Workspace with its pane there. Run off the read loop (a
    /// checkout can take long).
    async fn create_in_worktree(&self, client: &Client, method: &str, p: &Value) -> RpcResult {
        let wt = p.get("worktree").filter(|w| w.is_object()).ok_or_else(|| err("bad_request", "worktree must be an object"))?;
        let name = wt.get("name").and_then(Value::as_str).ok_or_else(|| err("bad_request", "worktree.name must be a string"))?;
        let base = match wt.get("base") {
            None | Some(Value::Null) => None,
            Some(v) => Some(v.as_str().ok_or_else(|| err("bad_request", "worktree.base must be a string"))?),
        };
        let mut opts = SpawnOpts::from_params(p)?;
        let cwd = opts.cwd.clone().ok_or_else(|| err("bad_request", "cwd is required with worktree: it names the repository"))?;
        let ws = match method {
            "tab.create" => {
                let ws = param_u64(p, "workspace")?;
                if self.model.lock().unwrap().workspace(ws).is_none() {
                    return Err(err("not_found", format!("no workspace {ws}")));
                }
                Some(ws)
            }
            _ => None,
        };
        let made = crate::worktree::create(Path::new(&cwd), name, base).await.map_err(|(code, message)| {
            log(format_args!("{} could not create worktree {} for {method}: {code}", client.label(), clotho_vt::printable(name, 100)));
            err(code, message)
        })?;
        let path = made.path.to_string_lossy().into_owned();
        log(format_args!("{} created worktree {} (branch {}, at {}) for {method}", client.label(), clotho_vt::printable(&path, 300), made.branch, made.head));
        // Nothing made here is ever deleted: when the Tab can't be opened the worktree stays,
        // and the message says so.
        let stays = |e: RpcError| err(e.code, format!("{} (the worktree {} on the new branch {} was created and is still there)", e.message, clotho_vt::printable(&path, 300), made.branch));
        opts.cwd = Some(path.clone());
        let pane = self.spawn_pane(opts).await.map_err(stays)?;
        let mut reply = match ws {
            Some(ws) => {
                let tab = self.model.lock().unwrap().create_tab(ws, pane);
                let Some(tab) = tab else {
                    self.hang_up(&[pane]);
                    return Err(stays(err("not_found", format!("no workspace {ws}"))));
                };
                json!({"tab": tab, "pane": pane})
            }
            None => {
                let name = p.get("name").and_then(Value::as_str).map(String::from);
                let (ws, tab) = self.model.lock().unwrap().create_workspace(name, pane);
                json!({"workspace": ws, "tab": tab, "pane": pane})
            }
        };
        self.model_changed();
        reply["worktree"] = json!({"path": path, "branch": made.branch, "head": made.head});
        Ok(reply)
    }

    /// `peek.subscribe`: replaces the client's peek subscription and replies with the lines as
    /// they are now. It sends its own reply, under the subscription's lock, so that no `peek`
    /// event for the new subscription can go out before it.
    fn peek_subscribe(&self, client: &Client, req_id: Value, p: &Value) -> std::result::Result<(), RpcError> {
        let wanted = match p.get("panes") {
            None | Some(Value::Null) => None,
            Some(Value::Array(a)) if a.len() <= PEEK_PANES => Some(a.iter().map(Value::as_u64).collect::<Option<HashSet<u64>>>().ok_or_else(|| err("bad_request", "panes must be an array of pane ids"))?),
            _ => return Err(err("bad_request", format!("panes must be an array of at most {PEEK_PANES} pane ids"))),
        };
        let lines = match p.get("lines") {
            None | Some(Value::Null) => 2,
            Some(v) => v.as_u64().filter(|n| (1..=PEEK_LINES as u64).contains(n)).ok_or_else(|| err("bad_request", format!("lines must be 1..={PEEK_LINES}")))? as usize,
        };
        let mut sub = PeekSub { panes: wanted, lines, sent: HashMap::new() };
        let mut current = client.peek.lock().unwrap();
        let mut panes: Vec<(u64, Arc<Mutex<Pane>>)> = self.panes.lock().unwrap().iter().filter(|(id, _)| sub.wants(**id)).map(|(id, p)| (*id, p.clone())).collect();
        panes.sort_by_key(|(id, _)| *id);
        let mut peeks = Vec::new();
        for (id, pane) in panes {
            let all = pane.lock().unwrap().vt.peek_lines(PEEK_LINES, PEEK_CHARS);
            let last = last_lines(&all, lines).to_vec();
            peeks.push(json!({"pane": id, "lines": last}));
            sub.sent.insert(id, last);
        }
        *current = Some(sub);
        client.json(json!({"id": req_id, "result": {"peeks": peeks}}));
        Ok(())
    }

    /// Once a second: send each peek subscriber the last lines of the panes it wants, where
    /// they changed. Not part of the state: no `rev`, nothing stored.
    fn send_peeks(&self) {
        // A client's peek lock is never taken under the clients map's (`peek_subscribe` holds
        // it while it takes pane locks, and a pane's lock comes before the clients map).
        let mut subs: Vec<Arc<Client>> = self.clients.lock().unwrap().values().cloned().collect();
        subs.retain(|c| c.peek.lock().unwrap().is_some());
        if subs.is_empty() {
            return;
        }
        let panes: Vec<(u64, Arc<Mutex<Pane>>)> = self.panes.lock().unwrap().iter().map(|(id, p)| (*id, p.clone())).collect();
        let ids: HashSet<u64> = panes.iter().map(|(id, _)| *id).collect();
        for c in &subs {
            if let Some(s) = c.peek.lock().unwrap().as_mut() {
                s.sent.retain(|id, _| ids.contains(id));
            }
        }
        // Each wanted pane that got output, or was resized, since it was last read, read once
        // for everyone.
        let mut fresh: Vec<(u64, Vec<String>)> = Vec::new();
        for (id, p) in &panes {
            if !subs.iter().any(|c| c.peek.lock().unwrap().as_ref().is_some_and(|s| s.wants(*id))) {
                continue;
            }
            let mut p = p.lock().unwrap();
            if p.vt_seq != p.peek_seq || p.peek_resized {
                p.peek_seq = p.vt_seq;
                p.peek_resized = false;
                fresh.push((*id, p.vt.peek_lines(PEEK_LINES, PEEK_CHARS)));
            }
        }
        for c in &subs {
            let mut sub = c.peek.lock().unwrap();
            let Some(s) = sub.as_mut() else { continue };
            for (id, lines) in &fresh {
                let lines = last_lines(lines, s.lines);
                if s.wants(*id) && s.sent.get(id).map_or(&[][..], Vec::as_slice) != lines {
                    s.sent.insert(*id, lines.to_vec());
                    c.event("peek", json!({"pane": id, "lines": lines}));
                }
            }
        }
    }

    // ---- clients -----------------------------------------------------------------------

    async fn serve_client(self: Arc<Self>, stream: UnixStream) {
        let id = self.next_client.fetch_add(1, Ordering::Relaxed);
        let peer_pid = stream.peer_cred().ok().and_then(|c| c.pid()).and_then(|p| u32::try_from(p).ok());
        let (mut rd, mut wr) = stream.into_split();
        let (tx, mut rx) = mpsc::unbounded_channel::<Msg>();
        let (file_tx, mut file_rx) = mpsc::unbounded_channel::<Vec<u8>>();
        let client = Arc::new(Client {
            id,
            tx,
            file_tx,
            queued: AtomicUsize::new(0),
            full: AtomicBool::new(false),
            control_queued: AtomicUsize::new(0),
            events: AtomicBool::new(false),
            real: AtomicBool::new(false),
            fs: Default::default(),
            dropped: AtomicBool::new(false),
            kill: tokio::sync::Notify::new(),
            control_max: control_max(),
            name: Mutex::new(String::new()),
            mac: AtomicBool::new(false),
            peer_pid,
            colors: Mutex::new(None),
            peek: Mutex::new(None),
            presence: Mutex::new(None),
            snapshot_zstd: AtomicBool::new(false),
            sync_delta: AtomicBool::new(false),
        });
        self.clients.lock().unwrap().insert(id, client.clone());

        let writer = {
            let client = client.clone();
            tokio::spawn(async move {
                loop {
                    // Biased: replies, events and pane output always go before file data.
                    let (buf, out) = tokio::select! {
                        biased;
                        msg = rx.recv() => match msg {
                            Some(Msg::Control(b)) => (b, Some(&client.control_queued)),
                            Some(Msg::Output(b)) => (b, Some(&client.queued)),
                            None => break,
                        },
                        Some(b) = file_rx.recv() => (b, None),
                    };
                    if wr.write_all(&buf).await.is_err() {
                        break;
                    }
                    if let Some(counter) = out {
                        let left = counter.fetch_sub(buf.len(), Ordering::Relaxed) - buf.len();
                        if std::ptr::eq(counter, &client.queued) && left <= CLIENT_LOW {
                            client.full.store(false, Ordering::Relaxed);
                        }
                    }
                }
            })
        };

        let mut hello = false;
        loop {
            let read = tokio::select! {
                r = read_frame(&mut rd) => r,
                _ = client.kill.notified() => break,
            };
            let frame = match read {
                Ok(Some(f)) => f,
                Ok(None) => break,
                Err(e) => {
                    eprintln!("clothod: client {id}: {e}");
                    break;
                }
            };
            match frame {
                Frame::Json(v) => {
                    let req_id = v.get("id").cloned().unwrap_or(Value::Null);
                    let method = v.get("method").and_then(Value::as_str).unwrap_or("").to_string();
                    let params = v.get("params").cloned().unwrap_or(json!({}));
                    // Credit for a read stream; without an id it is fire and forget.
                    if method == "fs.ack" && req_id.is_null() && hello {
                        crate::fs::ack(&client, &params);
                        continue;
                    }
                    let result = if !hello && method != "hello" {
                        Err(err("handshake_required", "send hello first"))
                    } else if method == "agent.permission" {
                        // Answered when a client decides (or the request is retired): the read
                        // loop goes on meanwhile, so the hook going away is noticed.
                        match self.agent_permission(id, &params) {
                            Ok(rx) => {
                                let c = client.clone();
                                let req_id = req_id.clone();
                                tokio::spawn(async move {
                                    let v = rx.await.unwrap_or(json!({"retired": true}));
                                    c.json(json!({"id": req_id, "result": v}));
                                });
                                continue;
                            }
                            Err(e) => Err(e),
                        }
                    } else if matches!(method.as_str(), "git.changes" | "git.diff" | "git.commits" | "worktree.list" | "worktree.remove")
                        || (matches!(method.as_str(), "tab.create" | "workspace.create") && params.get("worktree").is_some_and(|w| !w.is_null()))
                    {
                        // These run git, which can take seconds (a worktree's checkout, longer):
                        // answered by id when done, while the read loop goes on.
                        let (d, c, req_id) = (self.clone(), client.clone(), req_id.clone());
                        tokio::spawn(async move {
                            let result = match method.as_str() {
                                "git.changes" | "git.diff" | "git.commits" => d.git_request(&method, &params).await,
                                "worktree.list" | "worktree.remove" => d.worktree_request(&c, &method, &params).await,
                                _ => d.create_in_worktree(&c, &method, &params).await,
                            };
                            c.json(match result {
                                Ok(v) => json!({"id": req_id, "result": v}),
                                Err(e) => json!({"id": req_id, "error": {"code": e.code, "message": e.message}}),
                            });
                        });
                        continue;
                    } else if method == "peek.subscribe" {
                        // Sends its own reply, ordered before the subscription's first event.
                        match self.peek_subscribe(&client, req_id.clone(), &params) {
                            Ok(()) => continue,
                            Err(e) => Err(e),
                        }
                    } else if method == "pane.subscribe" {
                        // Sends its own reply, ordered before the pane's frames.
                        match self.subscribe(&client, req_id.clone(), &params) {
                            Ok(()) => continue,
                            Err(e) => Err(e),
                        }
                    } else {
                        let r = self.request(&client, &method, &params).await;
                        if method == "hello" && r.is_ok() {
                            hello = true;
                            let name = params.get("client").and_then(Value::as_str).unwrap_or("");
                            *client.name.lock().unwrap() = clotho_vt::printable(name, 64);
                            client.mac.store(name.starts_with("clotho-mac"), Ordering::Relaxed);
                            if !name.starts_with("clothod-") {
                                client.real.store(true, Ordering::SeqCst);
                                self.had_real_client.store(true, Ordering::SeqCst);
                            }
                        }
                        r
                    };
                    let started = match (&result, method.as_str()) {
                        (Ok(v), "fs.read") => Some(v.clone()),
                        _ => None,
                    };
                    let reply = match result {
                        Ok(v) => json!({"id": req_id, "result": v}),
                        Err(e) => json!({"id": req_id, "error": {"code": e.code, "message": e.message}}),
                    };
                    client.json(reply);
                    // A read's data may only follow its reply.
                    if let Some(v) = started {
                        crate::fs::replied(&client, &v);
                    }
                    if method == "daemon.stop" || method == "daemon.shutdown" {
                        // Let the reply go out first.
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        self.stop.notify_one();
                    }
                }
                Frame::Input { pane, data } if hello => self.input(&client, pane, data),
                Frame::FileData { stream, offset, flags, data } if hello => crate::fs::data(&client, stream, offset, flags, data),
                _ => {}
            }
        }

        // Transfers end with the connection (part files of resumable writes are kept).
        crate::fs::close_all(&client);
        self.push.set_foreground_device(id, None);
        let none_left = {
            let mut clients = self.clients.lock().unwrap();
            clients.remove(&id);
            !clients.values().any(|c| c.real.load(Ordering::SeqCst))
        };
        // Only real clients count: `start` probes readiness with a bare connect, and `upgrade`
        // talks to a fresh serve before the apps have reconnected to it.
        if none_left && self.had_real_client.load(Ordering::SeqCst) && platform::ephemeral() == Some(platform::Ephemeral::Exit) {
            eprintln!("clothod: last client of an ephemeral (exit) instance left; shutting down");
            self.shutdown_all.store(true, Ordering::SeqCst);
            self.stop.notify_one();
        }
        let panes: Vec<_> = self.panes.lock().unwrap().values().cloned().collect();
        for p in panes {
            let mut p = p.lock().unwrap();
            p.subs.remove(&id);
            // Its colors go with it: the pane falls back to another client's, or the defaults.
            if p.colors_client == Some(id) {
                p.colors_client = None;
            }
            self.refresh_palette(&mut p);
        }
        self.retire_client_requests(id);
        drop(client);
        writer.abort();
    }

    async fn request(&self, client: &Arc<Client>, method: &str, p: &Value) -> RpcResult {
        match method {
            "hello" => {
                let proto = p.get("protocol").and_then(Value::as_u64).unwrap_or(0) as u32;
                if !(PROTOCOL_MIN..=PROTOCOL).contains(&proto) {
                    return Err(err(
                        "protocol_mismatch",
                        format!("client protocol {proto}; this daemon supports {PROTOCOL_MIN}..={PROTOCOL}"),
                    ));
                }
                if let Some(c) = p.get("colors") {
                    self.set_client_colors(client, Some(c))?;
                }
                if let Some(fv) = p.get("features").filter(|v| !v.is_null()) {
                    let arr = fv.as_array().ok_or_else(|| err("bad_request", "features must be an array of strings"))?;
                    let mut snap_zstd = false;
                    let mut sync_delta = false;
                    for item in arr {
                        let s = item.as_str().ok_or_else(|| err("bad_request", "features must be an array of strings"))?;
                        match s {
                            "snapshot.zstd" => snap_zstd = true,
                            "sync.delta" => sync_delta = true,
                            _ => {}
                        }
                    }
                    client.snapshot_zstd.store(snap_zstd, Ordering::Relaxed);
                    client.sync_delta.store(sync_delta, Ordering::Relaxed);
                }
                Ok(json!({
                    "protocol": proto,
                    "protocol_min": PROTOCOL_MIN,
                    "protocol_max": PROTOCOL,
                    // What this build supports, since builds share a version number. Clients
                    // check these instead of probing.
                    "features": ["pane.keys", "agents", "agent.report.pid", "ping", "split.set_ratio", "fs", "push", "pane.clipboard", "settings", "service", "agent.mute", "pane.search", "agent.history", "agent.decide", "push.activity", "client.colors", "restore", "move", "git", "pane.move", "pane.focus", "summary", "alerts", "git.changes", "worktree", "peek", "agent.osc", "pane.progress", "agent.kinds", "git.changes.token", "presence", "alerts.v2", "agent.rich", "hooks", "agent.turns", "pane.commands", "git.v2", "search.all", "snapshot.zstd", "sync.delta", "daemon.health", "agent.questions", "pane.paste", "agent.answer", "agent.answer.steps"],
                    "daemon": "clothod",
                    "version": env!("CARGO_PKG_VERSION"),
                    "instance": self.instance,
                    "pid": std::process::id(),
                    "machine": {"hostname": platform::hostname(), "os": platform::OS_NAME, "arch": std::env::consts::ARCH,
                        "home": std::env::var("HOME").unwrap_or_default()},
                    "exe": std::env::current_exe().ok().map(|p| p.to_string_lossy().into_owned()),
                    "holder": self.holder_info,
                    "holder_outdated": self.holder_info["outdated"],
                    // macOS: serve's launchd namespace; `holder.namespace` is the shells'.
                    "namespace": platform::launchd_namespace(),
                    "build": self.build,
                }))
            }
            "ping" => Ok(json!({})),
            "client.colors" => {
                let colors = p.get("colors").ok_or_else(|| err("bad_request", "missing colors (null clears them)"))?;
                self.set_client_colors(client, Some(colors))?;
                Ok(json!({}))
            }
            "client.active" => {
                // Backwards-compat alias to `focused` for a Mac app (not in any pane of this machine).
                if client.mac.load(Ordering::Relaxed) {
                    let now = Instant::now();
                    *self.desktop_seen.lock().unwrap() = Some((now, client.id));
                    let mut pres = client.presence.lock().unwrap();
                    if let Some(cp) = pres.as_mut() {
                        cp.state = PresenceState::Focused;
                        cp.focused_panes.clear();
                        cp.updated_at = now;
                    }
                }
                Ok(json!({}))
            }
            "client.presence" => self.client_presence(client, p),
            "notify.set" => self.notify_set(p),
            "debug.stats" => {
                let mut v = self.stats();
                if p.get("maps").and_then(Value::as_bool).unwrap_or(false) {
                    v["maps"] = big_mappings();
                }
                Ok(v)
            }
            "daemon.health" => Ok(self.health_json()),
            m if m.starts_with("fs.") => crate::fs::request(&self.fs_ctx(), client, m, p).await.map_err(|e| err(e.code, e.message)),
            m if m.starts_with("push.") => self.push.request(m, p).await.map_err(|e| err(e.code, e.message)),
            "agent.report" => self.agent_report_fast(p),
            "agent.decide" => {
                let r = self.agent_decide(p);
                let what = format!("pane {} request {} {}", p["pane"], p["request"], p["decision"]);
                match &r {
                    Ok(_) => log(format_args!("{} answered {what}", client.label())),
                    Err(e) => log(format_args!("{} could not answer {what}: {}", client.label(), e.code)),
                }
                r
            }
            "agent.answer" => {
                let r = self.agent_answer(client, p);
                // The answer as `agent_answer` read it (a null field is one not given). Never
                // the text: its length.
                let mut picked = Vec::new();
                let how = match answer_given(p, &mut picked) {
                    Ok(crate::picker::Answer::Option(n)) => format!("option {n}"),
                    Ok(crate::picker::Answer::Options(o)) => format!("options ({})", o.len()),
                    Ok(crate::picker::Answer::Text(t)) => format!("text ({} chars)", t.chars().count()),
                    Ok(crate::picker::Answer::Skip) => "skip".into(),
                    Err(_) => "?".into(),
                };
                let id = p.get("question").and_then(Value::as_str).filter(|i| question_id(i)).unwrap_or("?");
                // Which of the call's questions, when the request named one.
                let index = p.get("index").and_then(Value::as_u64).map(|n| format!(" index {n}")).unwrap_or_default();
                let what = format!("pane {} question {id}{index} {how}", p["pane"].as_u64().map_or("?".into(), |n| n.to_string()));
                match &r {
                    Ok(_) => log(format_args!("{} answered {what}", client.label())),
                    Err(e) => log(format_args!("{} could not answer {what}: {}", client.label(), e.code)),
                }
                r
            }
            "agent.ack" => {
                let pane = param_u64(p, "pane")?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let mut pp = pp.lock().unwrap();
                if let Some(mut a) = pp.agent.clone() {
                    a.attention = false;
                    a.stalled = false;
                    a.consecutive_tool_failures = 0;
                    // Seen while it settled: nothing rises later, and the log says why.
                    if a.settling {
                        self.push.dropped(pane, &a.kind, &a.state, a.needs_user, "acknowledged");
                    }
                    a.settling = false;
                    // An agent that belongs to the pane has nothing left to show once seen
                    // (no session to go back to): it goes, unless the program that reported it
                    // is known and still runs. Then it stays listed (`seen`) and ends with that
                    // program. A muted one stays, with its mute.
                    let seen = a.pane_bound && !a.muted && matches!(a.state.as_str(), "waiting" | "done" | "error");
                    let stays = seen && owner::known_alive(pp.pid, a.owner());
                    if stays {
                        a.seen = true;
                        pp.osc.agent_idle = 0;
                    }
                    self.set_agent(&mut pp, Some(a));
                    if seen && !stays {
                        self.set_agent(&mut pp, None);
                    }
                    drop(pp);
                    // Persist immediately (like `agent.mute`) so a restart/crash right after
                    // `agent.ack` never resurrects an already-acknowledged alert.
                    self.persist();
                }
                Ok(json!({}))
            }
            "agent.mute" => {
                let pane = param_u64(p, "pane")?;
                let on = p.get("muted").and_then(Value::as_bool).ok_or_else(|| err("bad_request", "muted must be true or false"))?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let mut pp = pp.lock().unwrap();
                if pp.agent.is_none() {
                    return Err(err("not_found", format!("no agent in pane {pane}")));
                }
                self.mute(&mut pp, on);
                let agent = pp.agent.as_ref().map(Agent::json);
                drop(pp);
                // Stored with the pane at once (persist locks every pane, so not while holding
                // this one), so a restart, an upgrade or a crash keeps it.
                self.persist();
                Ok(json!({"agent": agent}))
            }
            "peek.unsubscribe" => {
                *client.peek.lock().unwrap() = None;
                Ok(json!({}))
            }
            "state.get" => Ok(self.state_json()),
            "events.subscribe" => {
                client.events.store(true, Ordering::SeqCst);
                // The reply goes out after this returns; queue the state event behind it.
                let state = self.state_json();
                let c = client.clone();
                tokio::spawn(async move { c.json(json!({"event": "state", "data": state})) });
                Ok(json!({}))
            }
            "events.unsubscribe" => {
                client.events.store(false, Ordering::SeqCst);
                Ok(json!({}))
            }
            "workspace.create" => {
                let opts = SpawnOpts::from_params(p)?;
                let pane = self.spawn_pane(opts).await?;
                let name = p.get("name").and_then(Value::as_str).map(String::from);
                let (ws, tab) = self.model.lock().unwrap().create_workspace(name, pane);
                self.model_changed();
                Ok(json!({"workspace": ws, "tab": tab, "pane": pane}))
            }
            "workspace.move" => {
                let ws = param_u64(p, "workspace")?;
                let index = param_index(p)?;
                let r = self.model.lock().unwrap().move_workspace(ws, index);
                let (index, changed) = r.ok_or_else(|| err("not_found", format!("no workspace {ws}")))?;
                if changed {
                    self.model_changed();
                }
                Ok(json!({"index": index}))
            }
            "tab.move" => {
                let tab = param_u64(p, "tab")?;
                let dest = match p.get("workspace") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(v.as_u64().ok_or_else(|| err("bad_request", "workspace must be an id"))?),
                };
                let index = param_index(p)?;
                let focus = match p.get("focus") {
                    None | Some(Value::Null) => false,
                    Some(v) => v.as_bool().ok_or_else(|| err("bad_request", "focus must be a boolean"))?,
                };
                let r = self.model.lock().unwrap().move_tab(tab, dest, index, focus);
                let (ws, index, changed) = r.ok_or_else(|| match dest {
                    Some(w) => err("not_found", format!("no tab {tab} or workspace {w}")),
                    None => err("not_found", format!("no tab {tab}")),
                })?;
                if changed {
                    self.model_changed();
                }
                Ok(json!({"workspace": ws, "index": index}))
            }
            "pane.move" | "tab.join" => {
                let to = param_u64(p, "to_pane")?;
                let dir = match p.get("direction") {
                    None | Some(Value::Null) => Direction::Right,
                    Some(v) => v
                        .as_str()
                        .and_then(Direction::parse)
                        .ok_or_else(|| err("bad_request", "direction must be right, down, left or up"))?,
                };
                let ratio = match p.get("ratio") {
                    None | Some(Value::Null) => 0.5,
                    Some(v) => v.as_f64().ok_or_else(|| err("bad_request", "ratio must be a number"))?,
                };
                let focus = match p.get("focus") {
                    None | Some(Value::Null) => true,
                    Some(v) => v.as_bool().ok_or_else(|| err("bad_request", "focus must be a boolean"))?,
                };
                let (what, id) = if method == "pane.move" { ("pane", param_u64(p, "pane")?) } else { ("tab", param_u64(p, "tab")?) };
                let r = {
                    let mut m = self.model.lock().unwrap();
                    if what == "pane" {
                        m.move_pane(id, to, dir, ratio, focus)
                    } else {
                        m.join_tab(id, to, dir, ratio, focus)
                    }
                };
                let (ws, tab, split) = r.map_err(|e| match e {
                    crate::model::MoveError::NotFound => err("not_found", format!("no {what} {id} or pane {to}")),
                    crate::model::MoveError::Same => err("bad_request", format!("pane {to} is in the {what} being moved")),
                })?;
                log(format_args!("{} moved {what} {id} beside pane {to}", client.label()));
                self.model_changed();
                Ok(json!({"workspace": ws, "tab": tab, "split": split}))
            }
            "workspace.rename" => {
                let ws = param_u64(p, "workspace")?;
                let name = p.get("name").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing name"))?;
                if !self.model.lock().unwrap().rename_workspace(ws, name.into()) {
                    return Err(err("not_found", format!("no workspace {ws}")));
                }
                self.model_changed();
                Ok(json!({}))
            }
            "workspace.close" => {
                let ws = param_u64(p, "workspace")?;
                let panes = self.model.lock().unwrap().close_workspace(ws).ok_or_else(|| err("not_found", format!("no workspace {ws}")))?;
                log(format_args!("{} closed workspace {ws} (panes {panes:?})", client.label()));
                self.hang_up(&panes);
                self.model_changed();
                Ok(json!({}))
            }
            "tab.create" => {
                let ws = param_u64(p, "workspace")?;
                if self.model.lock().unwrap().workspace(ws).is_none() {
                    return Err(err("not_found", format!("no workspace {ws}")));
                }
                let pane = self.spawn_pane(SpawnOpts::from_params(p)?).await?;
                let tab = self.model.lock().unwrap().create_tab(ws, pane);
                let Some(tab) = tab else {
                    self.hang_up(&[pane]);
                    return Err(err("not_found", format!("no workspace {ws}")));
                };
                self.model_changed();
                Ok(json!({"tab": tab, "pane": pane}))
            }
            "tab.rename" => {
                let tab = param_u64(p, "tab")?;
                let title = p.get("title").and_then(Value::as_str).map(String::from);
                if !self.model.lock().unwrap().rename_tab(tab, title) {
                    return Err(err("not_found", format!("no tab {tab}")));
                }
                self.model_changed();
                Ok(json!({}))
            }
            "tab.close" => {
                let tab = param_u64(p, "tab")?;
                let panes = self.model.lock().unwrap().close_tab(tab).ok_or_else(|| err("not_found", format!("no tab {tab}")))?;
                log(format_args!("{} closed tab {tab} (panes {panes:?})", client.label()));
                self.hang_up(&panes);
                self.model_changed();
                Ok(json!({}))
            }
            "pane.split" => {
                let pane = param_u64(p, "pane")?;
                let dir = p.get("direction").and_then(Value::as_str).and_then(Direction::parse).unwrap_or(Direction::Right);
                let ratio = p.get("ratio").and_then(Value::as_f64).unwrap_or(0.5);
                if !self.model.lock().unwrap().contains_pane(pane) {
                    return Err(err("not_found", format!("no pane {pane}")));
                }
                let mut opts = SpawnOpts::from_params(p)?;
                if let Some(src) = self.pane(pane) {
                    let src = src.lock().unwrap();
                    // New panes start at the source pane's size until a client sets a viewport.
                    if p.get("cols").is_none() {
                        opts.cols = src.cols;
                        opts.rows = src.rows;
                    }
                    if opts.cwd.is_none() {
                        opts.cwd = src.json()["cwd"].as_str().map(String::from);
                    }
                }
                let new = self.spawn_pane(opts).await?;
                let split = self.model.lock().unwrap().split(pane, new, dir, ratio);
                let Some(split) = split else {
                    self.hang_up(&[new]);
                    return Err(err("not_found", format!("no pane {pane}")));
                };
                self.model_changed();
                Ok(json!({"pane": new, "split": split}))
            }
            "pane.close" => {
                let pane = param_u64(p, "pane")?;
                if !self.model.lock().unwrap().remove_pane(pane) {
                    return Err(err("not_found", format!("no pane {pane}")));
                }
                log(format_args!("{} closed pane {pane}", client.label()));
                self.hang_up(&[pane]);
                self.model_changed();
                Ok(json!({}))
            }
            "split.set_ratio" => {
                let split = param_u64(p, "split")?;
                let ratio = p.get("ratio").and_then(Value::as_f64).ok_or_else(|| err("bad_request", "missing ratio"))?;
                {
                    let mut m = self.model.lock().unwrap();
                    let Some((ws, tab, layout)) = m.set_ratio_located(split, ratio) else {
                        return Err(err("not_found", format!("no split {split}")));
                    };
                    self.enqueue_layout_changed_locked(&m, ws, tab, &layout);
                }
                self.persist();
                Ok(json!({}))
            }
            "focus" => {
                let client_only = match p.get("client_only") {
                    None | Some(Value::Null) => false,
                    Some(v) => v.as_bool().ok_or_else(|| err("bad_request", "client_only must be a boolean"))?,
                };
                if client_only {
                    let resolved = {
                        let m = self.model.lock().unwrap();
                        if let Some(pane) = p.get("pane").and_then(Value::as_u64) {
                            m.resolve_focus_pane(pane)
                        } else if let Some(tab) = p.get("tab").and_then(Value::as_u64) {
                            m.resolve_focus_tab(tab)
                        } else if let Some(ws) = p.get("workspace").and_then(Value::as_u64) {
                            m.resolve_focus_workspace(ws)
                        } else {
                            return Err(err("bad_request", "focus needs pane, tab or workspace"));
                        }
                    };
                    let Some(focus) = resolved else {
                        return Err(err("not_found", "no such pane, tab or workspace"));
                    };
                    let newly_focused = {
                        let mut cur = client.presence.lock().unwrap();
                        let prev_focused = cur
                            .as_ref()
                            .filter(|cp| cp.state == PresenceState::Focused)
                            .map(|cp| cp.focused_panes.clone())
                            .unwrap_or_default();
                        let state = cur.as_ref().map(|cp| cp.state).unwrap_or(PresenceState::Focused);
                        let next_panes: Vec<u64> = focus.pane.into_iter().collect();
                        *cur = Some(ClientPresence {
                            state,
                            focused_panes: next_panes.clone(),
                            updated_at: Instant::now(),
                        });
                        if state == PresenceState::Focused {
                            focus.pane.filter(|pane| !prev_focused.contains(pane))
                        } else {
                            None
                        }
                    };
                    if let Some(pane) = newly_focused {
                        self.push.seen(pane);
                    }
                    return Ok(json!({
                        "workspace": focus.workspace,
                        "tab": focus.tab,
                        "pane": focus.pane,
                    }));
                }
                {
                    let mut m = self.model.lock().unwrap();
                    let ok = if let Some(pane) = p.get("pane").and_then(Value::as_u64) {
                        m.focus_pane(pane)
                    } else if let Some(tab) = p.get("tab").and_then(Value::as_u64) {
                        m.focus_tab(tab)
                    } else if let Some(ws) = p.get("workspace").and_then(Value::as_u64) {
                        m.focus_workspace(ws)
                    } else {
                        return Err(err("bad_request", "focus needs pane, tab or workspace"));
                    };
                    if !ok {
                        return Err(err("not_found", "no such pane, tab or workspace"));
                    }
                    self.enqueue_focus_changed_locked(&m);
                }
                self.persist();
                Ok(json!({}))
            }
            "pane.unsubscribe" => {
                let pane = param_u64(p, "pane")?;
                if let Some(pp) = self.pane(pane) {
                    pp.lock().unwrap().subs.remove(&client.id);
                }
                Ok(json!({}))
            }
            "pane.viewport" => {
                let pane = param_u64(p, "pane")?;
                let size = param_size(p)?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let mut pp = pp.lock().unwrap();
                if let Some(s) = pp.subs.get_mut(&client.id) {
                    s.viewport = Some(size);
                }
                self.apply_viewport_policy(&mut pp, client.id);
                Ok(json!({}))
            }
            "pane.focus" => {
                let pane = param_u64(p, "pane")?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let mut pp = pp.lock().unwrap();
                if !pp.subs.contains_key(&client.id) {
                    return Err(err("bad_request", format!("not subscribed to pane {pane}")));
                }
                self.focus_size(&mut pp, client.id);
                self.use_colors_of(&mut pp, client.id);
                // The user looks at it: a push held for this pane is dropped.
                self.push.seen(pane);
                Ok(json!({"cols": pp.cols, "rows": pp.rows}))
            }
            "pane.resize" => {
                let pane = param_u64(p, "pane")?;
                let (cols, rows) = param_size(p)?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                self.resize(&mut pp.lock().unwrap(), cols, rows);
                Ok(json!({}))
            }
            "pane.dismiss_restored" => {
                let pane = param_u64(p, "pane")?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let mut pp = pp.lock().unwrap();
                if pp.restored.take().is_some() {
                    self.pane_event(&pp);
                    drop(pp);
                    self.persist();
                }
                Ok(json!({}))
            }
            "pane.input" => {
                let pane = param_u64(p, "pane")?;
                let data = p.get("data").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing data"))?;
                if self.pane(pane).is_none() {
                    return Err(err("not_found", format!("no pane {pane}")));
                }
                self.input(client, pane, data.as_bytes().to_vec());
                Ok(json!({}))
            }
            "pane.keys" => {
                // Named keys encoded for the pane's current modes; text pasted (bracketed when
                // the application asked for it). Counts as input, like typing.
                let pane = param_u64(p, "pane")?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let text = p.get("text").and_then(Value::as_str);
                let modes = {
                    let pp = pp.lock().unwrap();
                    // Antigravity's question picker is up, about to be, or not yet known to be
                    // gone: text typed with Enter would pick whatever option is highlighted.
                    // `agent.answer` answers it; keys alone pass.
                    if pp.agent.as_ref().is_some_and(Agent::asks_in_picker) && text.is_some_and(|t| !t.is_empty()) {
                        return Err(err("question_pending", "the agent is asking a question: answer it with agent.answer"));
                    }
                    pp.vt.input_modes()
                };
                let mut bytes = Vec::new();
                if let Some(text) = text {
                    bytes.extend(clotho_vt::encode_text(modes, text, true));
                }
                for k in p.get("keys").and_then(Value::as_array).into_iter().flatten() {
                    let k = k.as_str().ok_or_else(|| err("bad_request", "keys must be strings"))?;
                    bytes.extend(clotho_vt::encode_key(modes, k).map_err(|e| err("bad_request", e))?);
                }
                if !bytes.is_empty() {
                    self.input(client, pane, bytes);
                }
                Ok(json!({}))
            }
            "pane.paste" => {
                let pane = param_u64(p, "pane")?;
                let text = p.get("text").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing text"))?;
                if text.len() > crate::paste::PASTE_TEXT_MAX {
                    return Err(err("bad_request", format!("text exceeds {} bytes", crate::paste::PASTE_TEXT_MAX)));
                }
                let bracketed_opt = match p.get("bracketed") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(v.as_bool().ok_or_else(|| err("bad_request", "bracketed must be a boolean"))?),
                };
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let bracketed = bracketed_opt.unwrap_or_else(|| pp.lock().unwrap().vt.input_modes().bracketed_paste);
                let payload = crate::paste::encode_paste(text, bracketed);
                let bytes = payload.len();
                self.enqueue_paste(client, pane, payload)?;
                Ok(json!({"bytes": bytes, "bracketed": bracketed}))
            }
            "pane.paste_file" => {
                let pane = param_u64(p, "pane")?;
                let name = p.get("name").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing name"))?;
                let data_base64 = p.get("data_base64").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing data_base64"))?;
                let paste_path = match p.get("paste_path") {
                    None | Some(Value::Null) => true,
                    Some(v) => v.as_bool().ok_or_else(|| err("bad_request", "paste_path must be a boolean"))?,
                };
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                crate::paste::validate_paste_name(name).map_err(|m| err("bad_request", m))?;
                let decoded = crate::paste::decode_paste_base64(data_base64).map_err(|m| err("bad_request", m))?;
                let bytes = decoded.len();
                let home = crate::paste::paste_home().map_err(|(c, m)| err(c, m))?;
                let name_owned = name.to_string();
                let home_for_write = home.clone();
                let path = tokio::task::spawn_blocking(move || crate::paste::write_paste_file_under_home(&home_for_write, &name_owned, &decoded))
                    .await
                    .map_err(|e| err("internal", e.to_string()))?
                    .map_err(|(c, m)| err(c, m))?;
                crate::paste::maybe_prune_background(home);
                let path_str = path.to_string_lossy().into_owned();
                if paste_path {
                    let bracketed = pp.lock().unwrap().vt.input_modes().bracketed_paste;
                    let escaped = crate::paste::shell_escape_path(&path_str);
                    let payload = crate::paste::encode_paste(&escaped, bracketed);
                    self.enqueue_paste(client, pane, payload)?;
                }
                Ok(json!({"path": path_str, "bytes": bytes}))
            }
            "agent.history" => {
                let pane = param_u64(p, "pane")?;
                let limit = p["limit"].as_u64().unwrap_or(HISTORY_MAX as u64).clamp(1, HISTORY_MAX as u64) as usize;
                let since = p["since"].as_f64();
                let session = p["session"].as_str();
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let pp = pp.lock().unwrap();
                let picked: Vec<&Value> = pp
                    .history
                    .iter()
                    .filter(|e| since.is_none_or(|t| e["at"].as_f64().is_some_and(|at| at > t)))
                    .filter(|e| session.is_none_or(|s| e["session"].as_str() == Some(s)))
                    .collect();
                let entries: Vec<&Value> = picked[picked.len().saturating_sub(limit)..].to_vec();
                Ok(json!({"pane": pane, "entries": entries, "max": HISTORY_MAX}))
            }
            "agent.turns" => {
                let pane = param_u64(p, "pane")?;
                let limit = match p.get("limit") {
                    None | Some(Value::Null) => crate::turns::MAX_TURNS_PER_PANE,
                    Some(v) => v
                        .as_u64()
                        .filter(|n| *n >= 1)
                        .ok_or_else(|| err("bad_request", "limit must be a positive integer"))?
                        .min(crate::turns::MAX_TURNS_PER_PANE as u64) as usize,
                };
                let since_turn = match p.get("since_turn") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(v.as_u64().ok_or_else(|| err("bad_request", "since_turn must be a non-negative integer"))?),
                };
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let pp = pp.lock().unwrap();
                let turns = pp.turns.query(since_turn, limit);
                let active = pp.turns.active.as_ref().map(|act| {
                    let (tier, summary) = pp.agent.as_ref().map(|a| (a.tier, a.summary())).unwrap_or((AlertTier::Passive, None));
                    act.snapshot_turn(tier, summary)
                });
                Ok(json!({"pane": pane, "turns": turns, "max": crate::turns::MAX_TURNS_PER_PANE, "active": active}))
            }
            "pane.commands" => {
                let pane = param_u64(p, "pane")?;
                let limit = match p.get("limit") {
                    None | Some(Value::Null) => 50usize,
                    Some(v) => v
                        .as_u64()
                        .filter(|n| *n >= 1)
                        .ok_or_else(|| err("bad_request", "limit must be a positive integer"))?
                        .min(COMMAND_MARKS_MAX as u64) as usize,
                };
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let pp = pp.lock().unwrap();
                let skip = pp.commands.len().saturating_sub(limit);
                let commands: Vec<&CommandMark> = pp.commands.iter().skip(skip).collect();
                Ok(json!({"pane": pane, "commands": commands, "max": COMMAND_MARKS_MAX}))
            }
            "pane.command_output" => {
                let pane = param_u64(p, "pane")?;
                let index = match p.get("index") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(v.as_u64().ok_or_else(|| err("bad_request", "index must be a non-negative integer"))?),
                };
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let pp = pp.lock().unwrap();
                let mark = match index {
                    Some(idx) => pp.commands.iter().find(|c| c.index == idx),
                    None => pp.commands.back(),
                }
                .cloned()
                .ok_or_else(|| err("not_found", "no command mark found"))?;
                let (output, truncated, evicted) = match pp.vt.extract_lines(mark.row_start, mark.row_end, COMMAND_OUTPUT_MAX) {
                    Some((text, trunc)) => (text, trunc, false),
                    None => (String::new(), true, true),
                };
                Ok(json!({
                    "pane": pane,
                    "index": mark.index,
                    "command": mark.command,
                    "exit_code": mark.exit_code,
                    "output": output,
                    "truncated": truncated,
                    "evicted": evicted,
                }))
            }
            "pane.search_all" => {
                let query = p["query"].as_str().ok_or_else(|| err("bad_request", "missing query"))?;
                let regex = p["regex"].as_bool().unwrap_or(false);
                let case_sensitive = p["case_sensitive"].as_bool().unwrap_or(false);
                let limit = p["limit"].as_u64().unwrap_or(100).clamp(1, 1000) as usize;
                // Validate query/regex up front even when no panes exist.
                Vt::new(2, 1)
                    .search(query, regex, case_sensitive, None, 1, Duration::from_millis(50))
                    .map_err(|e| err("bad_request", e))?;
                let mut panes: Vec<(u64, Arc<Mutex<Pane>>)> = self
                    .panes
                    .lock()
                    .unwrap()
                    .iter()
                    .map(|(id, p)| (*id, p.clone()))
                    .collect();
                panes.sort_by_key(|(id, _)| *id);
                let pos = |q: clotho_vt::Pos| json!({"line": q.line, "col": q.col});
                let budget = search_all_budget();
                let deadline = Instant::now() + budget;
                let mut matches: Vec<Value> = Vec::new();
                let mut truncated = false;
                for (id, pane_arc) in panes {
                    let left = deadline.saturating_duration_since(Instant::now());
                    if left.is_zero() || matches.len() >= limit {
                        truncated = true;
                        break;
                    }
                    let remaining = limit - matches.len();
                    let pp = pane_arc.lock().unwrap();
                    let r = pp
                        .vt
                        .search(query, regex, case_sensitive, None, remaining, left)
                        .map_err(|e| err("bad_request", e))?;
                    for m in r.matches {
                        matches.push(json!({
                            "pane": id,
                            "start": pos(m.start),
                            "end": pos(m.end),
                            "text": m.text,
                            "line_text": m.line_text,
                        }));
                    }
                    if r.next.is_some() {
                        truncated = true;
                    }
                }
                Ok(json!({"matches": matches, "truncated": truncated}))
            }
            "pane.search" => {
                let pane = param_u64(p, "pane")?;
                let query = p["query"].as_str().ok_or_else(|| err("bad_request", "missing query"))?;
                let limit = p["limit"].as_u64().unwrap_or(100).clamp(1, 1000) as usize;
                let before = match p.get("before") {
                    None | Some(Value::Null) => None,
                    Some(b) => match (b["line"].as_i64(), b["col"].as_u64()) {
                        (Some(line), Some(col)) => Some(clotho_vt::Pos { line: line as i32, col: col as usize }),
                        _ => return Err(err("bad_request", "before must be {line, col}")),
                    },
                };
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let pp = pp.lock().unwrap();
                // The pane's output waits while this runs: bounded, with `next` to go on.
                let r = pp
                    .vt
                    .search(query, p["regex"].as_bool().unwrap_or(false), p["case_sensitive"].as_bool().unwrap_or(false), before, limit, Duration::from_millis(200))
                    .map_err(|e| err("bad_request", e))?;
                let pos = |q: clotho_vt::Pos| json!({"line": q.line, "col": q.col});
                let matches: Vec<Value> =
                    r.matches.iter().map(|m| json!({"start": pos(m.start), "end": pos(m.end), "text": m.text, "line_text": m.line_text})).collect();
                Ok(json!({"seq": pp.vt_seq, "cols": pp.cols, "rows": pp.rows, "history": pp.vt.history_len(), "matches": matches, "next": r.next.map(pos)}))
            }
            "pane.text" => {
                let pane = param_u64(p, "pane")?;
                let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
                let pp = pp.lock().unwrap();
                let (col, row) = pp.vt.cursor();
                let m = pp.vt.input_modes();
                Ok(json!({"lines": pp.vt.screen_text(), "cursor": [col, row], "cols": pp.cols, "rows": pp.rows, "seq": pp.vt_seq,
                    "modes": {"kitty_flags": m.kitty, "bracketed_paste": m.bracketed_paste, "app_cursor": m.app_cursor, "app_keypad": m.app_keypad}}))
            }
            m if m.starts_with("hooks.") => {
                let op = m["hooks.".len()..].to_string();
                let params = p.clone();
                let (r, mutated) = tokio::task::spawn_blocking(move || crate::agents::hooks_request(&op, &params))
                    .await
                    .map_err(|e| err("internal", e.to_string()))?
                    .map_err(|e| err(e.code, e.message))?;
                if mutated {
                    self.broadcast("hooks", r.clone());
                }
                Ok(r)
            }
            m if m.starts_with("service.") => {
                let (dir, op) = (self.dir.clone(), m["service.".len()..].to_string());
                // launchctl / systemctl can take a moment; keep them off the runtime threads.
                let r = tokio::task::spawn_blocking(move || crate::service::request(&dir, &op))
                    .await
                    .map_err(|e| err("internal", e.to_string()))?
                    .map_err(|e| err(e.code, e.message))?;
                if m != "service.status" {
                    self.broadcast("service", r.clone());
                }
                Ok(r)
            }
            "settings.get" => Ok(self.settings_json()),
            "settings.set" => self.set_settings(p),
            "daemon.stop" => Ok(json!({})),
            "daemon.shutdown" => {
                // `forget`: the saved layout goes too, so the next start is empty.
                if p.get("forget").and_then(Value::as_bool) == Some(true) {
                    if let Some(w) = &self.layout {
                        w.forget();
                    }
                }
                self.shutdown_all.store(true, Ordering::SeqCst);
                Ok(json!({}))
            }
            _ => Err(err("unknown_method", format!("unknown method `{method}`"))),
        }
    }

    fn client_presence(&self, client: &Client, p: &Value) -> RpcResult {
        let state_str = p.get("state").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing state"))?;
        let state = PresenceState::parse(state_str).ok_or_else(|| err("bad_request", "state must be focused, present or away"))?;
        let focused_panes: Vec<u64> = match p.get("focused_panes") {
            None | Some(Value::Null) => Vec::new(),
            Some(Value::Array(a)) if a.len() <= PEEK_PANES => a
                .iter()
                .map(Value::as_u64)
                .collect::<Option<Vec<u64>>>()
                .ok_or_else(|| err("bad_request", "focused_panes must be an array of pane ids"))?,
            _ => return Err(err("bad_request", format!("focused_panes must be an array of at most {PEEK_PANES} pane ids"))),
        };
        let device_id = match p.get("device_id") {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) if !s.is_empty() && s.len() <= 200 => Some(s.clone()),
            Some(Value::String(s)) if s.is_empty() => None,
            _ => return Err(err("bad_request", "device_id must be a string up to 200 bytes")),
        };
        let prev = {
            let mut cur = client.presence.lock().unwrap();
            let prev = cur.clone();
            *cur = Some(ClientPresence {
                state,
                focused_panes: focused_panes.clone(),
                updated_at: Instant::now(),
            });
            prev
        };
        // Foreground iOS/iPad client suppresses APNs pushes to its own registered `device_id`.
        self.push.set_foreground_device(client.id, (state == PresenceState::Focused).then_some(device_id).flatten());
        // Focusing a pane drops any held remote push for it (never clearing `agent.attention`).
        // Periodic heartbeats for an already-focused pane do NOT drop a same-pane escalation hold.
        if state == PresenceState::Focused {
            let prev_focused: &[u64] = match &prev {
                Some(cp) if cp.state == PresenceState::Focused => &cp.focused_panes,
                _ => &[],
            };
            for &pane in &focused_panes {
                if !prev_focused.contains(&pane) {
                    self.push.seen(pane);
                }
            }
        }
        Ok(json!({}))
    }

    /// `notify.set`: set notification policy (`mode`, `watch_once`, `snooze_until`) on a
    /// machine, workspace, or pane. Persisted across agent exits and daemon restarts.
    fn notify_set(&self, p: &Value) -> RpcResult {
        let obj = p.as_object().ok_or_else(|| err("bad_request", "params must be an object"))?;
        let scope = obj.get("scope").and_then(Value::as_str).ok_or_else(|| err("bad_request", "missing scope"))?;
        if !matches!(scope, "machine" | "workspace" | "pane") {
            return Err(err("bad_request", "scope must be machine, workspace or pane"));
        }
        let mode_update: Option<Option<NotifyMode>> = match obj.get("mode") {
            None => None,
            Some(Value::Null) => Some(None),
            Some(Value::String(s)) => Some(Some(
                NotifyMode::parse(s).ok_or_else(|| err("bad_request", "mode must be smart, action_only, notify_done or muted"))?,
            )),
            Some(_) => return Err(err("bad_request", "mode must be smart, action_only, notify_done, muted or null")),
        };
        let watch_update: Option<bool> = match obj.get("watch_once") {
            None => None,
            Some(v) => Some(v.as_bool().ok_or_else(|| err("bad_request", "watch_once must be true or false"))?),
        };
        let snooze_update: Option<Option<f64>> = match obj.get("snooze_until") {
            None => None,
            Some(Value::Null) => Some(None),
            Some(v) => {
                let ts = v.as_f64().filter(|t| t.is_finite() && *t >= 0.0).ok_or_else(|| err("bad_request", "snooze_until must be a non-negative number or null"))?;
                Some(Some(ts))
            }
        };
        let now = unix_now();
        let silenced = mode_update == Some(Some(NotifyMode::Muted)) || snooze_update.flatten().is_some_and(|t| t > now);
        match scope {
            "pane" => {
                let id = param_u64(p, "id")?;
                let pp = self.pane(id).ok_or_else(|| err("not_found", format!("no pane {id}")))?;
                let policy = {
                    let mut pp = pp.lock().unwrap();
                    if let Some(m) = mode_update {
                        pp.notify.mode = m;
                    }
                    if let Some(w) = watch_update {
                        pp.notify.watch_once = w;
                    }
                    if let Some(s) = snooze_update {
                        pp.notify.snooze_until = s;
                    }
                    let policy = pp.notify;
                    self.pane_event(&pp);
                    policy
                };
                if silenced {
                    self.push.seen(id);
                }
                self.persist();
                Ok(json!({
                    "scope": "pane",
                    "id": id,
                    "notify_mode": policy.mode,
                    "watch_once": policy.watch_once,
                    "snooze_until": policy.snooze_until,
                }))
            }
            "workspace" => {
                let id = param_u64(p, "id")?;
                let (policy, pane_ids) = {
                    let mut m = self.model.lock().unwrap();
                    let w = m.workspace_mut(id).ok_or_else(|| err("not_found", format!("no workspace {id}")))?;
                    if let Some(mode) = mode_update {
                        w.notify_mode = mode;
                    }
                    if let Some(watch) = watch_update {
                        w.watch_once = watch;
                    }
                    if let Some(snooze) = snooze_update {
                        w.snooze_until = snooze;
                    }
                    let policy = NotifyPolicy { mode: w.notify_mode, watch_once: w.watch_once, snooze_until: w.snooze_until };
                    let pane_ids: Vec<u64> = w.tabs.iter().flat_map(|t| t.panes()).collect();
                    (policy, pane_ids)
                };
                {
                    let mut places = self.places.lock().unwrap();
                    for &pid in &pane_ids {
                        if let Some(pl) = places.get_mut(&pid) {
                            pl.workspace_notify = policy;
                        }
                    }
                }
                if silenced {
                    for pid in pane_ids {
                        self.push.seen(pid);
                    }
                }
                self.model_changed();
                Ok(json!({
                    "scope": "workspace",
                    "id": id,
                    "notify_mode": policy.mode,
                    "watch_once": policy.watch_once,
                    "snooze_until": policy.snooze_until,
                }))
            }
            "machine" => {
                if let Some(m) = mode_update {
                    crate::config::set_notify_mode(m.unwrap_or(NotifyMode::Smart)).map_err(|e| err("config_failed", e))?;
                }
                if let Some(s) = snooze_update {
                    crate::config::set_snooze_until(s).map_err(|e| err("config_failed", e))?;
                }
                let policy = {
                    let mut mn = self.machine_notify.lock().unwrap();
                    if let Some(m) = mode_update {
                        mn.mode = Some(m.unwrap_or(NotifyMode::Smart));
                    }
                    if let Some(w) = watch_update {
                        mn.watch_once = w;
                    }
                    if let Some(s) = snooze_update {
                        mn.snooze_until = s;
                    }
                    *mn
                };
                if silenced {
                    let ids: Vec<u64> = self.panes.lock().unwrap().keys().copied().collect();
                    for pid in ids {
                        self.push.seen(pid);
                    }
                }
                self.broadcast("settings", self.settings_json());
                self.persist();
                Ok(json!({
                    "scope": "machine",
                    "notify_mode": policy.mode.unwrap_or(NotifyMode::Smart),
                    "watch_once": policy.watch_once,
                    "snooze_until": policy.snooze_until,
                }))
            }
            _ => unreachable!(),
        }
    }

    fn settings_json(&self) -> Value {
        let mn = *self.machine_notify.lock().unwrap();
        json!({
            "scrollback_lines": self.scrollback.load(Ordering::Relaxed),
            "notification_rewrite": self.summary.enabled(),
            // Read-only: whether rewrites work (`settings.set` rejects it).
            "notification_rewrite_health": self.summary.health_json(),
            "min_turn_secs": self.min_turn_secs.load(Ordering::Relaxed),
            "stall_timeout_secs": self.stall_timeout_secs.load(Ordering::Relaxed),
            "notify_mode": mn.mode.unwrap_or(NotifyMode::Smart),
            "watch_once": mn.watch_once,
            "snooze_until": mn.snooze_until,
            "limits": {
                "scrollback_lines": {"min": 0, "max": crate::config::MAX_SCROLLBACK, "default": crate::config::DEFAULT_SCROLLBACK},
                "min_turn_secs": {"min": 0, "max": crate::config::MAX_MIN_TURN_SECS, "default": crate::config::DEFAULT_MIN_TURN_SECS},
                "stall_timeout_secs": {"min": 0, "max": crate::config::MAX_STALL_TIMEOUT_SECS, "default": crate::config::DEFAULT_STALL_TIMEOUT_SECS},
            },
            "config": crate::config::path().map(|p| p.to_string_lossy().into_owned()),
        })
    }

    /// `settings.set`: validate everything, store it in config.toml, then apply it. Panes that
    /// follow the setting change now (shrinking drops their oldest history), and so do panes
    /// created from here on; panes spawned with their own `scrollback_lines` keep it.
    fn set_settings(&self, p: &Value) -> RpcResult {
        let Some(obj) = p.as_object() else { return Err(err("bad_request", "params must be an object")) };
        if let Some(k) = obj.keys().find(|k| !["scrollback_lines", "notification_rewrite", "min_turn_secs", "stall_timeout_secs"].contains(&k.as_str())) {
            return Err(err("bad_request", format!("unknown setting `{k}`")));
        }
        let rewrite = match obj.get("notification_rewrite") {
            None => None,
            Some(v) => Some(v.as_bool().ok_or_else(|| err("bad_request", "notification_rewrite must be true or false"))?),
        };
        let max = crate::config::MAX_SCROLLBACK;
        let lines = match obj.get("scrollback_lines") {
            None => None,
            Some(v) => Some(
                v.as_u64().filter(|n| *n as usize <= max).ok_or_else(|| err("bad_request", format!("scrollback_lines must be an integer 0..={max}")))?
                    as usize,
            ),
        };
        let max_turn = crate::config::MAX_MIN_TURN_SECS;
        let min_turn = match obj.get("min_turn_secs") {
            None => None,
            Some(v) => Some(
                v.as_u64()
                    .filter(|n| *n <= max_turn)
                    .ok_or_else(|| err("bad_request", format!("min_turn_secs must be an integer 0..={max_turn}")))?,
            ),
        };
        let max_stall = crate::config::MAX_STALL_TIMEOUT_SECS;
        let stall_secs = match obj.get("stall_timeout_secs") {
            None => None,
            Some(v) => Some(
                v.as_u64()
                    .filter(|n| *n <= max_stall)
                    .ok_or_else(|| err("bad_request", format!("stall_timeout_secs must be an integer 0..={max_stall}")))?,
            ),
        };
        if let Some(on) = rewrite {
            crate::config::set_notification_rewrite(on).map_err(|e| err("config_failed", e))?;
            self.summary.set_enabled(on);
        }
        if let Some(secs) = min_turn {
            crate::config::set_min_turn_secs(secs).map_err(|e| err("config_failed", e))?;
            self.min_turn_secs.store(secs, Ordering::Relaxed);
            self.min_turn_ms.store(secs.saturating_mul(1000), Ordering::Relaxed);
        }
        if let Some(secs) = stall_secs {
            crate::config::set_stall_timeout_secs(secs).map_err(|e| err("config_failed", e))?;
            self.stall_timeout_secs.store(secs, Ordering::Relaxed);
            self.stall_timeout_ms.store(secs.saturating_mul(1000), Ordering::Relaxed);
        }
        let mut changed = Vec::new();
        if let Some(n) = lines {
            crate::config::set_scrollback_lines(n).map_err(|e| err("config_failed", e))?;
            let old = self.scrollback.swap(n, Ordering::Relaxed);
            if old != n {
                eprintln!("clothod: scrollback_lines {old} -> {n}");
            }
            let panes: Vec<_> = self.panes.lock().unwrap().values().cloned().collect();
            for p in panes {
                let mut p = p.lock().unwrap();
                if !p.own_scrollback && p.vt.scrollback() != n {
                    p.vt.set_scrollback(n);
                    // set_options repeats the title; nothing else is pending here.
                    let events = p.vt.take_events();
                    self.on_vt_events(&mut p, events);
                    changed.push(p.id);
                    self.pane_event(&p);
                }
            }
        }
        if !changed.is_empty() {
            // Stored snapshots are cut to the new length at the next push; the scrollback
            // itself is part of the pane meta.
            self.persist();
        }
        let v = self.settings_json();
        self.broadcast("settings", v.clone());
        let mut r = v;
        r["applied_panes"] = json!(changed);
        Ok(r)
    }

    fn subscribe(&self, client: &Arc<Client>, req_id: Value, p: &Value) -> std::result::Result<(), RpcError> {
        let pane = param_u64(p, "pane")?;
        let have = p.get("have_seq").and_then(Value::as_u64);
        let scrollback = p.get("scrollback").and_then(Value::as_u64).map_or(DEFAULT_SCROLLBACK, |v| v as usize);
        let viewport = match p.get("viewport") {
            Some(v) if v.is_object() => Some(param_size(v)?),
            _ => None,
        };
        let pp = self.pane(pane).ok_or_else(|| err("not_found", format!("no pane {pane}")))?;
        let mut pp = pp.lock().unwrap();
        let pp = &mut *pp;
        // A viewport may resize the pane. Do it before the subscriber is added and before the
        // reply: the reply carries the new size, so this client gets no `pane.resized` for it.
        // A subscribe with a viewport is a focus: this client now owns the size.
        if let Some((cols, rows)) = viewport {
            pp.size_client = Some(client.id);
            self.resize(pp, cols, rows);
        }
        // A connection that already has a full queue (a reconnect resubscribing many panes at
        // once) gets this pane's snapshot only once it has drained, like a lagging client: the
        // bytes queued per connection stay bounded instead of every pane's replay or snapshot
        // piling up at the same moment.
        let defer = client.queued.load(Ordering::Relaxed) > CLIENT_HIGH || client.full.load(Ordering::Relaxed);
        if defer {
            client.full.store(true, Ordering::Relaxed);
        }
        pp.subs.insert(client.id, Sub { client: client.clone(), lagging: defer, viewport });
        self.use_colors_of(pp, client.id);

        let end = pp.vt_seq;
        let mode = match have {
            _ if defer => "snapshot",
            Some(h) if h == end => "live",
            Some(h) if h >= pp.ring.start() && h < end && end - h <= self.replay_limit as u64 => "replay",
            _ => "snapshot",
        };
        let from = if mode == "replay" { have.unwrap() } else { end };
        client.json(json!({"id": req_id, "result": {"mode": mode, "seq": from, "cols": pp.cols, "rows": pp.rows}}));
        match mode {
            "replay" => {
                let data = pp.ring.since(from).unwrap_or_default();
                for (i, chunk) in data.chunks(CHUNK).enumerate() {
                    let seq = from + (i * CHUNK) as u64;
                    client.output(Frame::Output { pane, seq, data: chunk.to_vec() }.encode());
                }
            }
            "snapshot" if defer => self.watch_lagging(pane, client.id),
            "snapshot" => {
                let data = self.snapshot(pp, Some(scrollback));
                client.output(encode_snapshot_for(client, pane, end, pp.vt.cols(), pp.vt.rows(), data));
            }
            _ => {}
        }
        Ok(())
    }

    async fn spawn_pane(&self, opts: SpawnOpts) -> std::result::Result<u64, RpcError> {
        let id = self.next_req.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.spawns.lock().unwrap().insert(id, (tx, opts.scrollback));
        self.to_holder(&ToHolder::Spawn {
            id,
            command: opts.command,
            cwd: opts.cwd,
            env: pane_env(opts.env),
            cols: opts.cols,
            rows: opts.rows,
        });
        match tokio::time::timeout(Duration::from_secs(10), rx).await {
            Ok(Ok(Ok(info))) => Ok(info.pane),
            Ok(Ok(Err(msg))) => Err(err("spawn_failed", msg)),
            _ => {
                self.spawns.lock().unwrap().remove(&id);
                Err(err("spawn_failed", "holder did not answer"))
            }
        }
    }

    /// SIGHUP the panes; SIGKILL whatever is still there 3 s later.
    fn hang_up(&self, panes: &[u64]) {
        self.prune_client_presence_panes(panes);
        for &pane in panes {
            // Closed: no push for it from here on, also while its process takes time to end.
            if let Some(pp) = self.pane(pane) {
                let resolved = {
                    let mut p = pp.lock().unwrap();
                    p.closing = true;
                    p.paste_tx = None;
                    p.paste_pending = 0;
                    let r = p.agent.as_ref().filter(|a| a.attention).map(|a| (a.attention_id, a.quiet));
                    if let Some(a) = p.agent.as_mut() {
                        a.attention = false;
                        a.tier = AlertTier::Passive;
                        a.attention_id = None;
                    }
                    r
                };
                self.push.pane_closing(pane);
                self.turns.remove_pane(pane);
                if let Some((aid, quiet)) = resolved {
                    self.broadcast("agent.resolved", json!({"pane": pane, "attention_id": aid}));
                    if !quiet {
                        self.push.notify_cleared(pane);
                    }
                }
            }
            self.to_holder(&ToHolder::Kill { pane, signal: "HUP".into() });
        }
        let panes = panes.to_vec();
        let holder = self.holder.clone();
        let live: Vec<_> = panes.iter().filter_map(|id| self.pane(*id).map(|p| (*id, p))).collect();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(3)).await;
            for (id, p) in live {
                if p.lock().unwrap().exited.is_none() && Arc::strong_count(&p) > 1 {
                    let msg = ToHolder::Kill { pane: id, signal: "KILL".into() };
                    let _ = holder.send(Frame::Json(serde_json::to_value(&msg).unwrap()).encode());
                }
            }
            let _ = panes;
        });
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Privacy-safe health telemetry for Mac/iOS machine indicators (`daemon.health`, feature
    /// `daemon.health`): zero filesystem paths, hostnames, or device secrets.
    fn health_json(&self) -> Value {
        let panes = self.panes.lock().unwrap().len();
        let clients = self
            .clients
            .lock()
            .unwrap()
            .values()
            .filter(|c| c.real.load(Ordering::Relaxed))
            .count();
        json!({
            "version": env!("CARGO_PKG_VERSION"),
            "build_id": self.build,
            "uptime_secs": self.started_at.elapsed().as_secs(),
            "panes": panes,
            "clients": clients,
            "serve_rss_bytes": platform::process_rss_bytes(std::process::id()),
            "holder_rss_bytes": platform::process_rss_bytes(self.holder_pid),
            "push_devices": self.push.device_count(),
            "rewrite_health": self.summary.sanitized_health_json(),
        })
    }

    /// Queue and buffer sizes, for finding where memory goes (the soak logs these).
    fn stats(&self) -> Value {
        let clients: Vec<Value> = self
            .clients
            .lock()
            .unwrap()
            .values()
            .map(|c| json!({"id": c.id, "queued": c.queued.load(Ordering::Relaxed), "control_queued": c.control_queued.load(Ordering::Relaxed)}))
            .collect();
        let panes: Vec<Value> = self
            .panes
            .lock()
            .unwrap()
            .values()
            .map(|p| {
                let p = p.lock().unwrap();
                json!({"id": p.id, "ring": p.ring.end() - p.ring.start(), "history": p.vt.history_len(), "subs": p.subs.len(),
                    "lagging": p.subs.values().filter(|s| s.lagging).count(), "replay_resizes": p.replay_resizes.len()})
            })
            .collect();
        let (heap, heap_peak) = crate::alloc::heap();
        // Linux: how the kernel counts this process's memory (LazyFree: freed by the allocator
        // with MADV_FREE, still in RSS until the kernel needs it). Not readable from outside
        // when the process isn't dumpable.
        let smaps: serde_json::Map<String, Value> = std::fs::read_to_string("/proc/self/smaps_rollup")
            .unwrap_or_default()
            .lines()
            .filter_map(|l| {
                let (k, v) = l.split_once(':')?;
                let kib: u64 = v.trim().strip_suffix(" kB")?.trim().parse().ok()?;
                Some((k.to_string(), json!(kib)))
            })
            .collect();
        json!({"heap": heap, "heap_peak": heap_peak, "smaps_kib": smaps, "holder_queued": self.holder.queued.load(Ordering::Relaxed), "clients": clients, "panes": panes})
    }

    fn fs_ctx(&self) -> crate::fs::Ctx {
        crate::fs::Ctx { state_dir: platform::log_dir(&self.dir) }
    }
}

/// Linux: this process's mappings with the most RSS (from /proc/self/smaps), and a count of
/// mappings by size, for finding memory outside the Rust heap.
fn big_mappings() -> Value {
    let text = std::fs::read_to_string("/proc/self/smaps").unwrap_or_default();
    let mut maps: Vec<(u64, u64, String)> = Vec::new(); // (rss KiB, size KiB, header)
    let mut cur: Option<(u64, u64, String)> = None;
    for line in text.lines() {
        let first = line.split_whitespace().next().unwrap_or("");
        if first.contains('-') && !first.ends_with(':') {
            if let Some(m) = cur.take() {
                maps.push(m);
            }
            cur = Some((0, 0, line.to_string()));
        } else if let Some(m) = cur.as_mut() {
            let kib = |l: &str| l.split_whitespace().nth(1).and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
            if line.starts_with("Rss:") {
                m.0 = kib(line);
            } else if line.starts_with("Size:") {
                m.1 = kib(line);
            }
        }
    }
    maps.extend(cur);
    let count = maps.len();
    let mut by_size: std::collections::BTreeMap<u64, (u64, u64)> = Default::default();
    for m in &maps {
        let e = by_size.entry(m.1).or_default();
        e.0 += 1;
        e.1 += m.0;
    }
    let mut sizes: Vec<_> = by_size.into_iter().collect();
    sizes.sort_by_key(|(_, (_, rss))| std::cmp::Reverse(*rss));
    maps.sort_by_key(|m| std::cmp::Reverse(m.0));
    json!({
        "count": count,
        "top": maps.iter().take(8).map(|m| json!({"rss_kib": m.0, "size_kib": m.1, "map": m.2})).collect::<Vec<_>>(),
        "by_size": sizes.iter().take(8).map(|(size, (n, rss))| json!({"size_kib": size, "count": n, "rss_kib": rss})).collect::<Vec<_>>(),
    })
}

async fn ticker(d: Arc<Daemon>) {
    let mut n: u64 = 0;
    let mut interval = tokio::time::interval(Duration::from_millis(100));
    let mut idle_since: Option<Instant> = None;
    loop {
        interval.tick().await;
        n += 1;
        d.tick(n % 10 == 0);
        // Ephemeral (temporary) instances end themselves once unused.
        if n % 10 == 0 {
            if let Some(platform::Ephemeral::Idle(after)) = platform::ephemeral() {
                let unused = d.clients.lock().unwrap().is_empty() && d.panes.lock().unwrap().is_empty();
                match (unused, idle_since) {
                    (false, _) => idle_since = None,
                    (true, None) => idle_since = Some(Instant::now()),
                    (true, Some(t)) if t.elapsed() >= after => {
                        eprintln!("clothod: ephemeral instance unused for {after:?}; shutting down");
                        d.shutdown_all.store(true, Ordering::SeqCst);
                        d.stop.notify_one();
                    }
                    _ => {}
                }
            }
        }
    }
}

/// Streams multi-chunk `pane.paste` payloads to the holder in paced 4 KiB chunks in strict
/// per-pane FIFO order, yielding and respecting holder queue backpressure so interactive
/// keystrokes and the client event loop are never blocked. Holds only a `Weak<Mutex<Pane>>`
/// so closing/exiting panes never leak a strong `Arc` cycle or parked worker task.
async fn run_paste_worker(
    daemon: std::sync::Weak<Daemon>,
    holder: HolderTx,
    pane_id: u64,
    pane_weak: std::sync::Weak<Mutex<Pane>>,
    mut rx: mpsc::Receiver<Vec<u8>>,
) {
    while let Some(payload) = rx.recv().await {
        let mut first = true;
        for chunk in payload.chunks(crate::paste::PASTE_CHUNK_SIZE) {
            let alive = daemon
                .upgrade()
                .and_then(|d| d.pane(pane_id))
                .is_some_and(|p| {
                    let g = p.lock().unwrap();
                    g.exited.is_none() && !g.closing && g.paste_tx.is_some()
                });
            if !alive {
                return;
            }
            if !first {
                tokio::task::yield_now().await;
                tokio::time::sleep(crate::paste::PASTE_CHUNK_PACE).await;
                let mut spins = 0;
                while holder.queued.load(Ordering::Relaxed) >= crate::paste::PASTE_HOLDER_HIGH_WATER && spins < 50 {
                    tokio::time::sleep(Duration::from_millis(2)).await;
                    spins += 1;
                }
            }
            first = false;
            if holder.send(Frame::Input { pane: pane_id, data: chunk.to_vec() }.encode()).is_err() {
                return;
            }
            // Each chunk is input the screen has yet to show (`Pane::input_unsettled`).
            if let Some(pane_arc) = pane_weak.upgrade() {
                pane_arc.lock().unwrap().last_written_at = Some(Instant::now());
            }
        }
        let Some(pane_arc) = pane_weak.upgrade() else {
            return;
        };
        let mut p = pane_arc.lock().unwrap();
        p.paste_pending = p.paste_pending.saturating_sub(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// An agent stored by 0.1.30 has no `needs_user`: restored with attention up (an in-place
    /// upgrade), it gets one, as docs/protocol.md promises ("never null while attention is up").
    #[test]
    fn a_restored_agent_with_attention_always_has_a_label() {
        let saved = |state: &str, attention: bool, message: &str| json!({"kind": "claude", "state": state, "source": "hook", "message": message, "since": 1.0, "attention": attention, "pid": 1});
        let label = |v: Value| Agent::from_saved(&v).unwrap().needs_user;
        assert_eq!(label(saved("waiting", true, "May it deploy?")), Some(true));
        assert_eq!(label(saved("error", true, "It broke.")), Some(true));
        assert_eq!(label(saved("done", true, "All tests pass.")), Some(false));
        assert_eq!(label(saved("done", true, "Which database should it use?")), Some(true));
        // Without attention it stays unknown (it works, or its turn's end is still settling).
        assert_eq!(label(saved("running", false, "")), None);
        let mut settling = saved("done", false, "Which database should it use?");
        settling["settling"] = json!(true);
        assert_eq!(label(settling), None);
        // A stored label is kept, whatever the text says.
        let mut stored = saved("done", true, "Which database should it use?");
        stored["needs_user"] = json!(false);
        assert_eq!(label(stored), Some(false));
        let mut stored = saved("done", true, "All tests pass.");
        stored["needs_user"] = json!(true);
        assert_eq!(label(stored), Some(true));
    }

    #[test]
    fn untrusted_osc_summary_skips_markdown_cleaning() {
        let raw = "  **Deploy** [link](https://example.com) `rm -rf`  ";
        let mut osc = Agent::blank("other", "waiting", "osc");
        osc.message = Some(raw.into());
        assert_eq!(osc.summary().as_deref(), Some("**Deploy** [link](https://example.com) `rm -rf`"));

        let mut det = Agent::blank("codex", "waiting", "detected");
        det.message = Some(raw.into());
        det.message_from_output = true;
        assert_eq!(det.summary().as_deref(), Some("**Deploy** [link](https://example.com) `rm -rf`"));

        let mut hook = Agent::blank("claude", "done", "hook");
        hook.message = Some(raw.into());
        assert_eq!(hook.summary().as_deref(), Some("Deploy link rm -rf"));
    }

    /// A daemon with no holder, clients or stored state, for what `set_agent` needs. Without
    /// `me` nothing is spawned (settle timers, rewrites, stores).
    fn test_daemon(dir: &Path) -> Daemon {
        let (tx, _rx) = mpsc::unbounded_channel::<Vec<u8>>();
        Daemon {
            dir: dir.to_path_buf(),
            instance: "test".into(),
            build: String::new(),
            holder_info: json!({}),
            holder_pid: 0,
            started_at: Instant::now(),
            replay_limit: 64 << 10,
            holder: HolderTx { tx, queued: Arc::new(AtomicUsize::new(0)) },
            model: Mutex::new(Model::default()),
            rev: AtomicU64::new(1),
            panes: Mutex::new(HashMap::new()),
            spawns: Mutex::new(HashMap::new()),
            scrollback: AtomicUsize::new(100),
            recovered_scrollback: HashMap::new(),
            next_req: AtomicU64::new(1),
            clients: Mutex::new(HashMap::new()),
            next_client: AtomicU64::new(1),
            live: AtomicBool::new(true),
            dirty: AtomicBool::new(false),
            stop: Notify::new(),
            shutdown_all: AtomicBool::new(false),
            had_real_client: AtomicBool::new(false),
            colors_seq: AtomicU64::new(0),
            push: crate::push::Push::load(dir),
            places: Mutex::new(HashMap::new()),
            layout: None,
            git: Mutex::new(GitCache::default()),
            gh_slots: Arc::new(tokio::sync::Semaphore::new(2)),
            git_slots: Arc::new(tokio::sync::Semaphore::new(2)),
            summary: crate::summary::Summarizer::new(dir, false),
            me: std::sync::OnceLock::new(),
            desktop_seen: Mutex::new(None),
            min_turn_secs: AtomicU64::new(0),
            min_turn_ms: AtomicU64::new(0),
            machine_notify: Mutex::new(NotifyPolicy::default()),
            next_attention_id: AtomicU64::new(1),
            turns: Arc::new(crate::turns::TurnStore::new(dir.join("turns"))),
            stall_timeout_secs: AtomicU64::new(0),
            stall_timeout_ms: AtomicU64::new(0),
        }
    }

    /// A pane no process runs in (pid 0: nothing owns its terminal).
    fn test_pane() -> Pane {
        let info = PaneInfo { pane: 7, pid: 0, command: vec!["/bin/sh".into()], cols: 80, rows: 24, seq_start: 0, seq_end: 0, resizes: vec![], exited: None };
        Pane::new(&info, 100, false, 64 << 10)
    }

    /// A client nothing is connected to: what it is sent goes nowhere.
    fn test_client() -> Client {
        let (tx, _rx) = mpsc::unbounded_channel::<Msg>();
        let (file_tx, _file_rx) = mpsc::unbounded_channel::<Vec<u8>>();
        Client {
            id: 1,
            tx,
            file_tx,
            queued: AtomicUsize::new(0),
            full: AtomicBool::new(false),
            control_queued: AtomicUsize::new(0),
            events: AtomicBool::new(false),
            real: AtomicBool::new(false),
            fs: Default::default(),
            dropped: AtomicBool::new(false),
            kill: tokio::sync::Notify::new(),
            control_max: CONTROL_MAX,
            name: Mutex::new(String::new()),
            mac: AtomicBool::new(false),
            peer_pid: None,
            colors: Mutex::new(None),
            peek: Mutex::new(None),
            presence: Mutex::new(None),
            snapshot_zstd: AtomicBool::new(false),
            sync_delta: AtomicBool::new(false),
        }
    }

    /// An OSC 7501 state report naming its program.
    fn psp(app: &str, state: &'static str, message: Option<&str>) -> OscReport {
        OscReport { state, message: message.map(String::from), kind: Some(app.into()), exit_clears: state == "waiting", ..OscReport::default() }
    }

    fn notification(text: &str) -> OscReport {
        OscReport { state: "waiting", message: Some(text.into()), notification: true, ..OscReport::default() }
    }

    fn in_runtime(f: impl FnOnce()) {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let _guard = rt.enter();
        f();
    }

    /// Antigravity's hooks have no permission event: its own OSC 7501 `blocked` makes a
    /// hook-reported agent wait, and the `working` that follows ends that. No other report, and
    /// no other kind, moves a hook-reported agent.
    #[test]
    fn a_hook_antigravity_agent_takes_blocked_then_working_and_a_hook_claude_agent_neither() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();
            let mut hook = Agent::blank("antigravity", "running", "hook");
            hook.tool = Some("run_command".into());
            d.set_agent(&mut p, Some(hook));

            // What it does not take: done, error, idle, a report under another name or none, a
            // notification, and a `working` while it is not blocked.
            for r in [
                psp("antigravity", "done", Some("All done")),
                psp("antigravity", "error", Some("It broke")),
                OscReport { state: "done", silent: true, exit_clears: true, kind: Some("antigravity".into()), ..OscReport::default() },
                psp("other", "waiting", Some("Not mine")),
                OscReport { kind: None, ..psp("x", "waiting", Some("No name")) },
                notification("Antigravity needs you"),
                psp("antigravity", "running", None),
                OscReport { clear: true, kind: Some("antigravity".into()), ..OscReport::default() },
            ] {
                d.osc_state(&mut p, r);
                let a = p.agent.as_ref().unwrap();
                assert_eq!((a.source, a.state.as_str(), a.attention, a.message.as_deref()), ("hook", "running", false, None));
            }

            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Allow `npm test`?")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str()), ("hook", "antigravity", "waiting"));
            assert_eq!(a.message.as_deref(), Some("Allow `npm test`?"));
            assert!(a.attention && a.osc_blocked && a.message_from_output && a.untrusted_text());
            assert!(!a.pane_bound && !a.exit_clears, "it stays the hook's agent");
            assert_eq!(a.needs_user, Some(true));
            assert_eq!(a.tool.as_deref(), Some("run_command"), "what the hooks told stays");
            assert_eq!(a.saved().get("osc_blocked"), Some(&json!(true)), "stored: a restart keeps the wait its own");
            assert!(Agent::from_saved(&a.saved()).unwrap().osc_blocked);
            // Still not its `done`: the hook reports that.
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            assert_eq!(p.agent.as_ref().unwrap().state, "waiting");

            d.osc_state(&mut p, psp("antigravity", "running", None));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.message.as_deref()), ("hook", "running", None));
            assert!(!a.attention && !a.osc_blocked && !a.message_from_output);
            assert_eq!(a.attention_id, None);

            // A wait its hook reported is not the output's to end.
            let mut waiting = p.agent.clone().unwrap();
            waiting.state = "waiting".into();
            d.set_agent(&mut p, Some(waiting));
            d.osc_state(&mut p, psp("antigravity", "running", None));
            assert_eq!(p.agent.as_ref().unwrap().state, "waiting");

            // A pane-bound report under that name (a script's) is not the agent either.
            let mut script = Agent::blank("antigravity", "running", "hook");
            script.pane_bound = true;
            let mut p = test_pane();
            d.set_agent(&mut p, Some(script));
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Allow?")));
            assert_eq!(p.agent.as_ref().unwrap().state, "running");

            // Claude speaks for itself through its hooks alone.
            let mut p = test_pane();
            d.set_agent(&mut p, Some(Agent::blank("claude", "running", "hook")));
            d.osc_state(&mut p, psp("claude", "waiting", Some("Allow?")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.attention, a.message.as_deref(), a.osc_blocked), ("running", false, None, false));
            let mut waiting = a;
            waiting.state = "waiting".into();
            waiting.osc_blocked = true;
            d.set_agent(&mut p, Some(waiting));
            d.osc_state(&mut p, psp("claude", "running", None));
            assert_eq!(p.agent.as_ref().unwrap().state, "waiting");
        });
    }

    /// Codex speaks OSC 7501 natively, while its `notify` hook only reports turn completion.
    /// Detected Codex promotes to `osc` (clearing any earlier BEL attention on `working`/`idle`),
    /// and hooked Codex uses its own OSC 7501 reports for Turn 2+ `working`, `blocked`, `idle`,
    /// `error`, and `clear` while preserving its session and `done` alerts.
    #[test]
    fn codex_osc_7501_promotes_detected_and_drives_hooked_turns() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();

            // Detected Codex stuck with BEL attention while `detect_agent` guessed `running`.
            let mut det = Agent::blank("codex", "running", "detected");
            det.guess = true;
            det.attention = true;
            det.needs_user = Some(true);
            p.agent = Some(det);

            // Codex's own `working` promotes to `osc` and clears stale BEL attention.
            d.osc_state(&mut p, psp("codex", "running", None));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.attention), ("osc", "codex", "running", false));

            // Mid-turn permission wait and resume.
            d.osc_state(&mut p, psp("codex", "waiting", Some("Needs your permission")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.attention, a.message.as_deref()), ("osc", "waiting", true, Some("Needs your permission")));
            d.osc_state(&mut p, psp("codex", "running", None));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.attention, a.message.as_deref()), ("osc", "running", false, None));

            // Hooked Codex after Turn 1's `--codex-notify` (`done`, settled with session & attention).
            let mut p = test_pane();
            let mut hook = Agent::blank("codex", "done", "hook");
            hook.session = Some("019a-codex-thread".into());
            hook.message = Some("Turn 1 complete.".into());
            hook.attention = true;
            hook.needs_user = Some(false);
            p.agent = Some(hook);
            assert!(p.agent.as_ref().unwrap().attention);

            // A stray `clear` or `idle` after `--codex-notify` never wipes Turn 1's `done` alert.
            d.osc_state(&mut p, OscReport { clear: true, ..OscReport::default() });
            d.osc_state(&mut p, OscReport { state: "done", silent: true, exit_clears: true, kind: Some("codex".into()), ..OscReport::default() });
            assert_eq!((p.agent.as_ref().unwrap().state.as_str(), p.agent.as_ref().unwrap().attention), ("done", true));

            // Turn 2 starts (`working`): clears Turn 1's attention and keeps session + hook source.
            d.osc_state(&mut p, psp("codex", "running", None));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.attention, a.session.as_deref()), ("hook", "running", false, Some("019a-codex-thread")));
            assert!(a.turn_started.is_some());

            // Mid-turn permission wait, then `clear` (no `app`, as Codex emits `state=clear`) ends it.
            d.osc_state(&mut p, psp("codex", "waiting", Some("Needs your permission")));
            let a = p.agent.clone().unwrap();
            assert!(a.attention && a.osc_blocked && a.state == "waiting");
            d.osc_state(&mut p, OscReport { clear: true, ..OscReport::default() });
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.silent, a.attention, a.osc_blocked), ("done", true, false, false));

            // Cancelled Turn 3: `working` -> `idle` puts hooked Codex cleanly at rest.
            d.osc_state(&mut p, psp("codex", "running", None));
            assert_eq!(p.agent.as_ref().unwrap().state, "running");
            d.osc_state(&mut p, OscReport { state: "done", silent: true, exit_clears: true, kind: Some("codex".into()), ..OscReport::default() });
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.silent, a.attention), ("done", true, false));

            // Turn 4 error raises an alert, then `working` clears it.
            d.osc_state(&mut p, psp("codex", "error", Some("API error")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.attention, a.message.as_deref()), ("error", true, Some("API error")));
            d.osc_state(&mut p, psp("codex", "running", None));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.attention, a.message.as_deref()), ("running", false, None));
        });
    }

    /// Any detected agent that emits its own OSC 7501 (`app` matches its kind) promotes to `osc`
    /// instead of trapping `blocked` without `working`/`idle`; unnamed or subprocess OSC 7501
    /// `blocked` on a detected agent clears when its matching `working`/`idle`/`clear` arrives.
    #[test]
    fn any_detected_agent_speaking_osc_7501_promotes_and_unblocks_cleanly() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());

            // Detected Gemini speaking its own OSC 7501: blocked -> working clears attention.
            let mut p = test_pane();
            p.agent = Some(Agent::blank("gemini", "running", "detected"));
            d.osc_state(&mut p, psp("gemini", "waiting", Some("Allow write?")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.attention), ("osc", "gemini", "waiting", true));
            d.osc_state(&mut p, psp("gemini", "running", None));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.attention), ("osc", "running", false));

            // Detected unhooked Claude emitting `done` on startup before any `working` rests as idle.
            let mut p = test_pane();
            p.agent = Some(Agent::blank("claude", "starting", "detected"));
            d.osc_state(&mut p, psp("claude", "done", Some("Ready")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.silent, a.attention), ("osc", "claude", "done", true, false));

            // Subprocess / unnamed OSC 7501 `blocked` on a detected agent clears on `working` or `idle`,
            // even if `detect_agent` flipped state to guessed `running` in between.
            let mut p = test_pane();
            p.agent = Some(Agent::blank("aider", "running", "detected"));
            d.osc_state(&mut p, psp("terraform", "waiting", Some("Apply plan?")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.attention, a.osc_blocked), ("detected", "waiting", true, true));
            // Simulate `detect_agent` guessing `running` while still `osc_blocked`.
            let mut guessed = a;
            guessed.state = "running".into();
            guessed.guess = true;
            d.set_agent(&mut p, Some(guessed));
            assert!(p.agent.as_ref().unwrap().attention);
            // Subprocess reports `idle`: clears `osc_blocked` and `attention`.
            d.osc_state(&mut p, OscReport { state: "done", silent: true, exit_clears: true, kind: Some("terraform".into()), ..OscReport::default() });
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.attention, a.osc_blocked, a.message.as_deref()), ("detected", false, false, None));
        });
    }

    /// agy prints an OSC 9 next to its OSC 7501 state: no second alert, and its text does not
    /// replace the state's. Any other program's notification is taken as before.
    #[test]
    fn a_notification_is_ignored_for_an_antigravity_osc_agent_and_taken_for_another() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            let before = p.agent.clone().unwrap();
            assert_eq!((before.source, before.kind.as_str(), before.state.as_str()), ("osc", "antigravity", "running"));
            d.osc_state(&mut p, notification("Antigravity: needs your attention"));
            assert!(p.agent.as_ref() == Some(&before), "running, no alert");
            assert_eq!(p.osc.dropped, 0, "ignored, not rate-limited");

            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Allow `npm test`?")));
            let waiting = p.agent.clone().unwrap();
            assert!(waiting.attention);
            d.osc_state(&mut p, notification("Antigravity: needs your attention"));
            assert!(p.agent.as_ref() == Some(&waiting), "the state's text stands");

            // Seen by the user while agy still runs: its notification is still not news.
            let mut seen = waiting.clone();
            seen.seen = true;
            seen.attention = false;
            p.agent = Some(seen.clone());
            d.osc_state(&mut p, notification("Antigravity: needs your attention"));
            assert!(p.agent.as_ref() == Some(&seen));

            // Another program's status: its notification is taken.
            let mut p = test_pane();
            d.osc_state(&mut p, psp("mytool", "running", None));
            d.osc_state(&mut p, notification("Build finished"));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.message.as_deref()), ("osc", "mytool", "waiting", Some("Build finished")));
            assert!(a.attention);
            // And in a pane with no agent at all.
            let mut p = test_pane();
            d.osc_state(&mut p, notification("Build finished"));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.attention), ("osc", "other", "waiting", true));
        });
    }

    /// The rise bucket holds 3. A fourth OSC 7501 state in a row is not lost: it is held, and
    /// applied when the bucket refills. A notification over the limit is still dropped whole.
    #[test]
    fn a_state_report_the_rise_bucket_refused_is_applied_after_the_refill() {
        // Only this test reads the refill time with rises refused.
        std::env::set_var("CLOTHOD_TEST_OSC_REFILL_MS", "600");
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let spend = |p: &mut Pane| {
                for i in 0..OSC_RISES {
                    d.osc_state(p, psp("antigravity", "waiting", Some(&format!("Question {i}"))));
                    assert!(p.agent.as_ref().unwrap().attention, "rise {i}");
                    d.osc_state(p, psp("antigravity", "running", None));
                    assert!(!p.agent.as_ref().unwrap().attention);
                }
            };
            let mut p = test_pane();
            spend(&mut p);
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.attention), ("running", false), "refused for now");
            assert_eq!(p.osc.held.as_ref().map(|r| (r.state, r.message.as_deref())), Some(("done", Some("All done"))));
            assert_eq!(p.osc.dropped, 1);
            // Tried again every second: still refused, and counted once.
            d.osc_tick(&mut p);
            d.osc_tick(&mut p);
            assert_eq!(p.agent.as_ref().unwrap().state, "running");
            assert!(p.osc.held.is_some());
            assert_eq!(p.osc.dropped, 1);
            // A newer refused report replaces it.
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 4")));
            assert_eq!(p.osc.held.as_ref().map(|r| (r.state, r.message.as_deref())), Some(("waiting", Some("Question 4"))));
            assert_eq!(p.osc.dropped, 2);
            assert_eq!(p.agent.as_ref().unwrap().state, "running");

            std::thread::sleep(Duration::from_millis(700));
            d.osc_tick(&mut p);
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.message.as_deref()), ("osc", "antigravity", "waiting", Some("Question 4")));
            assert!(a.attention);
            assert!(p.osc.held.is_none());

            // A held report gives way to a newer one that is applied, and to the program saying
            // again what the pane shows.
            let mut p = test_pane();
            spend(&mut p);
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 4")));
            assert!(p.osc.held.is_some());
            d.osc_state(&mut p, psp("antigravity", "running", None));
            assert!(p.osc.held.is_none(), "it works again: the question is over");
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 5")));
            assert!(p.osc.held.is_some());
            d.osc_state(&mut p, OscReport { clear: true, kind: Some("antigravity".into()), ..OscReport::default() });
            assert!(p.osc.held.is_none() && p.agent.is_none());

            // A notification over the limit is dropped whole, as before.
            let mut p = test_pane();
            for i in 0..OSC_RISES {
                d.osc_state(&mut p, notification(&format!("Note {i}")));
                assert!(p.agent.as_ref().unwrap().attention);
                d.set_agent(&mut p, None);
            }
            d.osc_state(&mut p, notification("Note 4"));
            assert!(p.agent.is_none() && p.osc.held.is_none());
            assert_eq!(p.osc.dropped, 1);

            // A hook-reported antigravity agent's refused `blocked` is held the same way, and a
            // `working` after it drops it.
            let mut p = test_pane();
            d.set_agent(&mut p, Some(Agent::blank("antigravity", "running", "hook")));
            for i in 0..OSC_RISES {
                d.osc_state(&mut p, psp("antigravity", "waiting", Some(&format!("Question {i}"))));
                assert!(p.agent.as_ref().unwrap().attention, "rise {i}");
                d.osc_state(&mut p, psp("antigravity", "running", None));
            }
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 4")));
            assert_eq!(p.agent.as_ref().unwrap().state, "running");
            assert!(p.osc.held.is_some());
            assert_eq!(p.osc.dropped, 1);
            d.osc_tick(&mut p);
            assert_eq!(p.osc.dropped, 1);
            d.osc_state(&mut p, psp("antigravity", "running", None));
            assert!(p.osc.held.is_none());
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 5")));
            std::thread::sleep(Duration::from_millis(700));
            d.osc_tick(&mut p);
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.message.as_deref(), a.attention, a.osc_blocked), ("hook", "waiting", Some("Question 5"), true, true));

            // A hook report after a held `blocked` drops it: the hooks moved on, and the old
            // question is not raised over the turn's end.
            let mut p = test_pane();
            d.set_agent(&mut p, Some(Agent::blank("antigravity", "running", "hook")));
            for i in 0..OSC_RISES {
                d.osc_state(&mut p, psp("antigravity", "waiting", Some(&format!("Question {i}"))));
                d.osc_state(&mut p, psp("antigravity", "running", None));
            }
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 4")));
            assert!(p.osc.held.is_some());
            let id = p.id;
            let p = Arc::new(Mutex::new(p));
            d.panes.lock().unwrap().insert(id, p.clone());
            assert!(d.agent_report_with_turn(&json!({"pane": id, "state": "done", "kind": "antigravity", "message": "All done"}), None).is_ok());
            let mut p = p.lock().unwrap();
            assert!(p.osc.held.is_none());
            std::thread::sleep(Duration::from_millis(700));
            d.osc_tick(&mut p);
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.message.as_deref()), ("hook", "done", Some("All done")));
        });
    }

    /// An OSC 7501 `idle` naming its program.
    fn idle(app: &str) -> OscReport {
        OscReport { state: "done", silent: true, exit_clears: true, kind: Some(app.into()), ..OscReport::default() }
    }

    /// The pane's agent with its attention raised, as after the settle time.
    fn raise(p: &mut Pane) -> Agent {
        let mut a = p.agent.clone().unwrap();
        (a.attention, a.settling, a.attention_id, a.tier, a.needs_user) = (true, false, Some(99), AlertTier::Review, Some(false));
        p.agent = Some(a.clone());
        a
    }

    /// A process group that is gone (`alive: false`), or one that runs until the child is killed.
    fn group(alive: bool) -> (std::process::Child, Owner) {
        use std::os::unix::process::CommandExt;
        let mut child = std::process::Command::new(if alive { "sleep" } else { "true" }).args(alive.then_some("30")).process_group(0).spawn().unwrap();
        if !alive {
            child.wait().unwrap();
        }
        let owner = Owner::Group(child.id());
        (child, owner)
    }

    /// agy at startup: `blocked` ("Trust this folder?"), the user answers, `idle`. The wait was
    /// the program's own, and its idle ends it: no "done" is left to resolve.
    #[test]
    fn idle_ends_the_programs_own_wait_and_clears_attention() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Trust this folder?")));
            let a = p.agent.clone().unwrap();
            assert!(a.attention && a.attention_id.is_some() && a.exit_clears);
            d.osc_state(&mut p, idle("antigravity"));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.silent, a.attention, a.attention_id, a.message.as_deref()), ("osc", "done", true, false, None, None));
            assert_eq!(a.tier, AlertTier::Passive);
            assert_eq!(a.json()["idle"], true);

            // The same on a hook-reported antigravity: it stays the hook's agent, at rest.
            let mut p = test_pane();
            let mut hook = Agent::blank("antigravity", "starting", "hook");
            hook.session = Some("abc".into());
            d.set_agent(&mut p, Some(hook));
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Trust this folder?")));
            assert!(p.agent.as_ref().is_some_and(|a| a.attention && a.osc_blocked));
            d.osc_state(&mut p, idle("antigravity"));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.silent, a.osc_blocked, a.message.as_deref()), ("hook", "done", true, false, None));
            assert!(!a.attention && !a.settling && !a.message_from_output && !a.pane_bound);
            assert_eq!((a.attention_id, a.needs_user, a.session.as_deref()), (None, Some(false), Some("abc")));
            // A second idle, and one while it does not wait on its own `blocked`, change nothing.
            d.osc_state(&mut p, idle("antigravity"));
            assert!(p.agent.as_ref() == Some(&a));
            // Another prompt of its own before any hook fires ("Sign in required"): a real wait
            // again, which rises anew and is no longer idle. Its idle then rests it once more.
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Sign in required")));
            let b = p.agent.clone().unwrap();
            assert_eq!((b.source, b.state.as_str(), b.silent, b.osc_blocked, b.message.as_deref()), ("hook", "waiting", false, true, Some("Sign in required")));
            assert!(b.attention && b.attention_id.is_some() && b.tier != AlertTier::Passive);
            assert_eq!((b.json().get("idle"), b.saved().get("silent"), b.session.as_deref()), (None, None, Some("abc")));
            d.osc_state(&mut p, idle("antigravity"));
            let c = p.agent.clone().unwrap();
            assert_eq!((c.state.as_str(), c.silent, c.attention, c.attention_id), ("done", true, false, None));
            assert_eq!(c.json()["idle"], true);
            let mut waiting = Agent::blank("antigravity", "waiting", "hook");
            waiting.attention = true;
            let mut p = test_pane();
            d.set_agent(&mut p, Some(waiting));
            let before = p.agent.clone();
            d.osc_state(&mut p, idle("antigravity"));
            assert!(p.agent == before, "a wait its hook reported is not the output's to end");
        });
    }

    /// agy rang the bell before its first report, and detection read the redraw after it as
    /// work: its own `idle` then stands, and an idle agent never keeps that attention.
    #[test]
    fn idle_taking_over_from_detection_leaves_no_attention() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            for (state, guess) in [("waiting", false), ("running", true)] {
                let mut p = test_pane();
                let mut det = Agent::blank("antigravity", state, "detected");
                (det.attention, det.attention_id, det.guess, det.tier) = (true, Some(5), guess, AlertTier::Action);
                p.agent = Some(det);
                d.osc_state(&mut p, idle("antigravity"));
                let a = p.agent.clone().unwrap();
                assert_eq!((a.source, a.state.as_str(), a.silent, a.attention, a.attention_id), ("osc", "done", true, false, None), "{state}");
                assert_eq!(a.json()["idle"], true);
            }
        });
    }

    /// Typing in the pane makes agy say `idle`: an alert the user has not seen keeps its state,
    /// its text and its attention. A `done` that still settles is cancelled, with a log line.
    #[test]
    fn idle_never_touches_a_raised_alert_and_cancels_a_settling_done() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let _guard = rt.enter();
        let dir = tempfile::tempdir().unwrap();
        let d = test_daemon(dir.path());
        // A raised done.
        let mut p = test_pane();
        d.osc_state(&mut p, psp("antigravity", "running", None));
        d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
        let done = raise(&mut p);
        d.osc_state(&mut p, idle("antigravity"));
        assert!(p.agent.as_ref() == Some(&done), "state, message, summary and attention stay");
        assert_eq!(done.summary().as_deref(), Some("All done"));
        // A raised error.
        let mut p = test_pane();
        d.osc_state(&mut p, psp("antigravity", "error", Some("It broke")));
        let error = p.agent.clone().unwrap();
        assert!(error.attention);
        d.osc_state(&mut p, idle("antigravity"));
        assert!(p.agent.as_ref() == Some(&error));
        // A notification's wait is not the program's own `blocked`.
        let mut p = test_pane();
        d.osc_state(&mut p, psp("mytool", "running", None));
        d.osc_state(&mut p, notification("Build finished"));
        let note = p.agent.clone().unwrap();
        assert!(note.attention && !note.exit_clears);
        d.osc_state(&mut p, idle("mytool"));
        assert!(p.agent.as_ref() == Some(&note));
        // Idle is still the program's newest word over a report a limit holds.
        p.osc.held = Some(psp("mytool", "running", None));
        d.osc_state(&mut p, idle("mytool"));
        assert!(p.osc.held.is_none() && p.agent.as_ref() == Some(&note));

        // A settling done: the settle is cancelled, and nothing rises.
        let mut p = test_pane();
        d.osc_state(&mut p, psp("antigravity", "running", None));
        d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
        assert!(p.agent.as_ref().is_some_and(|a| a.settling && !a.attention));
        d.osc_state(&mut p, idle("antigravity"));
        let a = p.agent.clone().unwrap();
        assert_eq!((a.state.as_str(), a.silent, a.settling, a.attention, a.message.as_deref()), ("done", true, false, false, None));
        let log = rt.block_on(d.push.request("push.log", &json!({}))).ok().unwrap();
        let last = log["entries"].as_array().unwrap().last().cloned().unwrap();
        assert_eq!((last["decision"].as_str(), last["reason"].as_str(), last["pane"].as_u64()), (Some("dropped"), Some("settled away"), Some(7)));
    }

    /// agy prints `done` where it means "ready": a `done` with no `working` before it in that
    /// agent's life ended nothing, and is idle. After work it is a turn's end.
    #[test]
    fn a_first_done_without_work_is_idle_and_a_done_after_work_settles() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "done", Some("Ready")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.message.as_deref()), ("osc", "antigravity", "done", None));
            assert!(a.silent && a.exit_clears && !a.attention && !a.settling && !a.worked);
            assert_eq!(p.osc.rises, OSC_RISES, "no rise spent");
            // Again, and after a `blocked`: still no work.
            d.osc_state(&mut p, psp("antigravity", "done", Some("Ready")));
            assert!(p.agent.as_ref() == Some(&a));
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Sign in required")));
            assert!(p.agent.as_ref().unwrap().attention, "blocked rises as before");
            d.osc_state(&mut p, psp("antigravity", "done", None));
            let a = p.agent.clone().unwrap();
            assert!(a.silent && !a.attention && !a.worked);

            // `working`, then `done`: a turn's end, which settles.
            d.osc_state(&mut p, psp("antigravity", "running", None));
            assert!(p.agent.as_ref().unwrap().worked);
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.silent, a.settling, a.message.as_deref()), ("done", false, true, Some("All done")));
            assert!(a.worked && !a.exit_clears);
            // The flag is the agent's: idle, then `done` with other text, is a turn's end again.
            d.osc_state(&mut p, idle("antigravity"));
            d.osc_state(&mut p, psp("antigravity", "done", Some("More done")));
            assert!(p.agent.as_ref().is_some_and(|a| !a.silent && a.settling));

            // An error with no work before it is unchanged.
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "error", Some("It broke")));
            assert!(p.agent.as_ref().is_some_and(|a| a.state == "error" && a.attention && !a.silent));

            // A `working` the flip limit holds, replaced by `done`: it worked.
            let mut p = test_pane();
            p.osc.flips = (0..OSC_FLIPS).map(|_| Instant::now()).collect();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            assert!(p.agent.is_none() && p.osc.held.as_ref().is_some_and(|r| r.state == "running"));
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.silent, a.settling, a.worked), ("done", false, true, true));
            assert!(p.osc.held.is_none());

            // A `done` the rise bucket holds was judged when it arrived.
            let mut p = test_pane();
            p.osc.flips = (0..OSC_FLIPS).map(|_| Instant::now()).collect();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            (p.osc.rises, p.osc.refilled) = (0, Instant::now());
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            let held = p.osc.held.clone().unwrap();
            assert_eq!((held.state, held.silent), ("done", false));
            p.osc.held = None;
            p.osc.rises = 1;
            d.osc_state(&mut p, held);
            assert!(p.agent.as_ref().is_some_and(|a| a.state == "done" && !a.silent && a.worked));

            // The flag carries over the agent the user has seen.
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            let mut seen = p.agent.clone().unwrap();
            (seen.seen, seen.settling) = (true, false);
            p.agent = Some(seen.clone());
            d.osc_state(&mut p, psp("antigravity", "done", Some("Done again")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.silent, a.settling, a.worked, a.seen, a.message.as_deref()), (false, true, true, false, Some("Done again")));
            // A seen agent that never worked leaves none.
            seen.worked = false;
            p.agent = Some(seen);
            d.osc_state(&mut p, psp("antigravity", "done", Some("Done again")));
            assert!(p.agent.as_ref().is_some_and(|a| a.silent && !a.worked && !a.seen));

            // A detected agent of that kind taken over while it works (not by a guess).
            for (guess, silent) in [(false, false), (true, true)] {
                let mut p = test_pane();
                let mut det = Agent::blank("antigravity", "running", "detected");
                det.guess = guess;
                p.agent = Some(det);
                d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
                let a = p.agent.clone().unwrap();
                assert_eq!((a.source, a.state.as_str(), a.silent, a.worked), ("osc", "done", silent, !silent), "guess={guess}");
            }
        });
    }

    /// The rule above is Antigravity's (`kinds::speaks_psp`). Any other program's first `done`,
    /// named or not, is its report: it settles to rise once, as in 0.1.38.
    #[test]
    fn a_first_done_from_any_other_program_is_a_done() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            for app in [Some("build"), None] {
                let mut p = test_pane();
                d.osc_state(&mut p, OscReport { state: "done", message: Some("Build finished".into()), kind: app.map(String::from), ..OscReport::default() });
                let a = p.agent.clone().unwrap();
                assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.message.as_deref()), ("osc", app.unwrap_or("other"), "done", Some("Build finished")), "{app:?}");
                assert!(!a.silent && a.settling && !a.exit_clears && !a.attention, "{app:?}: it settles, to rise");
                assert_eq!(p.osc.rises, OSC_RISES - 1, "{app:?}: one rise spent");
                // The same again is no news; its idle after that cancels the settle as ever.
                d.osc_state(&mut p, OscReport { state: "done", message: Some("Build finished".into()), kind: app.map(String::from), ..OscReport::default() });
                assert!(p.agent.as_ref() == Some(&a), "{app:?}");
                assert_eq!(p.osc.rises, OSC_RISES - 1, "{app:?}");
            }
            // After an idle of its own, and after the user has seen an earlier one: still a done.
            let mut p = test_pane();
            d.osc_state(&mut p, idle("build"));
            assert!(p.agent.as_ref().is_some_and(|a| a.silent && !a.worked));
            d.osc_state(&mut p, psp("build", "done", Some("Build finished")));
            assert!(p.agent.as_ref().is_some_and(|a| !a.silent && a.settling));
            let mut seen = p.agent.clone().unwrap();
            (seen.seen, seen.settling, seen.worked) = (true, false, false);
            p.agent = Some(seen);
            d.osc_state(&mut p, OscReport { state: "done", message: Some("Again".into()), ..OscReport::default() });
            assert!(p.agent.as_ref().is_some_and(|a| !a.silent && a.settling && !a.seen));
            // A report with no name in Antigravity's pane is Antigravity's: at rest.
            let mut p = test_pane();
            d.osc_state(&mut p, idle("antigravity"));
            d.osc_state(&mut p, OscReport { state: "done", message: Some("Ready".into()), ..OscReport::default() });
            assert!(p.agent.as_ref().is_some_and(|a| a.kind == "antigravity" && a.silent && !a.settling));
        });
    }

    /// A hooked agent's `idle` ends the turn its `blocked` came in: the prompt and the tool go,
    /// the open turn is closed as a passive `done`, and nothing rises.
    #[test]
    fn a_hooked_agents_idle_closes_the_turn() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let p = Arc::new(Mutex::new(test_pane()));
            d.panes.lock().unwrap().insert(7, p.clone());
            assert!(d.agent_report_with_turn(&json!({"pane": 7, "state": "running", "kind": "antigravity", "prompt": "install the deps", "session": "s1"}), None).is_ok());
            assert!(d.agent_report_with_turn(&json!({"pane": 7, "state": "running", "kind": "antigravity", "tool": "run_command", "tool_input": "touch x", "tool_event": "pre"}), None).is_ok());
            let mut p = p.lock().unwrap();
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Approve Bash: touch x")));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.state.as_str(), a.prompt.as_deref(), a.tool.as_deref(), a.tool_input.as_deref()), ("waiting", Some("install the deps"), Some("run_command"), Some("touch x")));
            let (open, started) = (p.turns.active.as_ref().map(|t| t.turn_id).unwrap(), a.turn_started);
            assert_eq!(p.turns.len(), 0);
            d.osc_state(&mut p, idle("antigravity"));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.silent, a.attention, a.settling), ("hook", "done", true, false, false));
            assert_eq!((a.prompt, a.tool, a.tool_input, a.message), (None, None, None, None));
            assert_eq!((a.last_turn_id, a.turn_started), (Some(open), started));
            assert!(p.turns.active.is_none(), "the turn is closed");
            let t = p.turns.last_finalized().cloned().unwrap();
            assert_eq!((t.turn_id, t.state.as_str(), t.tier, t.prompt.as_deref(), t.session.as_deref(), t.summary), (open, "done", AlertTier::Passive, Some("install the deps"), Some("s1"), None));
            assert!(t.ended_at.is_some() && t.tools.len() == 1 && t.tools[0].name == "run_command", "{:?}", t.tools);
            // The next prompt is a new turn.
            drop(p);
            assert!(d.agent_report_with_turn(&json!({"pane": 7, "state": "running", "kind": "antigravity", "prompt": "again"}), None).is_ok());
            let p = d.panes.lock().unwrap().get(&7).cloned().unwrap();
            let p = p.lock().unwrap();
            assert!(p.turns.active.as_ref().is_some_and(|t| t.turn_id != open && t.prompt.as_deref() == Some("again")));
            assert_eq!(p.turns.len(), 1);
        });
    }

    /// What a restart must keep: a hooked agent's own `blocked` (so `working` still ends it), a
    /// hooked agent at rest, and that an `osc` agent has worked.
    #[test]
    fn a_restart_keeps_osc_blocked_worked_and_a_hook_agents_idle() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();
            d.set_agent(&mut p, Some(Agent::blank("antigravity", "running", "hook")));
            assert_eq!(p.agent.as_ref().unwrap().saved().get("osc_blocked"), None, "left out when false");
            assert_eq!(p.agent.as_ref().unwrap().saved().get("silent"), None);
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Allow `npm test`?")));
            let stored = p.agent.as_ref().unwrap().saved();
            assert_eq!(stored["osc_blocked"], true);
            let back = Agent::from_saved(&stored).unwrap();
            assert!(back.osc_blocked && back.attention && back.message_from_output && !back.pane_bound);

            // As 0.1.38 stored it (no `osc_blocked`, none of the new keys): inferred.
            let mut old = stored.clone();
            for k in ["osc_blocked", "plain_text", "idle"] {
                old.as_object_mut().unwrap().remove(k);
            }
            let inferred = Agent::from_saved(&old).unwrap();
            assert!(inferred.osc_blocked);
            // Not for another kind, a wait a hook reported, or a script's report under that name.
            let not = |f: &dyn Fn(&mut Value)| {
                let mut v = old.clone();
                f(&mut v);
                !Agent::from_saved(&v).unwrap().osc_blocked
            };
            assert!(not(&|v| v["kind"] = json!("claude")));
            assert!(not(&|v| v["message_from_output"] = json!(false)));
            assert!(not(&|v| v["state"] = json!("done")));
            assert!(not(&|v| v["pane_bound"] = json!(true)));

            // After the restart its `working` ends the wait, and so does its `idle`.
            for (report, state) in [(psp("antigravity", "running", None), "running"), (idle("antigravity"), "done")] {
                let mut p = test_pane();
                p.agent = Some(inferred.clone());
                d.osc_state(&mut p, report);
                let a = p.agent.clone().unwrap();
                assert_eq!((a.source, a.state.as_str(), a.attention, a.attention_id, a.osc_blocked, a.message.as_deref()), ("hook", state, false, None, false, None));
            }

            // A hooked agent at rest stays at rest.
            let mut p = test_pane();
            p.agent = Some(inferred.clone());
            d.osc_state(&mut p, idle("antigravity"));
            let stored = p.agent.as_ref().unwrap().saved();
            assert_eq!((&stored["silent"], &stored["idle"], stored.get("pane_bound")), (&json!(true), &json!(true), None));
            let back = Agent::from_saved(&stored).unwrap();
            assert_eq!((back.source, back.state.as_str(), back.silent, back.attention, back.tier), ("hook", "done", true, false, AlertTier::Passive));
            // The wire keys are for clients: only `silent` and `message_from_output` are read.
            let wire = json!({"kind": "antigravity", "state": "done", "source": "hook", "message": "x", "since": 1.0, "attention": false, "pid": 1, "idle": true, "plain_text": true});
            let a = Agent::from_saved(&wire).unwrap();
            assert!(!a.silent && !a.message_from_output && !a.untrusted_text());

            // An `osc` agent that worked: stored, and inferred from a stored `running`.
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "done", None));
            let rest = p.agent.as_ref().unwrap().saved();
            assert_eq!((&rest["worked"], &rest["silent"]), (&json!(false), &json!(true)), "stored when false too");
            assert!(!Agent::from_saved(&rest).unwrap().worked);
            d.osc_state(&mut p, psp("antigravity", "running", None));
            let mut stored = p.agent.as_ref().unwrap().saved();
            assert_eq!(stored["worked"], true);
            assert!(Agent::from_saved(&stored).unwrap().worked);
            stored.as_object_mut().unwrap().remove("worked");
            let back = Agent::from_saved(&stored).unwrap();
            assert!(back.worked && back.source == "osc");
            d.osc_state(&mut p, idle("antigravity"));
            let back = Agent::from_saved(&p.agent.as_ref().unwrap().saved()).unwrap();
            assert!(back.worked && back.silent);
            let mut p = test_pane();
            p.agent = Some(back);
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            assert!(p.agent.as_ref().is_some_and(|a| !a.silent && a.settling), "a turn's end after the restart");

            // As 0.1.38 stored an `osc` agent (no `worked`): what it left in the middle of a
            // turn, or as a turn's end raised or settling, has worked. The stored key decides
            // whenever it is there.
            let old = |state: &str, f: &dyn Fn(&mut Value)| {
                let mut v = json!({"kind": "antigravity", "state": state, "source": "osc", "pane_bound": true, "since": 1.0, "attention": false, "pid": 1});
                f(&mut v);
                Agent::from_saved(&v).unwrap()
            };
            assert!(old("running", &|_| ()).worked);
            assert!(old("waiting", &|v| v["attention"] = json!(true)).worked, "blocked in the middle of a turn");
            assert!(old("done", &|v| v["attention"] = json!(true)).worked, "a raised turn's end");
            assert!(old("done", &|v| v["settling"] = json!(true)).worked, "a settling turn's end");
            assert!(!old("done", &|v| v["silent"] = json!(true)).worked, "idle");
            assert!(!old("done", &|_| ()).worked, "a done the user has seen");
            assert!(!old("error", &|v| v["attention"] = json!(true)).worked);
            assert!(!old("waiting", &|v| v["worked"] = json!(false)).worked, "0.1.39 said it had not");
            assert!(!old("running", &|v| v["source"] = json!("hook")).worked, "only an osc agent");
            // So the first `done` after the upgrade is a turn's end, not idle.
            let mut p = test_pane();
            p.agent = Some(old("waiting", &|v| v["attention"] = json!(true)));
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            assert!(p.agent.as_ref().is_some_and(|a| !a.silent && a.message.as_deref() == Some("All done")), "a turn's end after the upgrade");
        });
    }

    /// agy started without its hooks' agent yet: its `blocked` is held by the rise limit, then
    /// its hooks report. The held question is older than that report, whoever the pane's agent
    /// was.
    #[test]
    fn a_hook_report_drops_a_blocked_held_for_the_osc_agent_it_replaces() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            (p.osc.rises, p.osc.refilled) = (0, Instant::now());
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 4")));
            assert!(p.osc.held.as_ref().is_some_and(|r| r.state == "waiting"));
            assert_eq!(p.agent.as_ref().map(|a| (a.source, a.state.as_str())), Some(("osc", "running")));
            let id = p.id;
            let p = Arc::new(Mutex::new(p));
            d.panes.lock().unwrap().insert(id, p.clone());
            assert!(d.agent_report_with_turn(&json!({"pane": id, "state": "running", "kind": "antigravity"}), None).is_ok());
            let mut p = p.lock().unwrap();
            assert!(p.osc.held.is_none());
            p.osc.rises = OSC_RISES;
            d.osc_tick(&mut p);
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.state.as_str(), a.attention, a.message.as_deref()), ("hook", "running", false, None));

            // A script's report (pane-bound, another kind) is not its hooks: the held one stays.
            drop(p);
            let mut p = test_pane();
            p.id = 8;
            d.osc_state(&mut p, psp("antigravity", "running", None));
            (p.osc.rises, p.osc.refilled) = (0, Instant::now());
            d.osc_state(&mut p, psp("antigravity", "waiting", Some("Question 4")));
            let p = Arc::new(Mutex::new(p));
            d.panes.lock().unwrap().insert(8, p.clone());
            assert!(d.agent_report_with_turn(&json!({"pane": 8, "state": "running", "kind": "deploy"}), None).is_ok());
            assert!(p.lock().unwrap().osc.held.is_some());
        });
    }

    /// The notification rule holds only while agy runs. Once it is gone, the `done` it left is
    /// over, and another program's notification is that program's: a new agent, not Antigravity.
    #[test]
    fn a_notification_after_the_antigravity_program_is_gone_makes_a_new_agent() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            // Its program runs (a live process group): ignored, raised done or not.
            let (mut child, owner) = group(true);
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            p.agent.as_mut().unwrap().set_owner(owner);
            let done = raise(&mut p);
            d.osc_state(&mut p, notification("Antigravity: task finished"));
            assert!(p.agent.as_ref() == Some(&done));
            assert_eq!(p.osc.dropped, 0);
            let _ = child.kill();
            let _ = child.wait();

            // Gone, with the done not acknowledged.
            let (_, owner) = group(false);
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            p.agent.as_mut().unwrap().set_owner(owner);
            let done = raise(&mut p);
            let rises = p.osc.rises;
            d.osc_state(&mut p, notification("Build finished"));
            let a = p.agent.clone().unwrap();
            assert_eq!((a.source, a.kind.as_str(), a.state.as_str(), a.message.as_deref()), ("osc", "other", "waiting", Some("Build finished")));
            assert!(a.attention && !a.exit_clears && !a.seen && !a.worked && a.pane_bound);
            assert_ne!(a.attention_id, done.attention_id, "a rise of its own");
            assert_ne!(a.owner(), owner, "not the program that is gone");
            assert_eq!(p.osc.rises, rises - 1, "one rise from the bucket");

            // With the bucket empty the notification is dropped whole, and the done stays.
            let mut p = test_pane();
            d.osc_state(&mut p, psp("antigravity", "running", None));
            d.osc_state(&mut p, psp("antigravity", "done", Some("All done")));
            p.agent.as_mut().unwrap().set_owner(owner);
            let done = raise(&mut p);
            (p.osc.rises, p.osc.refilled) = (0, Instant::now());
            d.osc_state(&mut p, notification("Build finished"));
            assert!(p.agent.as_ref() == Some(&done) && p.osc.held.is_none());
            assert_eq!(p.osc.dropped, 1);
        });
    }

    /// The two flags clients read, each left out when false.
    #[test]
    fn agent_json_has_idle_and_plain_text_only_when_true() {
        let hook = Agent::blank("claude", "done", "hook");
        assert_eq!((hook.json().get("idle"), hook.json().get("plain_text")), (None, None));
        let mut rests = Agent::blank("antigravity", "done", "hook");
        rests.silent = true;
        assert_eq!((rests.json().get("idle"), rests.json().get("plain_text")), (Some(&json!(true)), None));
        // Every `osc` agent's text is the pane's output.
        let osc = Agent::blank("other", "waiting", "osc");
        assert_eq!((osc.json().get("idle"), osc.json().get("plain_text")), (None, Some(&json!(true))));
        // So is a hook or detected agent's message that came from output.
        for source in ["hook", "detected"] {
            let mut a = Agent::blank("antigravity", "waiting", source);
            assert_eq!(a.json().get("plain_text"), None);
            a.message_from_output = true;
            assert_eq!(a.json()["plain_text"], true);
        }
        let mut both = Agent::blank("antigravity", "done", "osc");
        both.silent = true;
        assert_eq!((&both.json()["idle"], &both.json()["plain_text"], &both.json()["state"]), (&json!(true), &json!(true), &json!("done")));
    }

    /// A hooked Antigravity agent asking one question with `options` options.
    fn asking(options: usize, multi_select: bool) -> Agent {
        let mut a = Agent::blank("antigravity", "running", "hook");
        a.tool = Some("ask_question".into());
        a.questions = vec![crate::agents::AgentQuestion {
            question: "Which?".into(),
            header: None,
            multi_select,
            options: (1..=options).map(|i| crate::agents::QuestionOption { label: format!("Option {i}"), description: None }).collect(),
        }];
        a.question = Some(held("t1", 1, options, &[]));
        a
    }

    /// A held question nothing was answered or shown of, with these `steps` as `(options, multi)`.
    fn held(id: &str, count: usize, options: usize, steps: &[(usize, bool)]) -> PendingQuestion {
        PendingQuestion { id: id.into(), count, options, steps: steps.iter().map(|&(options, multi)| Step { options, multi }).collect(), answered: BTreeSet::new(), shown: None }
    }

    /// A hooked Antigravity agent waiting on its own `blocked` with a call of these questions,
    /// as `(options, multi)`, of which clients are listed the first `listed`.
    fn asking_steps(steps: &[(usize, bool)], listed: usize) -> Agent {
        let mut a = asking(steps[0].0, steps[0].1);
        (a.state, a.osc_blocked) = ("waiting".into(), true);
        a.questions = steps.iter().take(listed).map(|&(options, multi_select)| crate::agents::AgentQuestion {
            question: "Which?".into(),
            header: None,
            multi_select,
            options: (1..=options).map(|i| crate::agents::QuestionOption { label: format!("Option {i}"), description: None }).collect(),
        }).collect();
        a.question = Some(held("t1", steps.len(), steps[0].0, steps));
        a
    }

    /// Clients get `question` only while it can be answered: the agent waits on its own
    /// `blocked`, and no answer went out. The stored agent keeps it either way, with
    /// `answered`, so an upgrade during the wait changes nothing.
    #[test]
    fn question_is_offered_only_while_it_waits_unanswered_and_is_stored_throughout() {
        let mut a = asking(3, false);
        assert_eq!(a.json().get("question"), None, "before its blocked: {}", a.json());
        assert_eq!(a.saved()["question"], json!({"id": "t1", "count": 1, "options": 3, "answered": []}));
        a.state = "waiting".into();
        assert_eq!(a.json().get("question"), None, "a wait that is not its own blocked");
        a.osc_blocked = true;
        let step = |multi: bool, options: usize, answer: Value| json!({"index": 1, "multi": multi, "options": options, "answer": answer});
        assert_eq!(a.json()["question"], json!({"id": "t1", "answer": ["option", "text", "skip"], "options": 3, "count": 1, "step": step(false, 3, json!(["option", "text", "skip"]))}));
        assert!(a.json().get("choices").is_none());
        let back = Agent::from_saved(&a.saved()).unwrap();
        assert_eq!((back.question.clone(), back.osc_blocked), (a.question.clone(), true));
        assert_eq!(back.json()["question"], a.json()["question"]);
        // Answered: no longer offered, still stored.
        a.question.as_mut().unwrap().answered.insert(1);
        assert_eq!(a.json().get("question"), None);
        assert_eq!(a.saved()["question"]["answered"], json!([1]));
        assert_eq!(Agent::from_saved(&a.saved()).unwrap().question, a.question);
        // View only, reported without `steps` (0.1.40's hook): multi-select, and several
        // questions.
        let mut multi = asking(4, true);
        (multi.state, multi.osc_blocked) = ("waiting".into(), true);
        assert_eq!(multi.json()["question"], json!({"id": "t1", "answer": [], "options": 4, "count": 1, "step": step(true, 4, json!([]))}));
        let mut three = asking(3, false);
        (three.state, three.osc_blocked) = ("waiting".into(), true);
        three.question.as_mut().unwrap().count = 3;
        assert_eq!(three.json()["question"], json!({"id": "t1", "answer": [], "options": 3, "count": 3}));
        // The uncut count, past the listed options.
        let mut eleven = asking(11, false);
        (eleven.state, eleven.osc_blocked) = ("waiting".into(), true);
        assert_eq!(eleven.json()["question"], json!({"id": "t1", "answer": ["option", "skip"], "options": 11, "count": 1, "step": step(false, 11, json!(["option", "skip"]))}));
        // Never restored for another kind, a bad id, or what clients get (no `count`).
        let mut stored = a.saved();
        stored["kind"] = json!("claude");
        assert_eq!(Agent::from_saved(&stored).unwrap().question, None);
        let mut stored = a.saved();
        stored["question"]["id"] = json!("a b");
        assert_eq!(Agent::from_saved(&stored).unwrap().question, None);
        assert_eq!(Agent::from_saved(&asking(3, false).json()).unwrap().question, None);
        assert_eq!(Agent::blank("antigravity", "waiting", "hook").saved().get("question"), None);
    }

    /// `question.step` (feature `agent.answer.steps`): which question the screen shows and how
    /// that one can be answered, beside 0.1.40's `id`, `answer` and `options`, which stay as
    /// they were (so `answer` is empty for every call 0.1.40 only showed).
    #[test]
    fn question_step_says_what_the_shown_page_takes() {
        use crate::picker::Boxes;
        let q = |a: &Agent| a.json()["question"].clone();
        let shown = |a: &mut Agent, s: Option<(usize, Boxes)>| a.question.as_mut().unwrap().shown = s;
        // One single-select question: 0.1.40's three keys, to the byte, then the new ones.
        let mut one = asking_steps(&[(3, false)], 1);
        assert_eq!(q(&one).to_string(), r#"{"id":"t1","answer":["option","text","skip"],"options":3,"count":1,"step":{"index":1,"multi":false,"options":3,"answer":["option","text","skip"]}}"#);
        // The same once its page was read from the screen.
        let before = q(&one);
        shown(&mut one, Some((1, Boxes::None)));
        assert_eq!(q(&one), before);
        // A page with boxes is not the single-select page the report described.
        shown(&mut one, Some((1, Boxes::Clear)));
        assert_eq!(q(&one)["step"]["answer"], json!([]));
        assert_eq!(q(&one)["answer"], json!(["option", "text", "skip"]), "0.1.40's offer never reads the screen");
        // One multi-select question: nothing until its boxes were read.
        let mut multi = asking_steps(&[(4, true)], 1);
        assert_eq!(q(&multi), json!({"id": "t1", "answer": [], "options": 4, "count": 1, "step": {"index": 1, "multi": true, "options": 4, "answer": []}}));
        shown(&mut multi, Some((1, Boxes::Clear)));
        assert_eq!(q(&multi)["step"], json!({"index": 1, "multi": true, "options": 4, "answer": ["options", "skip"]}));
        assert_eq!(q(&multi)["answer"], json!([]));
        // Two questions with nothing shown: no step.
        let mut two = asking_steps(&[(3, false), (2, true)], 2);
        assert_eq!(q(&two), json!({"id": "t1", "answer": [], "options": 3, "count": 2}));
        shown(&mut two, Some((1, Boxes::None)));
        assert_eq!(q(&two), json!({"id": "t1", "answer": [], "options": 3, "count": 2, "step": {"index": 1, "multi": false, "options": 3, "answer": ["option", "text", "skip"]}}));
        // The multi-select second question, by its boxes.
        shown(&mut two, Some((2, Boxes::Clear)));
        assert_eq!(q(&two)["step"], json!({"index": 2, "multi": true, "options": 2, "answer": ["options", "skip"]}));
        for boxes in [Boxes::Checked, Boxes::Unclear] {
            shown(&mut two, Some((2, boxes)));
            assert_eq!(q(&two)["step"]["answer"], json!(["skip"]), "{boxes:?}");
        }
        shown(&mut two, Some((2, Boxes::None)));
        assert_eq!(q(&two)["step"]["answer"], json!([]));
        // Answered from here: view only, even when the user goes back to it. The call stays
        // offered for the whole wait, for its other questions.
        shown(&mut two, Some((1, Boxes::None)));
        two.question.as_mut().unwrap().answered.insert(1);
        assert_eq!(q(&two), json!({"id": "t1", "answer": [], "options": 3, "count": 2, "step": {"index": 1, "multi": false, "options": 3, "answer": []}}));
        shown(&mut two, Some((2, Boxes::Clear)));
        assert_eq!(q(&two)["step"]["answer"], json!(["options", "skip"]));
        two.question.as_mut().unwrap().answered.insert(2);
        assert_eq!(q(&two)["step"]["answer"], json!([]));
        assert_eq!(q(&two)["count"], 2);
        // Six questions of which clients are listed four: the fifth is the terminal's.
        let mut six = asking_steps(&[(2, false); 6], 4);
        shown(&mut six, Some((4, Boxes::None)));
        assert_eq!(q(&six)["step"], json!({"index": 4, "multi": false, "options": 2, "answer": ["option", "text", "skip"]}));
        shown(&mut six, Some((5, Boxes::None)));
        assert_eq!(q(&six), json!({"id": "t1", "answer": [], "options": 2, "count": 6, "step": {"index": 5, "multi": false, "options": 2, "answer": []}}));
        // Several questions reported without `steps`: the page is named, and view only.
        let mut bare = asking_steps(&[(3, false), (2, false)], 2);
        bare.question.as_mut().unwrap().steps.clear();
        shown(&mut bare, Some((2, Boxes::None)));
        assert_eq!(q(&bare)["step"], json!({"index": 2, "multi": false, "options": 2, "answer": []}));
        // Never before its own `blocked`, as before.
        two.osc_blocked = false;
        assert_eq!(two.json().get("question"), None);
    }

    /// The stored question keeps `steps` and which questions were answered, never what the
    /// screen showed. What 0.1.40 stored still parses: its one answered flag is question 1,
    /// and without `steps` only a call of one single-select question is answered.
    #[test]
    fn stored_question_keeps_steps_and_answers_and_reads_what_0_1_40_stored() {
        use crate::picker::Boxes;
        let mut a = asking_steps(&[(3, false), (2, true)], 2);
        a.question.as_mut().unwrap().answered.insert(1);
        a.question.as_mut().unwrap().shown = Some((2, Boxes::Clear));
        let stored = a.saved();
        assert_eq!(stored["question"], json!({"id": "t1", "count": 2, "options": 3, "answered": [1], "steps": [{"options": 3, "multi": false}, {"options": 2, "multi": true}]}));
        let back = Agent::from_saved(&stored).unwrap();
        assert_eq!(back.question, Some(PendingQuestion { answered: BTreeSet::from([1]), ..held("t1", 2, 3, &[(3, false), (2, true)]) }));
        assert_eq!(back.saved()["question"], stored["question"]);
        assert_eq!(back.json()["question"], json!({"id": "t1", "answer": [], "options": 3, "count": 2}), "what the screen shows is read again");
        // 0.1.40's record of an answered question.
        let old = PendingQuestion::parse(&json!({"id": "t1", "count": 1, "options": 3, "answered": true})).unwrap();
        assert_eq!(old, PendingQuestion { answered: BTreeSet::from([1]), ..held("t1", 1, 3, &[]) });
        let mut stored = asking_steps(&[(3, false)], 1).saved();
        stored["question"] = json!({"id": "t1", "count": 1, "options": 3, "answered": true});
        assert_eq!(Agent::from_saved(&stored).unwrap().json().get("question"), None);
        // Unanswered, it is offered as 0.1.40 offered it.
        stored["question"]["answered"] = json!(false);
        let back = Agent::from_saved(&stored).unwrap();
        assert_eq!(back.question, Some(held("t1", 1, 3, &[])));
        assert_eq!(back.json()["question"], json!({"id": "t1", "answer": ["option", "text", "skip"], "options": 3, "count": 1, "step": {"index": 1, "multi": false, "options": 3, "answer": ["option", "text", "skip"]}}));
        // Several questions without `steps`: view only, whatever the screen shows.
        let mut two = PendingQuestion::parse(&json!({"id": "t1", "count": 2, "options": 3})).unwrap();
        assert_eq!(two, held("t1", 2, 3, &[]));
        let mut a = asking_steps(&[(3, false), (2, false)], 2);
        for index in [1, 2] {
            two.shown = Some((index, Boxes::None));
            a.question = Some(two.clone());
            assert_eq!((a.step_of(&two, index), &a.json()["question"]["step"]["answer"], &a.json()["question"]["answer"]), (None, &json!([]), &json!([])), "{index}");
        }
        // A multi-select kept from before `steps`: boxes or not, view only.
        let mut multi = asking_steps(&[(4, true)], 1);
        multi.question = Some(PendingQuestion { shown: Some((1, Boxes::Clear)), ..held("t1", 1, 4, &[]) });
        assert_eq!(multi.json()["question"]["step"], json!({"index": 1, "multi": true, "options": 4, "answer": []}));
        // `steps` counts only when it describes every question, each in full.
        let parse = |steps: Value| PendingQuestion::parse(&json!({"id": "t1", "count": 2, "options": 3, "steps": steps})).unwrap().steps;
        assert_eq!(parse(json!([{"options": 3, "multi": false}, {"options": 2, "multi": true}])), [Step { options: 3, multi: false }, Step { options: 2, multi: true }]);
        for bad in [json!([{"options": 3, "multi": false}]), json!([{"options": 3, "multi": false}, {"options": 2}]), json!([{"options": 3, "multi": false}, {"options": "2", "multi": true}, {"options": 1, "multi": false}]), json!({"options": 3}), json!(null)] {
            assert!(parse(bad.clone()).is_empty(), "{bad}");
        }
        // Answered questions outside the call are not kept.
        assert_eq!(PendingQuestion::parse(&json!({"id": "t1", "count": 2, "options": 3, "answered": [2, 0, 3, "1", 2]})).unwrap().answered, BTreeSet::from([2]));
    }

    /// `agent.answer` takes exactly one of `option`, `options`, `text` and `skip`; a null field
    /// is one not given. `index` is a number when given.
    #[test]
    fn answer_given_takes_one_of_four() {
        use crate::picker::Answer;
        let given = |v: Value| {
            let mut picked = Vec::new();
            answer_given(&v, &mut picked).map(|a| format!("{a:?}")).map_err(|e| e.code)
        };
        assert_eq!(given(json!({"option": 2})), Ok(format!("{:?}", Answer::Option(2))));
        assert_eq!(given(json!({"options": [3, 1]})), Ok(format!("{:?}", Answer::Options(&[3, 1]))));
        assert_eq!(given(json!({"options": []})), Ok(format!("{:?}", Answer::Options(&[]))), "refused by the picker's keys, not here");
        assert_eq!(given(json!({"text": "hi"})), Ok(format!("{:?}", Answer::Text("hi"))));
        assert_eq!(given(json!({"skip": true})), Ok(format!("{:?}", Answer::Skip)));
        assert_eq!(given(json!({"options": [1], "option": null, "text": null, "skip": null})), Ok(format!("{:?}", Answer::Options(&[1]))));
        for bad in [
            json!({}),
            json!({"options": null}),
            json!({"option": 1, "options": [1]}),
            json!({"options": [1], "text": "hi"}),
            json!({"options": [1], "skip": true}),
            json!({"option": 1, "text": "hi"}),
            json!({"options": 1}),
            json!({"options": [1, "2"]}),
            json!({"options": [-1]}),
            json!({"options": [1.5]}),
            json!({"skip": false}),
        ] {
            assert_eq!(given(bad.clone()), Err("bad_request".into()), "{bad}");
        }
        assert_eq!(answer_index(&json!({})).map_err(|e| e.code), Ok(None));
        assert_eq!(answer_index(&json!({"index": null})).map_err(|e| e.code), Ok(None));
        assert_eq!(answer_index(&json!({"index": 2})).map_err(|e| e.code), Ok(Some(2)));
        for bad in [json!("2"), json!(-1), json!(1.5), json!([1])] {
            assert_eq!(answer_index(&json!({"index": bad})).map_err(|e| e.code), Err("bad_request".into()), "{bad}");
        }
    }

    /// The settle check: while a held question is offered, a tick reads which page the pane's
    /// screen shows once its output has rested, stores it on the question (not in what is
    /// saved) and so tells clients. An answer typed in the terminal moves the apps on this
    /// way. Nothing is read for a pane whose agent holds no question, or before its `blocked`.
    #[test]
    fn settle_check_reads_the_shown_page_once_the_output_rests() {
        use crate::picker::Boxes;
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let mut p = test_pane();
            let draw = |d: &Daemon, p: &mut Pane, lines: &[&str]| {
                let end = p.ring.end();
                d.on_output(p, end, format!("\x1b[2J\x1b[H{}", lines.join("\r\n")).as_bytes());
            };
            let rested = |p: &mut Pane| {
                p.last_output = Instant::now() - QUESTION_SETTLE;
                p.question_dirty = p.question_dirty.map(|_| Instant::now() - QUESTION_SETTLE);
            };
            let footer = "  \u{2191}/\u{2193} Navigate \u{b7} enter Select \u{b7} esc Skip";
            let first = ["Question 1/2: Which?", "", "> 1. Option 1", "  2. Option 2", "  3. Option 3", "  4. Write-in...", "", footer];
            let second = ["Question 2/2: Which?", "", "> 1. [ ] Option 1", "  2. [ ] Option 2", "  3. Write-in...", "", footer];
            let shown = |p: &Pane| p.agent.as_ref().and_then(|a| a.question.as_ref()).and_then(|q| q.shown);
            // No agent, and an agent with no question: output marks nothing.
            draw(&d, &mut p, &first);
            assert_eq!(p.question_dirty, None);
            d.set_agent(&mut p, Some(Agent::blank("antigravity", "running", "hook")));
            draw(&d, &mut p, &first);
            assert_eq!(p.question_dirty, None);
            // Held but not offered yet (before its `blocked`): marked by output, not read.
            let mut a = asking_steps(&[(3, false), (2, true)], 2);
            (a.state, a.osc_blocked) = ("running".into(), false);
            d.set_agent(&mut p, Some(a.clone()));
            assert_eq!(p.question_dirty, None);
            draw(&d, &mut p, &first);
            assert!(p.question_dirty.is_some());
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!((p.question_dirty, shown(&p)), (None, None));
            // Its `blocked`: marked, and read once the output has rested.
            (a.state, a.osc_blocked) = ("waiting".into(), true);
            d.set_agent(&mut p, Some(a));
            assert!(p.question_dirty.is_some());
            p.last_output = Instant::now();
            d.question_settle(&mut p);
            assert!(p.question_dirty.is_some() && shown(&p).is_none(), "the output has not rested");
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!((p.question_dirty, shown(&p)), (None, Some((1, Boxes::None))));
            let agent = p.agent.clone().unwrap();
            assert_eq!(agent.json()["question"]["step"], json!({"index": 1, "multi": false, "options": 3, "answer": ["option", "text", "skip"]}));
            assert_eq!(agent.saved()["question"].get("shown"), None);
            // Nothing marked: nothing read, whatever the screen.
            d.question_settle(&mut p);
            assert_eq!(shown(&p), Some((1, Boxes::None)));
            // The page turns (an answer typed in the terminal).
            draw(&d, &mut p, &second);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!(shown(&p), Some((2, Boxes::Clear)));
            assert_eq!(p.agent.as_ref().unwrap().json()["question"]["step"], json!({"index": 2, "multi": true, "options": 2, "answer": ["options", "skip"]}));
            // A box checked in the terminal.
            draw(&d, &mut p, &["Question 2/2: Which?", "", "> 1. [x] Option 1", "  2. [ ] Option 2", "  3. Write-in...", "", footer]);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!(shown(&p), Some((2, Boxes::Checked)));
            // A screen that never rests is read all the same, after `QUESTION_SETTLE_MAX`.
            draw(&d, &mut p, &second);
            d.question_settle(&mut p);
            assert_eq!(shown(&p), Some((2, Boxes::Checked)), "not yet");
            p.question_dirty = Some(Instant::now() - QUESTION_SETTLE_MAX);
            p.last_output = Instant::now();
            d.question_settle(&mut p);
            assert_eq!((p.question_dirty, shown(&p)), (None, Some((2, Boxes::Clear))));
            // Another call's picker (its count differs), the Write-in field, no picker: unknown.
            for other in [
                vec!["Question 2/3: Which?", "", "> 1. [ ] Option 1", "  2. [ ] Option 2", "", footer],
                vec!["Question 2/2: Which?", "", "  3. Write-in...", "", "  Your answer:", "", "  enter Submit \u{b7} esc Back"],
                vec!["> ok"],
            ] {
                draw(&d, &mut p, &second);
                rested(&mut p);
                d.question_settle(&mut p);
                assert_eq!(shown(&p), Some((2, Boxes::Clear)));
                draw(&d, &mut p, &other);
                rested(&mut p);
                d.question_settle(&mut p);
                // Less than clients have: not on one read's word. It is read again.
                assert_eq!(shown(&p), Some((2, Boxes::Clear)), "{other:?}");
                assert!(p.question_dirty.is_some() && p.question_doubt == Some(None), "{other:?}");
                d.question_settle(&mut p);
                assert_eq!(shown(&p), Some((2, Boxes::Clear)), "the second read waits for its own rest: {other:?}");
                rested(&mut p);
                d.question_settle(&mut p);
                assert_eq!((shown(&p), p.question_dirty, p.question_doubt), (None, None, None), "{other:?}");
                assert_eq!(p.agent.as_ref().unwrap().json()["question"], json!({"id": "t1", "answer": [], "options": 3, "count": 2}));
            }
            // A frame caught half-drawn (the heading and nothing under it yet, or the list still
            // short of a line) and whole at the next read: the step was never taken away.
            let short = ["Question 2/2: Which?", "", "> 1. [ ] Option 1", "", footer];
            for half in [vec!["Question 2/2: Which?"], short.to_vec()] {
                draw(&d, &mut p, &second);
                rested(&mut p);
                d.question_settle(&mut p);
                rested(&mut p);
                d.question_settle(&mut p);
                assert_eq!(shown(&p), Some((2, Boxes::Clear)));
                let told = p.agent.clone();
                draw(&d, &mut p, &half);
                rested(&mut p);
                d.question_settle(&mut p);
                assert!(p.question_doubt.is_some(), "{half:?}");
                draw(&d, &mut p, &second);
                rested(&mut p);
                d.question_settle(&mut p);
                assert!(p.agent == told, "{half:?}");
                assert_eq!((p.question_dirty, p.question_doubt), (None, None), "{half:?}");
                // Two different readings that both offer less are not one reading twice.
                draw(&d, &mut p, &half);
                rested(&mut p);
                d.question_settle(&mut p);
                let other = if half.len() == 1 { short.to_vec() } else { vec!["> ok"] };
                draw(&d, &mut p, &other);
                rested(&mut p);
                d.question_settle(&mut p);
                assert_eq!(shown(&p), Some((2, Boxes::Clear)), "{half:?}");
                rested(&mut p);
                d.question_settle(&mut p);
                assert_ne!(shown(&p), Some((2, Boxes::Clear)), "{half:?}");
            }
            // Another question counts at once, whatever was read of its boxes: its heading
            // says the page turned, and the frame's other lines are read when they come.
            draw(&d, &mut p, &first);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!(shown(&p), Some((1, Boxes::None)));
            draw(&d, &mut p, &short);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!((shown(&p), p.question_dirty, p.question_doubt), (Some((2, Boxes::Unclear)), None, None), "question 2, half-drawn, after question 1");
            assert_eq!(p.agent.as_ref().unwrap().json()["question"]["step"]["index"], 2);
            draw(&d, &mut p, &second);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!((shown(&p), p.question_doubt), (Some((2, Boxes::Clear)), None));
            // A proven page counts at once, from a doubt too: the other question, a checked box.
            draw(&d, &mut p, &second);
            rested(&mut p);
            d.question_settle(&mut p);
            draw(&d, &mut p, &["> ok"]);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!((shown(&p), p.question_doubt), (Some((2, Boxes::Clear)), Some(None)));
            draw(&d, &mut p, &first);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!((shown(&p), p.question_doubt), (Some((1, Boxes::None)), None));
            // None of this is the agent's history, or news of the pane: the page turns and box
            // toggles above left no entry (`set_agent` made the two there are).
            let events: Vec<String> = p.history.iter().map(|e| format!("{}:{}", e["event"].as_str().unwrap(), e["state"].as_str().unwrap_or("-"))).collect();
            assert_eq!(events, ["state:running", "state:waiting"], "{:?}", p.history);
            // A resize marks it too; so does a question offered anew, which starts unread.
            draw(&d, &mut p, &second);
            rested(&mut p);
            d.question_settle(&mut p);
            p.question_dirty = None;
            d.resize(&mut p, 60, 20);
            assert!(p.question_dirty.is_some());
            let mut next = p.agent.clone().unwrap();
            assert_eq!(next.question.as_ref().unwrap().shown, Some((2, Boxes::Clear)));
            next.question.as_mut().unwrap().id = "t2".into();
            p.question_dirty = None;
            d.set_agent(&mut p, Some(next));
            assert!(p.question_dirty.is_some() && shown(&p).is_none());
            // The agent went away with the mark up: dropped without a read.
            d.set_agent(&mut p, None);
            rested(&mut p);
            d.question_settle(&mut p);
            assert_eq!(p.question_dirty, None);
        });
    }

    /// Input written to a pane leaves its screen unread (`agent.answer` says `busy`) until
    /// output has come after it and rested, or the bound has passed with the screen as it is.
    #[test]
    fn input_is_unsettled_until_output_follows_and_rests() {
        let ago = |ms: u64| Instant::now() - Duration::from_millis(ms);
        let mut p = test_pane();
        p.last_output = ago(10_000);
        assert!(!p.input_unsettled(), "nothing was written");
        // Written just now, and nothing since.
        p.last_written_at = Some(ago(5));
        assert!(p.input_unsettled());
        // Output from before the input says nothing, however rested.
        p.last_output = ago(500);
        p.last_written_at = Some(ago(400));
        assert!(p.input_unsettled());
        // Output after it, not rested yet; then rested.
        p.last_output = ago(10);
        assert!(p.input_unsettled());
        p.last_output = ago(QUESTION_SETTLE.as_millis() as u64 + 5);
        assert!(!p.input_unsettled());
        // More input: unread again, though the output is rested.
        p.last_written_at = Some(ago(1));
        assert!(p.input_unsettled());
        // No output at all (a key the program ignores): the bound, then the screen as it is.
        p.last_output = ago(60_000);
        p.last_written_at = Some(ago(ANSWER_AFTER_INPUT_MAX.as_millis() as u64 - 200));
        assert!(p.input_unsettled());
        p.last_written_at = Some(ago(ANSWER_AFTER_INPUT_MAX.as_millis() as u64 + 5));
        assert!(!p.input_unsettled());
        // Output that never rests is bounded the same way.
        p.last_output = Instant::now();
        assert!(!p.input_unsettled());
        // Focus reports are not input the program acts on; keys and pastes are, whatever the
        // mouse mode.
        for (data, acts) in [(&b"\x1b[I"[..], false), (b"\x1b[O", false), (b"", false), (b"1", true), (b"\r", true), (b"\x1b[200~x\x1b[201~", true), (b"\x1b[B", true), (b"\x1b", true), (b"\x1b[<", true)] {
            for mouse_on in [false, true] {
                assert_eq!(acts_on_program(data, mouse_on), acts, "{data:?}, mouse reporting {mouse_on}");
            }
        }
    }

    /// Of the mouse reports a client writes, only a button's press or release (and the wheel)
    /// is input the program acts on, and only while it has mouse reporting on. Motion never is:
    /// a pointer drifting over a pane with any-motion reporting must not make every answer
    /// `busy`.
    #[test]
    fn mouse_motion_is_not_input_the_program_acts_on() {
        // (the report, whether it is motion)
        let reports: [(&[u8], bool); 12] = [
            // SGR: press, release, the wheel; motion with no button, and a drag.
            (b"\x1b[<0;10;5M", false),
            (b"\x1b[<0;10;5m", false),
            (b"\x1b[<2;200;50M", false),
            (b"\x1b[<64;10;5M", false),
            (b"\x1b[<35;10;5M", true),
            (b"\x1b[<32;11;5M", true),
            (b"\x1b[<51;11;5M", true),
            // X10 and normal: press, release (button 3), motion, a drag; UTF-8 coordinates.
            (b"\x1b[M +%", false),
            (b"\x1b[M#+%", false),
            (b"\x1b[MC+%", true),
            (b"\x1b[M@+%", true),
            (b"\x1b[MC\xc3\x88\xc2\xa0", true),
        ];
        for (data, motion) in reports {
            assert_eq!(mouse_report(data), Some((data.len(), motion)), "{data:?}");
            assert_eq!(acts_on_program(data, true), !motion, "{data:?}, mouse reporting on");
            assert!(!acts_on_program(data, false), "{data:?}: the program has mouse reporting off");
        }
        // Several reports in one write: motion alone is nothing, a click among it counts.
        assert!(!acts_on_program(b"\x1b[<35;10;5M\x1b[<35;11;5M\x1b[<35;12;5M", true));
        assert!(acts_on_program(b"\x1b[<35;10;5M\x1b[<0;11;5M\x1b[<35;12;5M", true));
        assert!(!acts_on_program(b"\x1b[<35;10;5M\x1b[<0;11;5M", false));
        // A key with them is a key, whatever the mode.
        for mouse_on in [false, true] {
            assert!(acts_on_program(b"\x1b[<35;10;5M1", mouse_on));
            assert!(acts_on_program(b"2\x1b[<35;10;5M", mouse_on));
        }
        // What only starts like a report is not one.
        for data in [&b"\x1b[<35;10;5"[..], b"\x1b[<35;10;5x", b"\x1b[<x;10;5M", b"\x1b[M +", b"\x1b[M"] {
            assert_eq!(mouse_report(data), None, "{data:?}");
            assert!(acts_on_program(data, false), "{data:?}");
        }

        // The pane's own terminal says whether the program asked for reports, and input written
        // to it marks the screen unread only when it can act on it.
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let client = test_client();
            let mut p = test_pane();
            assert!(!p.vt.mouse_reporting());
            let (motion, click) = (b"\x1b[<35;10;5M".to_vec(), b"\x1b[<0;10;5M".to_vec());
            // Reporting off: neither a click nor motion is anything to the program.
            for data in [&motion, &click] {
                d.input_locked(&mut p, &client, data.clone());
                assert_eq!(p.last_written_at, None, "{data:?}");
            }
            // Any-motion reporting on: the drift leaves the screen as read as it was, a click
            // does not.
            p.vt.feed(b"\x1b[?1003h\x1b[?1006h");
            assert!(p.vt.mouse_reporting());
            d.input_locked(&mut p, &client, motion.clone());
            assert_eq!(p.last_written_at, None);
            assert!(!p.input_unsettled());
            d.input_locked(&mut p, &client, click.clone());
            assert!(p.last_written_at.is_some() && p.input_unsettled());
            // And off again (the program left the mode).
            p.vt.feed(b"\x1b[?1003l");
            assert!(!p.vt.mouse_reporting());
            p.last_written_at = None;
            d.input_locked(&mut p, &client, click);
            assert_eq!(p.last_written_at, None);
        });
    }

    /// A session's start that nothing follows comes to rest: the agent's own hook said
    /// `starting`, no hook says "at the prompt", and after `start_rest()` it is idle (`done`
    /// and `silent`), with nothing raised and no turn. The next report starts a turn as from
    /// any `done`, with nothing of the rest left on it.
    #[test]
    fn a_session_start_that_nothing_follows_comes_to_rest() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let p = Arc::new(Mutex::new(test_pane()));
            d.panes.lock().unwrap().insert(7, p.clone());
            let report = |more: Value| {
                let mut v = json!({"pane": 7});
                v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
                assert!(d.agent_report_with_turn(&v, None).is_ok(), "{v}");
                p.lock().unwrap().agent.clone().unwrap()
            };
            let start = |kind: &str| report(json!({"state": "starting", "kind": kind, "session": "s1", "session_start": true}));
            // One tick's look, and the agent after it.
            let look = || {
                let mut g = p.lock().unwrap();
                d.rest_after_start(&mut g);
                g.agent.clone().unwrap()
            };
            // The time has passed (for a start that is being timed).
            let waited = || {
                let mut g = p.lock().unwrap();
                g.session_start_at = g.session_start_at.map(|_| Instant::now() - start_rest());
            };
            let title = |t: Option<&str>| p.lock().unwrap().title = t.map(String::from);
            let rested = |a: &Agent, what: &str| {
                assert_eq!((a.state.as_str(), a.source, a.silent, a.attention, a.attention_id, a.settling, a.session_start), ("done", "hook", true, false, None, false, false), "{what}: {}", a.saved());
                assert_eq!((a.tier, a.needs_user, a.session.as_deref(), a.message.as_deref(), a.turn_started), (AlertTier::Passive, Some(false), Some("s1"), None, None), "{what}");
                assert_eq!(a.json()["idle"], true, "{what}");
            };

            // Claude Code's session start: `starting`, marked, and timed from the report.
            let a = start("claude");
            assert_eq!((a.state.as_str(), a.session_start, a.pane_bound), ("starting", true, false));
            assert_eq!((a.saved()["session_start"].clone(), a.json().get("session_start")), (json!(true), None), "stored, and not for clients");
            assert!(p.lock().unwrap().session_start_at.is_some());
            // Not before the time has passed.
            assert!(look() == a);
            // Nor while Claude's title shows its spinner: it works. It rests once that ends.
            waited();
            title(Some("\u{280b} Fixing the build"));
            assert!(look() == a, "the spinner");
            title(Some("\u{2733} Claude Code"));
            let idle = look();
            rested(&idle, "claude");
            {
                let g = p.lock().unwrap();
                let last = g.history.back().unwrap();
                assert_eq!((last["event"].clone(), last["state"].clone(), last["from"].clone(), last["idle"].clone()), (json!("state"), json!("done"), json!("starting"), json!(true)), "{last}");
                assert!(g.turns.active.is_none() && g.turns.last_finalized().is_none(), "no turn was made of it");
                assert_eq!(g.session_start_at, None);
            }
            assert!(idle.saved().get("session_start").is_none() && idle.saved()["silent"] == true, "{}", idle.saved());
            // At rest it stays as it is.
            assert!(look() == idle);

            // A prompt starts a turn, as from any `done`: nothing of the rest is left on it.
            let a = report(json!({"state": "running", "kind": "claude", "prompt": "fix the build"}));
            assert_eq!((a.state.as_str(), a.silent, a.needs_user_fixed, a.needs_user, a.session_start), ("running", false, None, None, false), "{}", a.saved());
            assert!(a.turn_started.is_some() && a.json().get("idle").is_none() && a.session.as_deref() == Some("s1"), "{}", a.json());
            assert!(p.lock().unwrap().turns.active.is_some());
            // And its end is a turn's end (it settles, to rise): not idle.
            let a = report(json!({"state": "done", "kind": "claude", "message": "Fixed."}));
            assert!(a.state == "done" && !a.silent && (a.settling || a.attention) && a.json().get("idle").is_none(), "{}", a.saved());
            assert!(p.lock().unwrap().turns.last_finalized().is_some());

            // `/clear`: the session ends and another starts, which rests in its turn.
            assert!(d.agent_report_with_turn(&json!({"pane": 7, "state": "clear"}), None).is_ok());
            assert!(p.lock().unwrap().agent.is_none());
            look_none(&d, &p);
            let a = start("claude");
            assert!(look() == a);
            waited();
            rested(&look(), "after /clear");

            // A prompt before the time has passed: an ordinary turn, and nothing to rest later.
            start("claude");
            let a = report(json!({"state": "running", "kind": "claude", "prompt": "go"}));
            waited();
            assert!(look() == a && a.state == "running");
            assert_eq!(p.lock().unwrap().session_start_at, None);

            // The other kinds have no title to go by: a spinner in it holds nothing.
            title(Some("\u{280b} busy"));
            for kind in ["copilot", "antigravity", "gemini"] {
                d.set_agent(&mut p.lock().unwrap(), None);
                let a = start(kind);
                assert!(a.session_start && look() == a, "{kind}");
                waited();
                rested(&look(), kind);
            }
            title(None);

            // Not a session start: a `starting` nobody marked (a script's `--state starting
            // --kind claude`, a client's own agent.report) stays until its reporter says more.
            d.set_agent(&mut p.lock().unwrap(), None);
            let a = report(json!({"state": "starting", "kind": "claude"}));
            assert_eq!((a.session_start, a.saved()["session_start"].clone()), (false, json!(false)));
            assert_eq!(p.lock().unwrap().session_start_at, None);
            p.lock().unwrap().session_start_at = Some(Instant::now() - start_rest());
            assert!(look() == a, "an unmarked starting rested");
            assert_eq!(p.lock().unwrap().session_start_at, None, "nothing is timed for it");
            // Nor a pane-bound one (no agent's, of no known kind): it ends with its owner.
            d.set_agent(&mut p.lock().unwrap(), None);
            let a = report(json!({"state": "starting", "kind": "mytool", "session_start": true}));
            assert!(a.pane_bound && !a.session_start && a.saved().get("session_start").is_none(), "{}", a.saved());
            // Nor a kind whose hooks report no session start (Codex's notify says only a
            // turn's end): a mark on it is not believed.
            d.set_agent(&mut p.lock().unwrap(), None);
            let a = report(json!({"state": "starting", "kind": "codex", "session_start": true}));
            assert!(!a.pane_bound && !a.session_start && a.saved()["session_start"] == false, "{}", a.saved());
            assert_eq!(p.lock().unwrap().session_start_at, None);
            // Nor any other state, whatever the report says.
            d.set_agent(&mut p.lock().unwrap(), None);
            let a = report(json!({"state": "running", "kind": "claude", "session_start": true}));
            assert!(!a.session_start);

            // Held back while something is up on it: attention, or a permission request.
            d.set_agent(&mut p.lock().unwrap(), None);
            let a = start("claude");
            for held in ["attention", "request"] {
                let mut odd = a.clone();
                match held {
                    "attention" => odd.attention = true,
                    _ => odd.requests.push(Request { id: "r1".into(), tool: "Bash".into(), summary: None, req_kind: "permission", key: "k".into(), choices: Vec::new(), questions: Vec::new() }),
                }
                p.lock().unwrap().agent = Some(odd.clone());
                waited();
                assert!(look() == odd, "{held}");
            }
            p.lock().unwrap().agent = Some(a);
            rested(&look(), "once nothing is up");

            // Antigravity asks at its start (its own `blocked`): it waits, and that is not a
            // start to rest from any more. Its `idle` then ends the wait as before.
            d.set_agent(&mut p.lock().unwrap(), None);
            start("antigravity");
            d.osc_state(&mut p.lock().unwrap(), psp("antigravity", "waiting", Some("Trust this folder?")));
            waited();
            let a = look();
            assert!(a.state == "waiting" && a.attention && a.osc_blocked, "{}", a.saved());
            assert_eq!(p.lock().unwrap().session_start_at, None);
        });
    }

    /// Claude Code's `Interrupt`, as `clothod report --claude-hook` sends it: the user's own stop
    /// (`needs_user: false`, which rests) or one by something else (`true`, which alerts).
    fn interrupt(needs_user: bool, at: f64) -> Value {
        json!({"state": "done", "kind": "claude", "interrupted": true, "needs_user": needs_user, "at": at, "retire": "all"})
    }

    /// Pane 7, in the daemon, for `report_into`.
    fn interrupt_pane(d: &Daemon) -> Arc<Mutex<Pane>> {
        let p = Arc::new(Mutex::new(test_pane()));
        d.panes.lock().unwrap().insert(7, p.clone());
        p
    }

    /// A hook report into pane 7, and the daemon's reply.
    fn report_into(d: &Daemon, more: Value) -> Value {
        let mut v = json!({"pane": 7});
        v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        d.agent_report_with_turn(&v, None).unwrap_or_else(|e| panic!("{v}: {e:?}")).0
    }

    /// The user stops a turn (Esc): the agent comes to rest, as an OSC 7501 `idle` does. From
    /// work and from a permission wait alike, nothing is raised, settled or pushed, the wait's
    /// requests are retired, and the tool the turn was in is recorded as not finished. The
    /// stall check has nothing to say about an agent at rest.
    #[test]
    fn a_users_interrupt_comes_to_rest() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let _guard = rt.enter();
        let dir = tempfile::tempdir().unwrap();
        let d = test_daemon(dir.path());
        let p = interrupt_pane(&d);
        let agent = || p.lock().unwrap().agent.clone().unwrap();
        let pushes = || rt.block_on(d.push.request("push.log", &json!({}))).ok().unwrap()["entries"].as_array().unwrap().len();
        let rested = |a: &Agent, what: &str| {
            assert_eq!((a.state.as_str(), a.source, a.kind.as_str(), a.silent, a.attention, a.attention_id, a.settling), ("done", "hook", "claude", true, false, None, false), "{what}: {}", a.saved());
            assert_eq!((a.tier, a.needs_user, a.needs_user_fixed), (AlertTier::Passive, Some(false), Some(false)), "{what}");
            assert_eq!((a.tool.as_deref(), a.tool_input.as_deref(), a.message.as_deref(), a.tail.as_deref()), (None, None, None, None), "{what}");
            assert!(a.choices.is_empty() && a.questions.is_empty() && a.question.is_none() && a.requests.is_empty() && a.rewrite.is_none() && !a.rewrite_pending, "{what}: {}", a.saved());
            assert!(a.is_idle() && a.json()["idle"] == true, "{what}: {}", a.json());
        };

        // From work, in a tool.
        report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "fix the build", "session": "s1"}));
        report_into(&d, json!({"state": "running", "kind": "claude", "tool": "Bash", "tool_input": "cargo test", "tool_event": "pre"}));
        let before = pushes();
        assert_eq!(report_into(&d, interrupt(false, unix_now())), json!({}));
        let a = agent();
        rested(&a, "from work");
        assert_eq!((a.prompt.as_deref(), a.session.as_deref()), (Some("fix the build"), Some("s1")));
        assert_eq!(pushes(), before, "no push decision is made");
        {
            let g = p.lock().unwrap();
            assert!(g.turns.active.is_none());
            let t = g.turns.last_finalized().cloned().unwrap();
            assert_eq!((t.state.as_str(), t.tier, t.prompt.as_deref(), t.summary.as_deref()), ("done", AlertTier::Passive, Some("fix the build"), None));
            assert_eq!(t.tools.iter().map(|t| (t.name.as_str(), t.ok)).collect::<Vec<_>>(), vec![("Bash", false)], "the tool never ran to an end");
            assert_eq!(a.last_turn_id, Some(t.turn_id));
        }
        // Long after, with no report since: at rest, not stalled.
        d.stall_timeout_ms.store(1, Ordering::Relaxed);
        {
            let mut g = p.lock().unwrap();
            g.agent_last_activity = Instant::now() - Duration::from_secs(5);
            d.check_stall(&mut g);
        }
        assert!(agent() == a, "the stall check moved an agent at rest: {}", agent().saved());
        d.stall_timeout_ms.store(0, Ordering::Relaxed);

        // From a permission wait that raised attention: the request is retired (its hook exits
        // with no decision), and the attention goes with the wait.
        report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "clean up"}));
        let mut rx = d.agent_permission(1, &json!({"pane": 7, "kind": "claude", "tool": "Bash", "key": "k1", "tool_input": "rm -rf build"})).unwrap();
        let w = agent();
        assert!(w.state == "waiting" && w.attention && w.attention_id.is_some() && w.requests.len() == 1, "{}", w.saved());
        let before = pushes();
        report_into(&d, interrupt(false, unix_now()));
        rested(&agent(), "from a wait");
        assert_eq!(rx.try_recv().ok(), Some(json!({"retired": true})));
        assert!(p.lock().unwrap().pending.is_empty());
        assert_eq!(pushes(), before);
        let t = p.lock().unwrap().turns.last_finalized().cloned().unwrap();
        assert_eq!((t.state.as_str(), t.tier, t.prompt.as_deref()), ("done", AlertTier::Passive, Some("clean up")));

        // With no agent before it: an idle Claude, and nothing raised.
        d.set_agent(&mut p.lock().unwrap(), None);
        report_into(&d, interrupt(false, unix_now()));
        rested(&agent(), "with no agent before");

        // The next prompt is a turn as from any `done`: nothing of the rest is left on it.
        report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "again"}));
        let a = agent();
        assert!(a.state == "running" && !a.silent && a.needs_user_fixed.is_none() && a.json().get("idle").is_none(), "{}", a.saved());
    }

    /// The next prompt can be sent while the Interrupt hook still runs, so its report can come
    /// after that prompt's: one older than the running turn is ignored, and touches neither the
    /// agent nor the requests of the turn now running. Without a time, or a newer one, it applies.
    #[test]
    fn a_stale_interrupt_leaves_the_next_turn_alone() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let p = interrupt_pane(&d);
            let agent = || p.lock().unwrap().agent.clone().unwrap();
            report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "next", "session": "s1"}));
            let running = agent();
            let started = running.turn_started.unwrap();
            for needs_user in [false, true] {
                assert_eq!(report_into(&d, interrupt(needs_user, started - 1.0)), json!({"ignored": "stale"}));
                assert!(agent() == running, "needs_user {needs_user}: {}", agent().saved());
            }
            assert!(p.lock().unwrap().turns.last_finalized().is_none(), "no turn was ended");
            // A permission request of the running turn stays, unanswered.
            let mut rx = d.agent_permission(1, &json!({"pane": 7, "kind": "claude", "tool": "Bash", "key": "k1", "tool_input": "ls"})).unwrap();
            let waiting = agent();
            assert_eq!(report_into(&d, interrupt(false, started - 1.0)), json!({"ignored": "stale"}));
            assert!(agent() == waiting && waiting.requests.len() == 1, "{}", agent().saved());
            assert!(matches!(rx.try_recv(), Err(tokio::sync::oneshot::error::TryRecvError::Empty)));
            assert_eq!(p.lock().unwrap().pending.len(), 1);
            // One from this turn (or later) is applied.
            assert_eq!(report_into(&d, interrupt(false, started + 1.0)), json!({}));
            assert!(agent().is_idle() && agent().requests.is_empty(), "{}", agent().saved());
            assert_eq!(rx.try_recv().ok(), Some(json!({"retired": true})));
            // And one with no time at all.
            report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "more"}));
            let mut v = interrupt(false, 0.0);
            v.as_object_mut().unwrap().remove("at");
            assert_eq!(report_into(&d, v), json!({}));
            assert!(agent().is_idle());
        });
    }

    /// Which Claude hook reports after an Interrupt at `since` are the stopped turn's own
    /// (`from_interrupted_turn`), event by event, before, at and after it, and with no `at`.
    #[test]
    fn which_reports_after_an_interrupt_belong_to_the_stopped_turn() {
        let since = 1000.0;
        let claude = |more: Value| {
            let mut v = json!({"kind": "claude"});
            v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            v
        };
        let tool = |event: &str| claude(json!({"tool": "Bash", "tool_input": "cargo test", "tool_event": event}));
        // (event, state, report, stopped turn's at: before, at, after, without `at`)
        let cases: Vec<(&str, &str, Value, [bool; 4])> = vec![
            ("SessionStart", "starting", claude(json!({"session_start": true})), [false; 4]),
            ("SessionEnd", "clear", claude(json!({})), [false; 4]),
            ("UserPromptSubmit", "running", claude(json!({"prompt": "again", "retire": "all"})), [false; 4]),
            ("PreToolUse", "running", tool("pre"), [true, true, false, false]),
            ("PostToolUse", "running", tool("post"), [true; 4]),
            ("PostToolUseFailure", "running", tool("fail"), [true; 4]),
            ("Notification", "waiting", claude(json!({})), [true, true, false, false]),
            ("PermissionRequest", "waiting", claude(json!({"tool": "Bash", "key": "k1"})), [true, true, false, false]),
            ("Stop", "done", claude(json!({"message": "ok", "retire": "all"})), [true, true, false, false]),
            ("StopFailure", "error", claude(json!({"message": "API error", "retire": "all"})), [true, true, false, false]),
            ("Interrupt", "done", claude(json!({"interrupted": true, "needs_user": false})), [true, true, false, false]),
        ];
        for (event, state, report, want) in cases {
            for (i, at) in [Some(since - 1.0), Some(since), Some(since + 1.0), None].into_iter().enumerate() {
                let mut p = report.clone();
                if let Some(at) = at {
                    p["at"] = json!(at);
                }
                assert_eq!(from_interrupted_turn(&p, state, since), want[i], "{event} at {at:?}");
            }
        }
        // Not Claude Code's: never held back.
        for kind in [json!("codex"), json!("antigravity"), json!("other"), Value::Null] {
            let p = json!({"kind": kind, "state": "running", "tool_event": "post", "at": since - 1.0});
            assert!(!from_interrupted_turn(&p, "running", since), "{kind}");
        }
    }

    /// The stopped turn's own hooks can reach the daemon after the Interrupt's (each hook is a
    /// process of its own): the stopped tool's PostToolUseFailure (`is_interrupt`) or
    /// PostToolUse, and a Notification, PermissionRequest, PreToolUse, Stop or StopFailure that
    /// began before the Interrupt. None of them moves the agent off its rest, or touches its
    /// turns, its requests or its stall timer; so the stall check has nothing to say long after.
    /// Then new work does: a PreToolUse that began after the Interrupt (Claude carrying on by
    /// itself) runs a new turn, and so does the next prompt. An Interrupt that alerts keeps its
    /// alert the same way, and the time it came survives a restart.
    #[test]
    fn late_hooks_of_an_interrupted_turn_leave_it_at_rest() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let _guard = rt.enter();
        let dir = tempfile::tempdir().unwrap();
        let d = test_daemon(dir.path());
        let p = interrupt_pane(&d);
        let agent = || p.lock().unwrap().agent.clone().unwrap();
        let turns = || p.lock().unwrap().turns.len();
        let pushes = || rt.block_on(d.push.request("push.log", &json!({}))).ok().unwrap()["entries"].as_array().unwrap().len();
        let bash = |event: &str, at: f64| json!({"state": "running", "kind": "claude", "tool": "Bash", "tool_input": "cargo test", "tool_event": event, "retire": "k1", "at": at});
        let late = |at: f64| -> Vec<(&str, Value)> {
            let mut failed = bash("fail", at);
            failed["tool_error"] = json!("Interrupted");
            vec![
                ("PostToolUseFailure (is_interrupt)", failed),
                ("PostToolUse", bash("post", at)),
                ("PostToolUse begun after", bash("post", at + 10.0)),
                ("PreToolUse", bash("pre", at)),
                ("Notification", json!({"state": "waiting", "kind": "claude", "message": "Claude needs your permission to use Bash", "at": at})),
                ("Stop", json!({"state": "done", "kind": "claude", "message": "Stopped.", "retire": "all", "at": at})),
                ("StopFailure", json!({"state": "error", "kind": "claude", "message": "API Error", "retire": "all", "at": at})),
            ]
        };

        // The turn, in a tool, and Esc. The hooks' own times are later than the daemon's (a turn
        // starts at the daemon's time, and an Interrupt older than the running turn is stale).
        let t0 = unix_now() + 100.0;
        report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "fix the build", "session": "s1", "at": t0}));
        report_into(&d, bash("pre", t0 + 1.0));
        report_into(&d, interrupt(false, t0 + 2.0));
        let rested = agent();
        assert!(rested.is_idle() && rested.interrupted_at == Some(t0 + 2.0), "{}", rested.saved());
        let (closed, before) = (turns(), pushes());
        let last_activity = p.lock().unwrap().agent_last_activity;
        for (what, v) in late(t0 + 1.5) {
            assert_eq!(report_into(&d, v), json!({"ignored": "interrupted"}), "{what}");
            assert!(agent() == rested, "{what}: {}", agent().saved());
        }
        // Its PermissionRequest: refused, so its hook leaves the answer to Claude's own dialog.
        let e = d.agent_permission(1, &json!({"pane": 7, "kind": "claude", "tool": "Bash", "key": "k2", "tool_input": "rm -rf build", "at": t0 + 1.5})).err().unwrap();
        assert_eq!((e.code, e.message.as_str()), ("ignored", "the turn was interrupted"));
        {
            let g = p.lock().unwrap();
            assert!(g.pending.is_empty() && g.turns.active.is_none(), "{:?}", g.agent.as_ref().map(Agent::saved));
            assert_eq!((g.turns.len(), g.agent_last_activity), (closed, last_activity));
        }
        assert_eq!(pushes(), before);
        // Long after: at rest, not stalled.
        d.stall_timeout_ms.store(1, Ordering::Relaxed);
        {
            let mut g = p.lock().unwrap();
            g.agent_last_activity = Instant::now() - Duration::from_secs(5);
            d.check_stall(&mut g);
        }
        assert!(agent() == rested, "the stall check moved an agent at rest: {}", agent().saved());
        d.stall_timeout_ms.store(0, Ordering::Relaxed);

        // Over a restart, the time it came is kept, and still holds the late hooks back.
        let saved = rested.saved();
        assert_eq!(saved["interrupted_at"], json!(t0 + 2.0), "{saved}");
        assert!(rested.json().get("interrupted_at").is_none(), "clients don't get it");
        assert_eq!(Agent::from_saved(&saved).unwrap().interrupted_at, Some(t0 + 2.0));

        // Claude carries on by itself: a PreToolUse that began after the Interrupt runs a new turn.
        assert_eq!(report_into(&d, bash("pre", t0 + 3.0)), json!({}));
        let a = agent();
        assert!(a.state == "running" && !a.silent && a.interrupted_at.is_none() && a.prompt.is_none() && a.tool.as_deref() == Some("Bash"), "{}", a.saved());
        assert!(a.turn_started.is_some() && p.lock().unwrap().turns.active.is_some(), "{}", a.saved());
        // That turn's tool ends as any does.
        report_into(&d, bash("post", t0 + 4.0));
        assert_eq!(agent().state, "running");

        // Interrupt, then the next prompt: a new turn, whatever came late before it.
        report_into(&d, interrupt(false, t0 + 5.0));
        report_into(&d, bash("fail", t0 + 4.5));
        assert!(agent().is_idle());
        assert_eq!(report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "again", "retire": "all", "at": t0 + 6.0})), json!({}));
        let a = agent();
        assert!(a.state == "running" && a.prompt.as_deref() == Some("again") && a.interrupted_at.is_none(), "{}", a.saved());

        // An Interrupt that alerts keeps its alert through the late hooks of its turn.
        report_into(&d, bash("pre", t0 + 7.0));
        report_into(&d, interrupt(true, t0 + 8.0));
        let stopped = agent();
        assert!(stopped.state == "done" && !stopped.silent && stopped.interrupted_at == Some(t0 + 8.0), "{}", stopped.saved());
        for (what, v) in late(t0 + 7.5) {
            assert_eq!(report_into(&d, v), json!({"ignored": "interrupted"}), "{what}");
            assert!(agent() == stopped, "{what}: {}", agent().saved());
        }

        // An Interrupt with no time is taken at the daemon's: the hooks begun before it are late.
        report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "more", "at": unix_now()}));
        report_into(&d, bash("pre", unix_now()));
        let mut v = interrupt(false, 0.0);
        v.as_object_mut().unwrap().remove("at");
        report_into(&d, v);
        assert!(agent().interrupted_at.is_some_and(|t| t <= unix_now()));
        assert_eq!(report_into(&d, bash("fail", unix_now() - 1.0)), json!({"ignored": "interrupted"}));
        assert!(agent().is_idle());
    }

    /// An interrupt the user did not make (a hook, a plugin, a policy stopped the turn) is a
    /// turn's end that needs them: it settles to rise as any `done` does, with its text. Its
    /// tool is recorded as not finished; a plain `done`'s still is.
    #[test]
    fn an_interrupt_that_needs_the_user_alerts_and_a_plain_done_is_unchanged() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let p = interrupt_pane(&d);
            let agent = || p.lock().unwrap().agent.clone().unwrap();
            let tools = || p.lock().unwrap().turns.last_finalized().unwrap().tools.iter().map(|t| (t.name.clone(), t.ok)).collect::<Vec<_>>();
            report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "deploy"}));
            report_into(&d, json!({"state": "running", "kind": "claude", "tool": "Bash", "tool_input": "make deploy", "tool_event": "pre"}));
            let mut v = interrupt(true, unix_now());
            v["message"] = json!("A hook stopped the turn.");
            report_into(&d, v);
            let a = agent();
            assert!(a.state == "done" && !a.silent && (a.settling || a.attention) && a.json().get("idle").is_none(), "{}", a.saved());
            assert_eq!((a.needs_user, a.needs_user_fixed, a.message.as_deref()), (Some(true), Some(true), Some("A hook stopped the turn.")));
            assert_eq!(tools(), vec![("Bash".to_string(), false)]);

            // A plain `done` (Stop) records its tool as finished.
            report_into(&d, json!({"state": "running", "kind": "claude", "prompt": "test"}));
            report_into(&d, json!({"state": "running", "kind": "claude", "tool": "Bash", "tool_input": "cargo test", "tool_event": "pre"}));
            report_into(&d, json!({"state": "done", "kind": "claude", "message": "Tests pass."}));
            let a = agent();
            assert!(a.state == "done" && !a.silent && (a.settling || a.attention), "{}", a.saved());
            assert_eq!(tools(), vec![("Bash".to_string(), true)]);
        });
    }

    /// One tick's look at a pane with no agent: nothing happens, and nothing is timed.
    fn look_none(d: &Daemon, p: &Arc<Mutex<Pane>>) {
        let mut g = p.lock().unwrap();
        g.session_start_at = Some(Instant::now());
        d.rest_after_start(&mut g);
        assert!(g.agent.is_none() && g.session_start_at.is_none());
    }

    /// A session's start is stored with the agent, so that one nothing followed still rests
    /// after a restart, timed from the restart. 0.1.40 stored no mark: its `starting` of a kind
    /// whose hooks report a session's start is taken for one.
    #[test]
    fn a_stored_session_start_rests_after_a_restart() {
        let saved = |more: Value| {
            let mut v = json!({"kind": "claude", "state": "starting", "source": "hook", "session": "s1"});
            v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            Agent::from_saved(&v).unwrap()
        };
        // As 0.1.41 stores it.
        assert!(saved(json!({"session_start": true})).session_start);
        assert!(!saved(json!({"session_start": false})).session_start);
        // As 0.1.40 stored it: by the kind.
        for (kind, start) in [("claude", true), ("copilot", true), ("antigravity", true), ("gemini", true), ("codex", false), ("aider", false), ("other", false), ("mytool", false)] {
            assert_eq!(saved(json!({"kind": kind})).session_start, start, "{kind}");
        }
        // Never in another state, or for a pane-bound agent.
        assert!(!saved(json!({"state": "running", "session_start": true})).session_start);
        assert!(!saved(json!({"state": "done", "silent": true})).session_start);
        assert!(!saved(json!({"pane_bound": true, "session_start": true})).session_start);
        assert!(!saved(json!({"pane_bound": true})).session_start);
        // What is stored comes back as it was.
        let mut a = Agent::blank("copilot", "starting", "hook");
        for mark in [true, false] {
            a.session_start = mark;
            assert_eq!(Agent::from_saved(&a.saved()).unwrap().session_start, mark);
        }

        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            // Restored with its pane: nothing is timed yet. The first look starts the time,
            // and the agent rests once that has passed.
            let mut p = test_pane();
            p.agent = Some(saved(json!({})));
            assert_eq!(p.session_start_at, None);
            d.rest_after_start(&mut p);
            assert!(p.session_start_at.is_some() && p.agent.as_ref().is_some_and(|a| a.state == "starting"));
            p.session_start_at = Some(Instant::now() - start_rest());
            d.rest_after_start(&mut p);
            let a = p.agent.clone().unwrap();
            assert!(a.is_idle() && a.session.as_deref() == Some("s1") && !a.session_start, "{}", a.saved());
            // And an agent that had come to rest before the restart is idle after it.
            let back = Agent::from_saved(&a.saved()).unwrap();
            assert!(back.is_idle() && back.json()["idle"] == true && !back.session_start, "{}", back.saved());
            // A pane whose process has exited is left alone.
            let mut p = test_pane();
            p.agent = Some(saved(json!({})));
            p.exited = Some(ExitStatus::Code(0));
            p.session_start_at = Some(Instant::now() - start_rest());
            d.rest_after_start(&mut p);
            assert!(p.agent.as_ref().is_some_and(|a| a.state == "starting"));
        });
    }

    /// A paste longer than one chunk goes to the pane chunk by chunk, and each chunk is input
    /// the screen has yet to show: the mark `input_unsettled` goes by is the last chunk's, not
    /// the moment the paste was queued.
    #[test]
    fn each_chunk_of_a_long_paste_is_input_written_to_the_pane() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let dir = tempfile::tempdir().unwrap();
            let d = Arc::new(test_daemon(dir.path()));
            let pane = Arc::new(Mutex::new(test_pane()));
            let id = pane.lock().unwrap().id;
            d.panes.lock().unwrap().insert(id, pane.clone());
            let (holder_tx, mut to_holder) = mpsc::unbounded_channel::<Vec<u8>>();
            let holder = HolderTx { tx: holder_tx, queued: Arc::new(AtomicUsize::new(0)) };
            let (tx, rx) = mpsc::channel(crate::paste::PASTE_QUEUE_CAP);
            {
                let mut p = pane.lock().unwrap();
                p.paste_tx = Some(tx.clone());
                p.paste_pending = 1;
                p.last_output = Instant::now() - Duration::from_secs(10);
                assert!(!p.input_unsettled());
            }
            let chunk = crate::paste::PASTE_CHUNK_SIZE;
            tx.send(vec![b'x'; 2 * chunk + 10]).await.unwrap();
            let worker = tokio::spawn(run_paste_worker(Arc::downgrade(&d), holder, id, Arc::downgrade(&pane), rx));
            // On this one thread the worker has marked the pane by the time its frame is read
            // here: it does both between two of its own waits.
            let mut marks: Vec<Instant> = Vec::new();
            for (n, size) in [chunk, chunk, 10].into_iter().enumerate() {
                let frame = to_holder.recv().await.unwrap();
                assert_eq!(frame, Frame::Input { pane: id, data: vec![b'x'; size] }.encode(), "chunk {n}");
                let p = pane.lock().unwrap();
                let mark = p.last_written_at.unwrap_or_else(|| panic!("chunk {n} left no mark"));
                assert!(marks.last().is_none_or(|last| mark > *last), "chunk {n} did not move the mark");
                assert!(p.input_unsettled(), "after chunk {n}");
                marks.push(mark);
            }
            drop(tx);
            pane.lock().unwrap().paste_tx = None;
            worker.await.unwrap();
            let p = pane.lock().unwrap();
            assert_eq!((p.paste_pending, p.last_written_at), (0, marks.last().copied()));
        });
    }

    /// Another tool's events while `ask_question` is open (a call of the same model turn) leave
    /// `questions` and `question` as they are, and so the `question_pending` guard. After agy's
    /// `blocked` they leave the wait as it is too, so the question stays offered. Its own
    /// PostToolUse (or failure), the next model call, the turn's end and a new prompt end them.
    #[test]
    fn another_tools_events_keep_an_open_question() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let p = Arc::new(Mutex::new(test_pane()));
            d.panes.lock().unwrap().insert(7, p.clone());
            let report = |more: Value| {
                let mut v = json!({"pane": 7, "state": "running", "kind": "antigravity"});
                v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
                assert!(d.agent_report_with_turn(&v, None).is_ok(), "{v}");
                p.lock().unwrap().agent.clone().unwrap()
            };
            let ask = || {
                report(json!({"prompt": "pick a database", "session": "s1"}));
                let a = report(json!({
                    "tool": "ask_question", "tool_input": "Which?", "tool_event": "pre",
                    "questions": [{"question": "Which?", "multi_select": false, "options": [{"label": "a"}, {"label": "b"}]}],
                    "question": {"id": "t1", "count": 1, "options": 2},
                }));
                assert!(a.asks_in_picker() && a.question.as_ref().is_some_and(|q| q.id == "t1" && q.answered.is_empty()), "{}", a.saved());
                a
            };
            let other = |event: &str| json!({"tool": "run_command", "tool_input": "touch x", "tool_event": event});
            let asked = ask();
            // The open question is not the other tool's to replace, whatever its report carries.
            let mut pre = other("pre");
            pre["questions"] = json!([{"question": "Other?", "multi_select": false, "options": [{"label": "z"}]}]);
            pre["question"] = json!({"id": "t2", "count": 1, "options": 1});
            // Three failures in a row make it `error`: the question is still open then, and
            // after the tool event that follows.
            for (what, more) in [("pre", pre), ("post", other("post")), ("fail 1", other("fail")), ("fail 2", other("fail")), ("fail 3", other("fail")), ("after the error", other("pre"))] {
                let a = report(more);
                assert_eq!((a.tool.as_deref(), &a.questions, &a.question), (Some("run_command"), &asked.questions, &asked.question), "{what}");
                assert!(a.asks_in_picker() && a.choices.is_empty(), "{what}");
            }
            // Kept as it was: agy's `blocked` still offers it.
            let mut p1 = p.lock().unwrap();
            d.osc_state(&mut p1, psp("antigravity", "waiting", Some("Which?")));
            let blocked = p1.agent.clone().unwrap();
            assert_eq!(blocked.json()["question"]["id"], "t1");
            assert!(blocked.attention && blocked.osc_blocked && blocked.attention_id.is_some(), "{}", blocked.saved());
            drop(p1);
            // After it, another tool's events keep the wait too: the same rise, the same text,
            // and the question still offered.
            for event in ["pre", "post", "fail"] {
                let a = report(other(event));
                assert_eq!((a.state.as_str(), a.osc_blocked, a.attention, a.message.as_deref()), ("waiting", true, true, Some("Which?")), "{event}: {}", a.saved());
                assert_eq!((a.since, a.attention_id, a.message_from_output), (blocked.since, blocked.attention_id, true), "{event}");
                assert_eq!((a.tool.as_deref(), &a.questions, &a.question), (Some("run_command"), &asked.questions, &asked.question), "{event}");
                assert_eq!(a.json()["question"]["id"], "t1", "{event}: {}", a.json());
            }
            // An answer already sent stays sent.
            p.lock().unwrap().agent.as_mut().unwrap().question.as_mut().unwrap().answered.insert(1);
            let a = report(other("post"));
            assert!(a.state == "waiting" && a.asks_in_picker() && a.question.as_ref().is_some_and(|q| q.answered.contains(&1)), "{}", a.saved());
            assert_eq!(a.json().get("question"), None);
            // A stalled agent's next tool event is not a turn's start for the question. Its wait
            // is the stall check's, not its `blocked`'s: not kept.
            p.lock().unwrap().agent.as_mut().unwrap().stalled = true;
            let a = report(other("post"));
            assert!(a.asks_in_picker() && a.state == "running" && !a.osc_blocked, "{}", a.saved());
            // A third failure in a row is an `error`, wait or not.
            ask();
            d.osc_state(&mut p.lock().unwrap(), psp("antigravity", "waiting", Some("Which?")));
            assert_eq!(report(other("fail")).state, "waiting");
            assert_eq!(report(other("fail")).state, "waiting");
            let a = report(other("fail"));
            assert!(a.state == "error" && !a.osc_blocked && a.asks_in_picker() && a.json().get("question").is_none(), "{}", a.saved());
            // What ends it: its own post or fail, the next model call, Stop, a prompt, no tool.
            let ends = [
                json!({"tool": "ask_question", "tool_input": "Which?", "tool_event": "post"}),
                json!({"tool": "ask_question", "tool_input": "Which?", "tool_event": "fail"}),
                json!({}),
                json!({"state": "done"}),
                json!({"prompt": "next"}),
                json!({"tool": ""}),
            ];
            for end in ends {
                ask();
                assert!(report(other("pre")).asks_in_picker());
                let a = report(end.clone());
                assert!(!a.asks_in_picker() && a.questions.is_empty() && a.question.is_none(), "{end}: {}", a.saved());
            }
            // With no question open, another tool's event brings none.
            let a = report(other("pre"));
            assert!(a.questions.is_empty() && a.question.is_none());
        });
    }

    /// agy's `blocked` and the PreToolUse of the `ask_question` it is about come in either
    /// order. When the `blocked` is first, the hook report keeps the wait (the same rise) and
    /// stores the call, unanswered, so it is offered at once. The call's own PostToolUse ends
    /// both. Never for a stalled wait, another kind, or a pane-bound report.
    #[test]
    fn its_own_pre_after_blocked_keeps_the_wait_and_offers_the_question() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            let p = Arc::new(Mutex::new(test_pane()));
            d.panes.lock().unwrap().insert(7, p.clone());
            let report = |more: Value| {
                let mut v = json!({"pane": 7, "state": "running", "kind": "antigravity"});
                v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
                assert!(d.agent_report_with_turn(&v, None).is_ok(), "{v}");
                p.lock().unwrap().agent.clone().unwrap()
            };
            let pre = |id: &str| {
                json!({
                    "tool": "ask_question", "tool_input": "Which?", "tool_event": "pre",
                    "questions": [{"question": "Which?", "multi_select": false, "options": [{"label": "a"}, {"label": "b"}]}],
                    "question": {"id": id, "count": 1, "options": 2},
                })
            };
            let block = || {
                d.osc_state(&mut p.lock().unwrap(), psp("antigravity", "waiting", Some("Which?")));
                p.lock().unwrap().agent.clone().unwrap()
            };
            report(json!({"prompt": "pick a database", "session": "s1"}));
            let blocked = block();
            assert!(blocked.state == "waiting" && blocked.osc_blocked && blocked.attention && blocked.question.is_none(), "{}", blocked.saved());
            let a = report(pre("t1"));
            assert_eq!((a.state.as_str(), a.osc_blocked, a.attention, a.message.as_deref()), ("waiting", true, true, Some("Which?")), "{}", a.saved());
            assert_eq!((a.since, a.attention_id, a.message_from_output, a.silent), (blocked.since, blocked.attention_id, true, false));
            assert_eq!(a.question, Some(held("t1", 1, 2, &[])));
            let q = a.json()["question"].clone();
            assert_eq!((&q["id"], &q["answer"], &q["options"]), (&json!("t1"), &json!(["option", "text", "skip"]), &json!(2)));
            assert_eq!(p.lock().unwrap().turns.active.as_ref().map(|t| t.state.as_str()), Some("waiting"));
            // A later call over a stored, answered one: the new call, unanswered.
            p.lock().unwrap().agent.as_mut().unwrap().question.as_mut().unwrap().answered.insert(1);
            let a = report(pre("t2"));
            assert_eq!((a.state.as_str(), a.osc_blocked, a.attention_id), ("waiting", true, blocked.attention_id), "{}", a.saved());
            assert_eq!(a.question, Some(held("t2", 1, 2, &[])));
            assert_eq!(a.json()["question"]["id"], "t2");
            // Its own PostToolUse: answered, the wait and the question are over.
            let a = report(json!({"tool": "ask_question", "tool_input": "Which?", "tool_event": "post"}));
            assert_eq!((a.state.as_str(), a.osc_blocked, a.attention, a.message.as_deref(), &a.question), ("running", false, false, None, &None), "{}", a.saved());
            assert!(a.questions.is_empty() && a.json().get("question").is_none());
            // Another tool's event with no question held is no reason to keep a wait.
            block();
            let a = report(json!({"tool": "run_command", "tool_input": "touch x", "tool_event": "pre"}));
            assert!(a.state == "running" && !a.osc_blocked, "{}", a.saved());
            // A prompt with it is a new turn, not the question's report.
            block();
            let mut prompted = pre("t3");
            prompted["prompt"] = json!("next");
            let a = report(prompted);
            assert!(a.state == "running" && !a.osc_blocked && a.json().get("question").is_none(), "{}", a.saved());
            // A stalled wait is the stall check's: not kept.
            block();
            p.lock().unwrap().agent.as_mut().unwrap().stalled = true;
            let a = report(pre("t4"));
            assert!(a.state == "running" && !a.osc_blocked && a.question.as_ref().is_some_and(|q| q.id == "t4"), "{}", a.saved());
            assert_eq!(a.json().get("question"), None);

            // A `blocked` the rise limit holds when its PreToolUse comes stays held, and offers
            // the question once it is applied. Any other hook report drops it.
            report(json!({"prompt": "again"}));
            let mut p1 = p.lock().unwrap();
            (p1.osc.rises, p1.osc.refilled) = (0, Instant::now());
            d.osc_state(&mut p1, psp("antigravity", "waiting", Some("Which?")));
            assert!(p1.osc.held.as_ref().is_some_and(|r| r.state == "waiting") && p1.agent.as_ref().unwrap().state == "running");
            drop(p1);
            let a = report(pre("t5"));
            assert!(a.state == "running" && a.json().get("question").is_none(), "{}", a.saved());
            let mut p1 = p.lock().unwrap();
            assert!(p1.osc.held.is_some());
            p1.osc.rises = OSC_RISES;
            d.osc_tick(&mut p1);
            let a = p1.agent.clone().unwrap();
            assert!(p1.osc.held.is_none() && a.state == "waiting" && a.osc_blocked && a.attention, "{}", a.saved());
            assert_eq!(a.json()["question"]["id"], "t5");
            (p1.osc.rises, p1.osc.refilled) = (0, Instant::now());
            p1.osc.held = Some(psp("antigravity", "waiting", Some("Which?")));
            drop(p1);
            report(json!({"tool": "ask_question", "tool_input": "Which?", "tool_event": "post"}));
            assert!(p.lock().unwrap().osc.held.is_none());

            // Another kind: its hooks say when it waits, and nothing here is kept.
            let q = Arc::new(Mutex::new(test_pane()));
            q.lock().unwrap().id = 8;
            d.panes.lock().unwrap().insert(8, q.clone());
            let other = |kind: &str, state: &str, more: Value| {
                let mut v = json!({"pane": 8, "state": state, "kind": kind});
                v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
                assert!(d.agent_report_with_turn(&v, None).is_ok(), "{v}");
                q.lock().unwrap().agent.clone().unwrap()
            };
            other("claude", "waiting", json!({"message": "May it deploy?"}));
            q.lock().unwrap().agent.as_mut().unwrap().osc_blocked = true;
            let a = other("claude", "running", pre("t1"));
            assert!(a.state == "running" && !a.osc_blocked && !a.attention && a.question.is_none(), "{}", a.saved());
            // A script's report (pane-bound), whatever it names.
            d.set_agent(&mut q.lock().unwrap(), None);
            let a = other("deploy", "waiting", json!({"message": "Confirm"}));
            assert!(a.pane_bound, "{}", a.saved());
            q.lock().unwrap().agent.as_mut().unwrap().osc_blocked = true;
            let a = other("deploy", "running", pre("t1"));
            assert!(a.pane_bound && a.state == "running" && !a.osc_blocked && a.question.is_none(), "{}", a.saved());
        });
    }

    /// agy's own `working` and `idle` end the wait its `blocked` began, and the question with it.
    #[test]
    fn working_and_idle_clear_the_question() {
        in_runtime(|| {
            let dir = tempfile::tempdir().unwrap();
            let d = test_daemon(dir.path());
            for end in ["running", "done"] {
                let mut p = test_pane();
                d.set_agent(&mut p, Some(asking(3, false)));
                d.osc_state(&mut p, psp("antigravity", "waiting", Some("Which?")));
                let a = p.agent.clone().unwrap();
                assert!(a.osc_blocked && a.question.is_some() && a.json()["question"]["id"] == "t1", "{}", a.json());
                let r = if end == "done" { OscReport { silent: true, exit_clears: true, ..psp("antigravity", "done", None) } } else { psp("antigravity", "running", None) };
                d.osc_state(&mut p, r);
                let a = p.agent.clone().unwrap();
                assert_eq!((a.state.as_str(), a.question.clone(), a.questions.len(), a.choices.len()), (end, None, 0, 0), "{}", a.json());
                assert_eq!((a.json().get("question"), a.json().get("questions")), (None, None));
            }
        });
    }

    /// History entries carry `idle` and `plain_text` as the agent does, left out when false, and
    /// either one changing is a new entry.
    #[test]
    fn history_entries_have_idle_and_plain_text() {
        let mut p = test_pane();
        let mut a = Agent::blank("antigravity", "done", "hook");
        p.agent = Some(a.clone());
        p.record("state", Some("running"), None);
        a.silent = true;
        p.agent = Some(a.clone());
        p.record("update", Some("done"), None);
        p.record("update", Some("done"), None);
        a.silent = false;
        p.agent = Some(a.clone());
        p.record("update", Some("done"), None);
        a.message_from_output = true;
        p.agent = Some(a.clone());
        p.record("update", Some("done"), None);
        // Gone: never idle, and it has no message for `plain_text` to be about.
        a.silent = true;
        p.agent = None;
        p.record("gone", Some("done"), Some(&a));
        let flags: Vec<_> = p.history.iter().map(|e| (e.get("idle").cloned(), e.get("plain_text").cloned())).collect();
        assert_eq!(flags, [(None, None), (Some(json!(true)), None), (None, None), (None, Some(json!(true))), (None, None)], "{:#?}", p.history);
        assert_eq!(p.history.back().map(|e| (e["event"].clone(), e["message"].clone())), Some((json!("gone"), Value::Null)));
    }

    #[test]
    fn fifo_requests_head_drives_summary_input_and_live() {
        let mut a = Agent::blank("claude", "waiting", "hook");
        a.requests = vec![
            Request { id: "req1".into(), tool: "Bash".into(), summary: Some("echo first".into()), req_kind: "permission", key: "k1".into(), choices: vec![], questions: vec![] },
            Request { id: "req2".into(), tool: "Edit".into(), summary: Some("src/main.rs".into()), req_kind: "permission", key: "k2".into(), choices: vec![], questions: vec![] },
        ];
        let inp = a.summary_input();
        assert_eq!(inp.tool.as_deref(), Some("Bash"));
        assert_eq!(inp.tool_input.as_deref(), Some("echo first"));
        let live = a.live().unwrap();
        assert_eq!(live.tool.as_deref(), Some("Bash"));
        assert_eq!(live.detail.as_deref(), Some("echo first"));
        assert_eq!(live.src.as_deref(), Some("hook"));
        assert_eq!(live.replyable, Some(true));
    }

    #[test]
    fn permission_boilerplate_suppressed_when_request_active() {
        let mut a = Agent::blank("claude", "waiting", "hook");
        a.message = Some("Claude needs your permission to use AskUserQuestion".into());
        a.requests = vec![Request {
            id: "q1".into(),
            tool: "AskUserQuestion".into(),
            summary: Some("Which database?".into()),
            req_kind: "question",
            key: "k1".into(),
            choices: vec!["Postgres".into()],
            questions: vec![],
        }];
        assert_eq!(a.summary(), None, "boilerplate must not become summary when request is active");
        let inp = a.summary_input();
        assert_eq!(inp.message, None, "boilerplate must not be fed to summarizer");
        assert!(!inp.permission, "AskUserQuestion is a question, not a tool permission");

        // A real Haiku rewrite still shows in summary().
        a.rewrite = Some("Pick PostgreSQL or SQLite for storage.".into());
        assert_eq!(a.summary().as_deref(), Some("Pick PostgreSQL or SQLite for storage."));

        // Without active requests, message still falls back normally (backwards compat).
        a.rewrite = None;
        a.requests.clear();
        assert_eq!(a.summary().as_deref(), Some("Claude needs your permission to use AskUserQuestion"));
    }

    #[test]
    fn parse_answers_validation() {
        assert_eq!(parse_answers(&json!({})).unwrap(), None);
        assert_eq!(parse_answers(&json!({"answers": null})).unwrap(), None);
        let ok = parse_answers(&json!({"answers": {"Which DB?": "Postgres\t(primary)\nOK\x1b[31m"}})).unwrap().unwrap();
        assert_eq!(ok["Which DB?"], "Postgres\t(primary)\nOK[31m");

        // Rejects non-object, non-string values, empty keys, > 8 entries, > 512 chars.
        assert!(parse_answers(&json!({"answers": ["a"]})).is_err());
        assert!(parse_answers(&json!({"answers": {"q": 123}})).is_err());
        assert!(parse_answers(&json!({"answers": {"   ": "yes"}})).is_err());
        assert!(parse_answers(&json!({"answers": {"q": "x".repeat(513)}})).is_err());
        let mut too_many = serde_json::Map::new();
        for i in 0..9 {
            too_many.insert(format!("Q{i}"), json!("A"));
        }
        assert!(parse_answers(&json!({"answers": too_many})).is_err());
    }

    #[test]
    fn paste_worker_holds_weak_pane_stops_on_close_and_drops_pane_cleanly() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let info = PaneInfo {
                pane: 42,
                pid: 1,
                command: vec!["/bin/sh".into()],
                cols: 80,
                rows: 24,
                seq_start: 0,
                seq_end: 0,
                resizes: vec![],
                exited: None,
            };
            let pane = Arc::new(Mutex::new(Pane::new(&info, 100, false, 64 << 10)));
            let weak = Arc::downgrade(&pane);
            let (holder_tx, mut holder_rx) = mpsc::unbounded_channel::<Vec<u8>>();
            let holder = HolderTx { tx: holder_tx, queued: Arc::new(AtomicUsize::new(0)) };
            let (tx, rx) = mpsc::channel(crate::paste::PASTE_QUEUE_CAP);
            pane.lock().unwrap().paste_tx = Some(tx.clone());
            pane.lock().unwrap().paste_pending = 1;

            let handle = tokio::spawn(run_paste_worker(std::sync::Weak::new(), holder, 42, weak.clone(), rx));
            // Worker holds only a Weak reference — never inflates Arc::strong_count!
            assert_eq!(Arc::strong_count(&pane), 1);

            // Simulate pane close (`hang_up`): clearing paste_tx and setting closing stops worker immediately.
            {
                let mut g = pane.lock().unwrap();
                g.closing = true;
                g.paste_tx = None;
                g.paste_pending = 0;
            }
            tx.send(vec![b'x'; 32 * 1024]).await.unwrap();
            drop(tx);
            tokio::time::timeout(Duration::from_secs(1), handle).await.expect("worker must exit promptly").unwrap();
            assert!(holder_rx.try_recv().is_err(), "closed pane must not stream chunks");

            // Dropping the sole Arc drops Pane completely (zero Arc cycle leak).
            drop(pane);
            assert!(weak.upgrade().is_none(), "Pane must be deallocated cleanly");
        });
    }
}
