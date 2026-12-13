//! Push alerts to phones (docs/push.md): `push.*` requests, registrations in `push.json`, and
//! the sender: an HPKE-sealed record per attention rise, POSTed to the phone's relay, with
//! coalescing, rate limits and retries.

use std::collections::{BTreeSet, HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use base64::Engine;
use hpke::{aead::ChaCha20Poly1305, kdf::HkdfSha256, kem::X25519HkdfSha256, Deserializable, Kem, OpModeR, OpModeS, Serializable};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

pub const INFO: &[u8] = b"clotho push v1";
const MAX_MSG: usize = 400;
const PER_DEVICE_HOUR: usize = 60;
const CLEAR_PER_DEVICE_HOUR: usize = 15;
pub const PUSH_LOG_MAX: usize = 200;
pub const MAX_NY: usize = 16;
pub const MAX_BATCH: usize = 4;
const MAX_GC: usize = 32;
const MAX_BATCH_TB: usize = 48;
const MAX_BATCH_SM: usize = 120;
const MAX_QS_Q: usize = 360;
const MAX_QS_H: usize = 64;
const MAX_QS_L: usize = 140;
const MAX_QS_D: usize = 160;

/// Timings, shortened by `CLOTHOD_TEST_PUSH_FAST` so tests don't wait minutes.
struct Timing {
    per_pane: Duration,
    /// Live Activity updates: at most one per activity this often (the latest state wins).
    activity_gap: Duration,
    /// Apple ends a Live Activity after 8 hours; its token is dropped then.
    activity_ttl: Duration,
    backoff: Duration,
    backoff_max: Duration,
    give_up: Duration,
    /// Debounce window for HPKE-encrypted `/v1/clear` background pushes (4s prod).
    clear_debounce: Duration,
    /// Workspace coalescing window for Tier-2 `review` turns (5s prod).
    review_coalesce: Duration,
}

fn ms_env(k: &str) -> Option<Duration> {
    std::env::var(k).ok().and_then(|v| v.parse().ok()).map(Duration::from_millis)
}

fn timing() -> Timing {
    if std::env::var_os("CLOTHOD_TEST_PUSH_FAST").is_some() {
        let ms = Duration::from_millis;
        let ttl = ms_env("CLOTHOD_TEST_ACTIVITY_TTL_MS").unwrap_or(Duration::from_secs(8 * 3600));
        let clear_debounce = ms_env("CLOTHOD_TEST_CLEAR_DEBOUNCE_MS").unwrap_or(ms(150));
        let review_coalesce = ms_env("CLOTHOD_TEST_COALESCE_MS").unwrap_or(Duration::ZERO);
        return Timing { per_pane: ms(1000), activity_gap: ms(1000), activity_ttl: ttl, backoff: ms(100), backoff_max: ms(400), give_up: ms(3000), clear_debounce, review_coalesce };
    }
    let s = Duration::from_secs;
    let clear_debounce = ms_env("CLOTHOD_TEST_CLEAR_DEBOUNCE_MS").unwrap_or(s(4));
    let review_coalesce = ms_env("CLOTHOD_TEST_COALESCE_MS").unwrap_or(s(5));
    Timing { per_pane: s(30), activity_gap: s(10), activity_ttl: s(8 * 3600), backoff: s(2), backoff_max: s(60), give_up: s(600), clear_debounce, review_coalesce }
}

/// Canonical 3-tier alert classification (feature `alerts.v2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AlertTier {
    Action,
    Review,
    Passive,
}

impl AlertTier {
    pub fn as_str(self) -> &'static str {
        match self {
            AlertTier::Action => "action",
            AlertTier::Review => "review",
            AlertTier::Passive => "passive",
        }
    }

    /// Compact encrypted wire token (`tr`).
    pub fn wire(self) -> Option<&'static str> {
        match self {
            AlertTier::Action => Some("a"),
            AlertTier::Review => Some("r"),
            AlertTier::Passive => None,
        }
    }
}

/// One coalesced Tier-2 `review` entry in an encrypted push's `batch` array.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatchItem {
    pub p: u64,
    pub tb: String,
    pub k: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sm: Option<String>,
}

/// Compact structured option inside an encrypted push's `qs` array (feature `agent.questions`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushQuestionOption {
    pub l: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub d: Option<String>,
}

/// Compact structured question inside an encrypted push's `qs` array (feature `agent.questions`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushQuestion {
    pub q: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub h: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub ms: bool,
    pub o: Vec<PushQuestionOption>,
}

impl PushQuestion {
    /// Convert structured `AgentQuestion`s into compact push `qs`.
    /// Never truncates question keys (`q`) or option labels (`l`), and never emits a partial
    /// subset: if counts exceed caps or any `q`/`l` exceeds its byte cap (e.g. long multi-byte
    /// UTF-8), returns an empty `Vec` so `qs` is omitted whole and clients fall back to `choices`
    /// or full RPC fetch. Display-only `h` and `d` are safely trimmed to their caps.
    pub fn from_agent_questions(questions: &[crate::agents::AgentQuestion]) -> Vec<PushQuestion> {
        if questions.is_empty() || questions.len() > crate::agents::MAX_QUESTIONS {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(questions.len());
        for q in questions {
            if q.question.is_empty() || q.question.len() > MAX_QS_Q || q.options.len() > crate::agents::MAX_QUESTION_OPTIONS {
                return Vec::new();
            }
            let h = q.header.as_deref().map(|h| cut_to(h, MAX_QS_H)).filter(|h| !h.is_empty());
            let mut o = Vec::with_capacity(q.options.len());
            for opt in &q.options {
                if opt.label.is_empty() || opt.label.len() > MAX_QS_L {
                    return Vec::new();
                }
                let d = opt.description.as_deref().map(|d| cut_to(d, MAX_QS_D)).filter(|d| !d.is_empty());
                o.push(PushQuestionOption { l: opt.label.clone(), d });
            }
            out.push(PushQuestion { q: q.question.clone(), h, ms: q.multi_select, o });
        }
        out
    }
}

/// Validate and trim display-only fields (`h`, `d`) on `PushQuestion`s without ever truncating
/// exact-match question keys (`q`) or option labels (`l`). Returns empty (omitting `qs` whole)
/// if any question/option exceeds bounds.
fn sanitize_push_questions(questions: &[PushQuestion]) -> Vec<PushQuestion> {
    if questions.is_empty() || questions.len() > crate::agents::MAX_QUESTIONS {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(questions.len());
    for q in questions {
        if q.q.is_empty() || q.q.len() > MAX_QS_Q || q.o.len() > crate::agents::MAX_QUESTION_OPTIONS {
            return Vec::new();
        }
        let h = q.h.as_deref().map(|h| cut_to(h, MAX_QS_H)).filter(|h| !h.is_empty());
        let mut o = Vec::with_capacity(q.o.len());
        for opt in &q.o {
            if opt.l.is_empty() || opt.l.len() > MAX_QS_L {
                return Vec::new();
            }
            let d = opt.d.as_deref().map(|d| cut_to(d, MAX_QS_D)).filter(|d| !d.is_empty());
            o.push(PushQuestionOption { l: opt.l.clone(), d });
        }
        out.push(PushQuestion { q: q.q.clone(), h, ms: q.ms, o });
    }
    out
}

pub struct Error {
    pub code: &'static str,
    pub message: String,
}

fn bad(message: impl Into<String>) -> Error {
    Error { code: "bad_request", message: message.into() }
}

/// What a pane's agent says when it asks for the user.
#[derive(Clone, Default)]
pub struct Alert {
    pub kind: String,
    pub state: String,
    /// What the agent says: for `done` the start of its last reply, for `waiting` the prompt
    /// it shows, for `error` the error.
    pub message: Option<String>,
    pub since: f64,
    /// The user's prompt that started this turn (first line), if they typed it.
    pub prompt: Option<String>,
    /// For `waiting`: the tool it asks about ("Bash") and its key input ("npm test").
    pub tool: Option<String>,
    pub tool_input: Option<String>,
    /// For `waiting` on a permission request: its id, for `agent.decide` (Allow/Deny).
    pub request: Option<String>,
    /// For `done` and `error`: seconds since the turn started.
    pub duration: Option<u64>,
    pub workspace_id: Option<u64>,
    pub workspace: Option<String>,
    pub tab: Option<String>,
    /// The agent's directory's name: the project.
    pub project: Option<String>,
    /// `message` (or, without one, the tool it asks about) as one or two plain sentences: a
    /// small model's rewrite (crate::summary), else the message cleaned of Markdown.
    pub summary: Option<String>,
    /// Whether the user has something to do (true for `waiting` and `error`; for `done` the
    /// rewrite's or the heuristic's call). None: not known.
    pub needs_user: Option<bool>,
    /// Canonical alert tier (feature `alerts.v2`). None for `push.test` and legacy callers.
    pub tier: Option<AlertTier>,
    /// True when `watch_once` or `notify_done` upgrades a `review` turn to active delivery
    /// (omits `silent: true` and skips workspace coalescing).
    pub active_review: bool,
    /// Agent source ("hook", "detected", "osc"), so iOS stops guessing from `k`.
    pub src: Option<String>,
    /// `message` and `summary` came from the pane's output (the agent's `plain_text`): shown
    /// as they came, never as markup.
    pub plain: bool,
    /// Whether the agent accepts replies from clients/notifications.
    pub replyable: Option<bool>,
    /// Compact git diff summary (e.g. "+128 -32 · 6f", <= 32 chars).
    pub git_changes: Option<String>,
    /// Structured choices from `AskUserQuestion` (omitted when empty).
    pub choices: Vec<String>,
    /// Compact permission request kind (`"q"` | `"p"` | `"t"`, feature `agent.questions`).
    pub req_kind: Option<String>,
    /// Compact structured questions from `AskUserQuestion` (omitted when empty, feature `agent.questions`).
    pub questions: Vec<PushQuestion>,
    /// Current Tier-1 (`action`) pane IDs on this machine (<= 16), for NSE reconciliation.
    pub ny: Option<Vec<u64>>,
    /// Coalesced Tier-2 `review` turns in the same workspace (<= 4).
    pub batch: Vec<BatchItem>,
    /// Internal rewrite-downgrade policy hints (never serialized into push payloads): if a
    /// pending rewrite flips `needs_user` from `true` to `false` on a `done` turn, drop/quiet
    /// immediately without racing `await_rewrite`.
    pub drop_if_not_needed: Option<&'static str>,
    pub quiet_if_not_needed: bool,
    pub active_if_not_needed: bool,
}

fn default_done_push() -> String {
    "auto".into()
}

impl Alert {
    /// Just the basics (the test alert, older callers).
    pub fn basic(kind: &str, state: &str, message: Option<String>, since: f64) -> Alert {
        Alert { kind: kind.into(), state: state.into(), message, since, ..Default::default() }
    }
}

#[derive(Clone, Serialize, Deserialize)]
struct Reg {
    device: String,
    handle: String,
    key: String,
    label: String,
    relay: String,
    env: String,
    created: f64,
    #[serde(default)]
    last_error: Option<String>,
    /// The relay refused the handle (400/403); skipped until the phone registers again.
    #[serde(default)]
    blocked: bool,
    /// Opt-in encrypted `/v1/clear` background pushes for stale alert dismissal.
    #[serde(default)]
    clear_enabled: bool,
    /// Per-device policy for Tier-2 `review` (`done`) pushes: "auto" | "always" | "never".
    #[serde(default = "default_done_push")]
    done_push: String,
}

#[derive(Default)]
struct PaneState {
    attention: bool,
    /// Bumped on every rise, so a queued or retried push for an older rise can tell.
    rise: u64,
    last_sent: Option<Instant>,
    /// The rise whose push waits out the per-pane interval (a task sends it then).
    delayed: Option<u64>,
    /// The current rise is quiet: the user is at the pane (no push for it, now or delayed).
    quiet: bool,
    alert: Option<Alert>,
    /// The push for this rise waits because the user is at the Mac (see [`Push::attention`]):
    /// the rise and when the hold ends (unix seconds, so the daemon can store it:
    /// [`Push::held_until`]). Cleared when it is sent or dropped.
    held: Option<(u64, f64)>,
    /// The held alert was replaced ([`Push::refresh`]): the rewrite the hold waits for is of
    /// the earlier message, and is not put into it.
    rewrite_stale: bool,
    /// The current rise's push has not gone out yet: it is held, waits for its rewrite, or
    /// waits out the per-pane interval. Until it goes, [`Push::refresh`] can replace its alert.
    pending: bool,
    /// `true` while an unheld push was announced to `hold_changed` so holder meta persists
    /// `push_pending` (and clears it once sent or dropped).
    persisted_pending: bool,
}

/// A Live Activity following one pane's agent on one phone (`push.activity`).
#[derive(Clone, Serialize, Deserialize)]
struct Activity {
    pane: u64,
    device: String,
    token: String,
    env: String,
    created: f64,
    #[serde(default)]
    last_error: Option<String>,
}

/// What a Live Activity shows (docs/push.md, Live Activity): the agent's state and times, and
/// the detail notifications carry. That text goes in the clear to the relay and Apple (the user's
/// choice, PLAN.md "Live Activity detail").
#[derive(Clone, Debug, PartialEq, Default)]
pub struct Live {
    pub kind: String,
    /// running, waiting, done or error.
    pub state: String,
    /// When the current state began (unix seconds).
    pub since: u64,
    /// When the turn began, else `since`: the activity's elapsed timer.
    pub started: u64,
    /// The tool it's in or asks about ("Bash"), for running and waiting.
    pub tool: Option<String>,
    /// That tool's key input: the command or file path.
    pub detail: Option<String>,
    /// Done: its last message. Error: the error. Waiting: what it asks.
    pub msg: Option<String>,
    /// Agent source ("hook", "detected", "osc").
    pub src: Option<String>,
    /// Whether the agent accepts replies.
    pub replyable: Option<bool>,
}

/// The relay's limits on the detail keys (it refuses more with a 400). Counted in bytes of the
/// key's JSON string, escapes included: at least the UTF-16 units the relay counts, and the
/// three together stay well inside its 1024-byte content cap.
pub const LIVE_TOOL_MAX: usize = 64;
pub const LIVE_DETAIL_MAX: usize = 200;
pub const LIVE_MSG_MAX: usize = 300;

/// One line of text for an activity: control characters and line separators become spaces, runs of space fold,
/// and it's cut to `max` bytes as a JSON string (without its quotes), ending "…" when cut.
/// None when nothing is left.
pub fn live_text(text: &str, max: usize) -> Option<String> {
    let mut line = String::new();
    for c in text.chars() {
        let c = if c.is_control() || c == '\u{2028}' || c == '\u{2029}' { ' ' } else { c };
        if c == ' ' && (line.is_empty() || line.ends_with(' ')) {
            continue;
        }
        line.push(c);
    }
    let line = line.trim_end();
    if line.is_empty() {
        return None;
    }
    let size = |c: char| match c {
        '"' | '\\' => 2,
        c => c.len_utf8(),
    };
    if line.chars().map(size).sum::<usize>() <= max {
        return Some(line.to_string());
    }
    let mut out = String::new();
    let mut used = 3; // "…"
    for c in line.chars() {
        if used + size(c) > max {
            break;
        }
        used += size(c);
        out.push(c);
    }
    Some(format!("{}…", out.trim_end()))
}

impl Live {
    fn content(&self) -> Value {
        // The relay takes `^[a-z][a-z0-9_-]{0,31}$`: a reported kind is any short text.
        let mut kind: String = self.kind.to_ascii_lowercase().chars().map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '-' }).take(32).collect();
        if !kind.starts_with(|c: char| c.is_ascii_lowercase()) {
            kind = "other".into();
        }
        let mut c = json!({"state": self.state, "kind": kind, "since": self.since, "started": self.started});
        // Optional, and left out when absent: older apps decode the four keys above.
        let tool = self.tool.as_deref().filter(|t| (1..=LIVE_TOOL_MAX).contains(&t.len()) && t.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.:-".contains(&b)));
        let detail = self.detail.as_deref().and_then(|d| live_text(d, LIVE_DETAIL_MAX));
        let msg = self.msg.as_deref().and_then(|m| live_text(m, LIVE_MSG_MAX));
        for (k, v) in [("tool", tool.map(str::to_string)), ("detail", detail), ("msg", msg)] {
            if let Some(v) = v {
                c[k] = json!(v);
            }
        }
        if let Some(src) = self.src.as_deref().filter(|s| matches!(*s, "hook" | "detected" | "osc")) {
            c["src"] = json!(src);
        }
        if let Some(replyable) = self.replyable {
            c["replyable"] = json!(replyable);
        }
        c
    }

    fn ended(&self) -> bool {
        matches!(self.state.as_str(), "done" | "error")
    }
}

/// Sending state per activity (not stored).
#[derive(Default)]
struct ActivitySend {
    last_sent: Option<Instant>,
    /// A timer will send the latest state at the end of the gap.
    pending: bool,
    /// The content last sent, so an unchanged state isn't sent again.
    sent: Option<Live>,
    /// The last `timestamp` sent: APNs drops updates that aren't newer.
    timestamp: u64,
}

/// One privacy-safe push decision entry for `push.log` (ZERO plaintext messages, commands,
/// summaries, prompts, workspaces, tabs, or machine labels).
#[derive(Clone, Debug, Serialize)]
pub struct PushLogEntry {
    pub at: f64,
    pub decision: String,
    pub pane: u64,
    pub agent: String,
    pub state: String,
    pub tier: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub silent: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub devices: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Default)]
struct Inner {
    activities: Vec<Activity>,
    /// Each pane's agent as an activity shows it (None: no agent, or one it can't show).
    live: HashMap<u64, Live>,
    activity_send: HashMap<(u64, String), ActivitySend>,
    regs: Vec<Reg>,
    panes: HashMap<u64, PaneState>,
    /// Panes a client closed whose process has not ended yet ([`Push::pane_closing`]): nothing
    /// rises for them any more. Gone from here with the pane ([`Push::pane_gone`]).
    closing: std::collections::HashSet<u64>,
    sent: HashMap<String, VecDeque<Instant>>,
    /// Per-device `/v1/clear` timestamps (capped at `CLEAR_PER_DEVICE_HOUR` = 15/hr/handle).
    clear_sent: HashMap<String, VecDeque<Instant>>,
    /// Panes currently in Tier-1 (`action`) attention, for `ny` reconciliation.
    action_panes: BTreeSet<u64>,
    /// Panes cleared during the current 4s `/v1/clear` debounce window.
    pending_clears: BTreeSet<u64>,
    clear_armed: bool,
    /// Connected clients currently in foreground on a registered `device_id` (suppresses APNs).
    foreground_devices: HashMap<u64, String>,
    /// Workspace-scoped 5s coalescing queues for Tier-2 `review` alerts: wid -> [(pane, rise, alert)].
    review_batches: HashMap<u64, Vec<(u64, u64, Alert)>>,
    /// Privacy-safe decision ring buffer (`push.log`).
    log: VecDeque<PushLogEntry>,
}

pub struct Push {
    path: PathBuf,
    inner: Mutex<Inner>,
    /// How many panes are held, so [`Push::seen`] (called per keystroke) costs one load when
    /// none is.
    held: AtomicUsize,
    /// How many Tier-2 `review` entries are currently queued in `review_batches`, so
    /// [`Push::seen`] stays lock-free when neither held nor batched while cancelling batches.
    batched: AtomicUsize,
    /// Called whenever a hold begins or ends (the daemon stores its state then, so a restart
    /// neither loses a held push nor sends one a second time).
    hold_changed: std::sync::OnceLock<Box<dyn Fn() + Send + Sync>>,
}

/// A plain finished turn: delivered without a sound (`silent` on `/v1/push`).
fn silent(a: &Alert) -> bool {
    match a.tier {
        Some(AlertTier::Review) => !a.active_review,
        Some(AlertTier::Action) => false,
        Some(AlertTier::Passive) => true,
        None => a.state == "done" && a.needs_user == Some(false),
    }
}

fn safe_word(w: &str) -> String {
    let w: String = w.chars().take(32).map(|c| if c.is_ascii_alphanumeric() || c == '_' || c == '-' { c } else { '-' }).collect();
    if w.is_empty() { "-".into() } else { w }
}

/// One push decision for clothod.log:
/// `push <sent|held|dropped> pane=<id> agent=<kind> state=<state> label=<needs-you|done|unknown>
/// [silent] [devices=<n>] [reason=<...>]`. Never the alert's texts or the machine's label.
fn decision(what: &str, pane: u64, kind: &str, state: &str, needs_user: Option<bool>, is_silent: bool, devices: Option<usize>, reason: Option<&str>) -> String {
    let label = match needs_user {
        Some(true) => "needs-you",
        Some(false) => "done",
        None => "unknown",
    };
    let mut line = format!("push {what} pane={pane} agent={} state={} label={label}", safe_word(kind), safe_word(state));
    // Only a push that went out was silent.
    if what == "sent" && is_silent {
        line.push_str(" silent");
    }
    if let Some(n) = devices {
        line.push_str(&format!(" devices={n}"));
    }
    if let Some(r) = reason {
        line.push_str(&format!(" reason={r}"));
    }
    line
}

fn push_log_entry(g: &mut Inner, what: &str, pane: u64, kind: &str, state: &str, tier: Option<AlertTier>, needs_user: Option<bool>, is_silent: bool, devices: Option<usize>, reason: Option<&str>) {
    let label = match needs_user {
        Some(true) => "needs-you",
        Some(false) => "done",
        None => "unknown",
    };
    let tier_str = tier.map(AlertTier::as_str).unwrap_or_else(|| match (state, needs_user) {
        ("waiting" | "error", _) | ("done", Some(true)) => "action",
        ("done", Some(false)) => "review",
        _ => "unknown",
    });
    if g.log.len() >= PUSH_LOG_MAX {
        g.log.pop_front();
    }
    g.log.push_back(PushLogEntry {
        at: unix_now(),
        decision: what.into(),
        pane,
        agent: safe_word(kind),
        state: safe_word(state),
        tier: tier_str.into(),
        label: label.into(),
        silent: (what == "sent" && is_silent).then_some(true),
        devices,
        reason: reason.map(String::from),
    });
}

/// Log a decision about `alert` (None: an agent that is gone) to both `clothod.log` and `push.log`.
fn log_alert_in(g: &mut Inner, what: &str, pane: u64, alert: Option<&Alert>, devices: Option<usize>, reason: Option<&str>) {
    let (kind, state, nu, tier, is_silent) = alert
        .map(|a| (a.kind.as_str(), a.state.as_str(), a.needs_user, a.tier, silent(a)))
        .unwrap_or(("-", "-", None, None, false));
    push_log_entry(g, what, pane, kind, state, tier, nu, is_silent, devices, reason);
    crate::log::line(decision(what, pane, kind, state, nu, is_silent, devices, reason));
}

fn unix_now() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// First 32 hex digits of SHA-256(label + "/" + pane): stable per pane, so alerts replace each other.
pub fn collapse_id(label: &str, pane: u64) -> String {
    Sha256::digest(format!("{label}/{pane}").as_bytes())[..16].iter().map(|b| format!("{b:02x}")).collect()
}

/// First 32 hex digits of SHA-256(label + "/clear"): per-machine collapse id for `/v1/clear`,
/// never colliding with any numeric pane's alert collapse id.
pub fn clear_collapse_id(label: &str) -> String {
    Sha256::digest(format!("{label}/clear").as_bytes())[..16].iter().map(|b| format!("{b:02x}")).collect()
}

fn public_key(b64: &str) -> Option<<X25519HkdfSha256 as Kem>::PublicKey> {
    let raw = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
    <X25519HkdfSha256 as Kem>::PublicKey::from_bytes(&raw).ok()
}

/// HPKE base mode to `key`: `base64(enc || ct)`.
pub fn seal(key_b64: &str, plaintext: &[u8], aad: &[u8]) -> Option<String> {
    let pk = public_key(key_b64)?;
    let (enc, ct) = hpke::single_shot_seal::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeS::Base, &pk, INFO, plaintext, aad).ok()?;
    let mut out = enc.to_bytes().to_vec();
    out.extend_from_slice(&ct);
    Some(base64::engine::general_purpose::STANDARD.encode(out))
}

/// The phone's side of [`seal`], for tests.
pub fn open(private_b64: &str, ciphertext_b64: &str, aad: &[u8]) -> Option<Vec<u8>> {
    let b64 = base64::engine::general_purpose::STANDARD;
    let sk = <X25519HkdfSha256 as Kem>::PrivateKey::from_bytes(&b64.decode(private_b64).ok()?).ok()?;
    let data = b64.decode(ciphertext_b64).ok()?;
    let (enc, ct) = data.split_at_checked(32)?;
    let enc = <X25519HkdfSha256 as Kem>::EncappedKey::from_bytes(enc).ok()?;
    hpke::single_shot_open::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(&OpModeR::Base, &sk, &enc, INFO, ct, aad).ok()
}

/// The record a phone decrypts: `{"v":1, "m", "p", "k", "s", "msg", "t"}`, plus what of
/// `w`, `wid`, `tb`, `pj`, `q`, `tool`, `cmd`, `sm`, `d`, `rq`, `nu`, and v2 fields (`tr`, `src`,
/// `pt`, `replyable`, `gc`, `choices`, `rk`, `qs`, `ny`, `batch`) the alert has (docs/push.md).
///
/// Each text is first held to its own cap (bytes, on a char boundary). If the record would still
/// pass MAX_RECORD padded (long names, escape-heavy text), optional batch, `qs` (dropping
/// descriptions, then headers, then omitting `qs` so no partial question set is sent), choices,
/// and then texts are trimmed in order until it fits: `batch`, `qs`, `choices`, `msg`, `q`,
/// `cmd`, `sm`, `gc`, `pj`, `tb`, `w`, and last the label `m`.
fn plaintext(label: &str, pane: u64, a: &Alert) -> Vec<u8> {
    let cut = cut_to;
    let capped = |t: &Option<String>, max: usize| t.as_deref().map(|t| cut(t, max));
    // In cutting order; the label (`m`) goes last.
    let mut texts: Vec<(&str, Option<String>)> = vec![
        ("msg", capped(&a.message, MAX_MSG)),
        ("q", capped(&a.prompt, MAX_PROMPT)),
        ("cmd", capped(&a.tool_input, MAX_TOOL_INPUT)),
        ("sm", capped(&a.summary, MAX_SUMMARY)),
        ("gc", a.git_changes.as_deref().map(|g| g.chars().take(MAX_GC).collect::<String>()).filter(|g| !g.is_empty())),
        ("pj", capped(&a.project, MAX_NAME)),
        ("tb", capped(&a.tab, MAX_NAME)),
        ("w", capped(&a.workspace, MAX_NAME)),
    ];
    let mut choices: Vec<String> = a.choices.iter().take(crate::agents::MAX_CHOICES).map(|c| cut(c, 120)).filter(|c| !c.is_empty()).collect();
    let mut qs: Vec<PushQuestion> = sanitize_push_questions(&a.questions);
    let mut batch: Vec<BatchItem> = a
        .batch
        .iter()
        .take(MAX_BATCH)
        .map(|b| BatchItem {
            p: b.p,
            tb: cut(&b.tb, MAX_BATCH_TB),
            k: cut(&b.k, 32),
            sm: b.sm.as_deref().map(|s| cut(s, MAX_BATCH_SM)).filter(|s| !s.is_empty()),
        })
        .collect();
    let ny: Option<Vec<u64>> = a.ny.as_ref().map(|v| v.iter().copied().take(MAX_NY).collect());
    let mut label = label.to_string();
    let record = |label: &str, texts: &[(&str, Option<String>)], choices: &[String], qs: &[PushQuestion], batch: &[BatchItem]| {
        let mut v = json!({"v": 1, "m": label, "p": pane, "k": a.kind, "s": a.state, "msg": texts[0].1, "t": a.since});
        for (k, t) in &texts[1..] {
            if let Some(t) = t {
                v[*k] = json!(t);
            }
        }
        if let Some(id) = a.workspace_id {
            v["wid"] = json!(id);
        }
        if let Some(tool) = &a.tool {
            v["tool"] = json!(cut(tool, MAX_NAME));
        }
        if let Some(d) = a.duration {
            v["d"] = json!(d);
        }
        if let Some(r) = &a.request {
            v["rq"] = json!(cut(r, 64));
        }
        if let Some(nu) = a.needs_user {
            v["nu"] = json!(nu);
        }
        if let Some(tr) = a.tier.and_then(AlertTier::wire) {
            v["tr"] = json!(tr);
        }
        if let Some(src) = a.src.as_deref().filter(|s| matches!(*s, "hook" | "detected" | "osc")) {
            v["src"] = json!(src);
        }
        if a.plain {
            v["pt"] = json!(true);
        }
        if let Some(replyable) = a.replyable {
            v["replyable"] = json!(replyable);
        }
        if !choices.is_empty() {
            v["choices"] = json!(choices);
        }
        if let Some(rk) = a.req_kind.as_deref().filter(|s| matches!(*s, "q" | "p" | "t")) {
            v["rk"] = json!(rk);
        }
        if !qs.is_empty() {
            v["qs"] = json!(qs);
        }
        if let Some(ny) = &ny {
            v["ny"] = json!(ny);
        }
        if !batch.is_empty() {
            v["batch"] = json!(batch);
        }
        v
    };
    let pad_key = r#","pad":"""#.len();
    // At most MAX_RECORD padded (the relay refuses bigger ciphertexts).
    loop {
        let len = serde_json::to_vec(&record(&label, &texts, &choices, &qs, &batch)).unwrap().len() + pad_key;
        if len <= MAX_RECORD {
            break;
        }
        if let Some(item) = batch.iter_mut().find(|b| b.sm.as_ref().is_some_and(|s| !s.is_empty())) {
            item.sm = item.sm.as_deref().map(|s| cut(s, s.len() / 2)).filter(|s| !s.is_empty());
        } else if !batch.is_empty() {
            batch.pop();
        } else if qs.iter().any(|q| q.o.iter().any(|o| o.d.is_some())) {
            for q in &mut qs {
                for o in &mut q.o {
                    o.d = None;
                }
            }
        } else if qs.iter().any(|q| q.h.is_some()) {
            for q in &mut qs {
                q.h = None;
            }
        } else if !qs.is_empty() {
            qs.clear();
        } else if !choices.is_empty() {
            choices.pop();
        } else if let Some((_, t)) = texts.iter_mut().find(|(_, t)| t.as_ref().is_some_and(|t| !t.is_empty())) {
            *t = t.as_deref().map(|t| cut(t, t.len() / 2));
        } else {
            label = cut(&label, label.len() / 2);
        }
    }
    let mut v = record(&label, &texts, &choices, &qs, &batch);
    // Padded to a multiple of PAD_TO bytes with a `pad` of spaces, so the ciphertext's length
    // (which the relay and APNs see) doesn't tell how long the texts are.
    let len = serde_json::to_vec(&v).unwrap().len() + pad_key;
    v["pad"] = json!(" ".repeat(len.div_ceil(PAD_TO) * PAD_TO - len));
    serde_json::to_vec(&v).unwrap()
}

/// Encrypted `/v1/clear` plaintext: `{"v":2,"op":"clear","m":<label>,"cleared":[...],"ny":[...],"pad":"..."}`,
/// always padded strictly to 1024 bytes (`PAD_TO`) so ciphertext is 1432 base64 chars (<= relay's 1600 cap).
pub fn clear_plaintext(label: &str, cleared: &[u64], ny: &[u64]) -> Vec<u8> {
    let mut label = cut_to(label, 500);
    let mut cleared: Vec<u64> = cleared.iter().copied().take(MAX_NY).collect();
    let ny: Vec<u64> = ny.iter().copied().take(MAX_NY).collect();
    let pad_key = r#","pad":"""#.len();
    let make = |label: &str, cleared: &[u64]| json!({"v": 2, "op": "clear", "m": label, "cleared": cleared, "ny": ny});
    loop {
        let len = serde_json::to_vec(&make(&label, &cleared)).unwrap().len() + pad_key;
        if len <= PAD_TO {
            break;
        }
        if cleared.len() > 1 {
            cleared.pop();
        } else if !label.is_empty() {
            label = cut_to(&label, label.len() / 2);
        } else {
            break;
        }
    }
    let mut v = make(&label, &cleared);
    let len = serde_json::to_vec(&v).unwrap().len() + pad_key;
    v["pad"] = json!(" ".repeat(PAD_TO.saturating_sub(len)));
    serde_json::to_vec(&v).unwrap()
}

/// `m` cut to at most `max` bytes, on a char boundary.
fn cut_to(m: &str, max: usize) -> String {
    let mut end = m.len().min(max);
    while !m.is_char_boundary(end) {
        end -= 1;
    }
    m[..end].to_string()
}

/// A single symbol a program puts before its title: Claude Code's ✳ ✶ ✻ ✽ ✢, braille spinners,
/// · * • and other symbol characters. Never a letter, digit or ordinary punctuation like "(" or
/// "#". The apps' rule (ClothoKit, Pane.isStatusGlyph): the first three ranges and `·*•` are
/// theirs exactly; they then take every non-ASCII character of the Unicode categories So and Sm,
/// which is given here by the blocks that hold those (std has no category table).
fn is_status_glyph(c: char) -> bool {
    match c as u32 {
        0x2800..=0x28FF => true,                   // braille (spinners)
        0x2600..=0x27BF => true, // dingbats, misc symbols (✳ ✶ ✻ ✽ ✢, ★)
        0x25A0..=0x25FF => true,                   // geometric shapes (● ◐ ▶)
        0xB7 | 0x2A | 0x2022 => true,              // · * •
        // So and Sm in Latin-1: ¦ © ¬ ® ° ± × ÷
        0xA6 | 0xA9 | 0xAC | 0xAE | 0xB0 | 0xB1 | 0xD7 | 0xF7 => true,
        // Brackets (Ps, Pe) inside the symbol blocks below.
        0x2308..=0x230B | 0x2329..=0x232A | 0x27C5..=0x27C6 | 0x27E6..=0x27EF | 0x2983..=0x2998 | 0x29D8..=0x29DB | 0x29FC..=0x29FD => false,
        0x2190..=0x23FF => true, // arrows, mathematical operators, miscellaneous technical
        0x2400..=0x244A => true, // control pictures, OCR
        0x2500..=0x259F => true, // box drawing, block elements
        0x27C0..=0x27FF => true, // miscellaneous mathematical symbols A, supplemental arrows A
        0x2900..=0x2BFF => true, // supplemental arrows B, mathematical symbols and operators, symbols and arrows
        0x1F000..=0x1F3FA | 0x1F400..=0x1FAFF => true, // pictographs and emoji (not the skin tone modifiers)
        _ => false,
    }
}

/// A pane's title as people should see it (the apps' `Pane.displayTitle`): a leading status
/// glyph and its space are dropped, and a bare "Claude Code" says less than the folder, so it
/// becomes the cwd's name. None: no title at all.
fn display_title(title: Option<&str>, cwd: Option<&str>) -> Option<String> {
    // What Swift's `.whitespaces` trims: spaces of every kind and tabs, not line breaks.
    let blank = |c: char| c.is_whitespace() && !matches!(c, '\n' | '\u{b}' | '\u{c}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}');
    let mut text = title?.trim_matches(blank);
    let mut chars = text.chars();
    let first = chars.next()?;
    if is_status_glyph(first) {
        // Nothing but a glyph is no title at all.
        if chars.as_str().is_empty() {
            return None;
        }
        if chars.clone().next().is_some_and(char::is_whitespace) {
            text = chars.as_str().trim_matches(blank);
        }
    }
    if text.is_empty() {
        return None;
    }
    if text == "Claude Code" {
        if let Some(cwd) = cwd.filter(|c| !c.is_empty() && *c != "/") {
            return Some(basename(cwd).to_string());
        }
    }
    Some(text.to_string())
}

/// The last component of a path ("/" for the root), as NSString's `lastPathComponent` gives it.
fn basename(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() && !path.is_empty() {
        return "/";
    }
    trimmed.rsplit('/').next().unwrap_or("")
}

/// A Tab's title as the apps show it (ClothoKit, `ModelStore.displayTitle(of:)`), for a push
/// record's `tb`: the title the user gave the Tab; else its active pane's title, without a
/// leading status glyph and with a bare "Claude Code" as the folder's name; else the cwd's
/// name; else "Shell". Held to the record's cap for names.
pub fn shown_title(tab_title: Option<&str>, pane_title: Option<&str>, cwd: Option<&str>) -> String {
    let title = match tab_title.filter(|t| !t.is_empty()) {
        Some(t) => t.to_string(),
        None => display_title(pane_title, cwd).or_else(|| cwd.map(basename).filter(|b| !b.is_empty()).map(String::from)).unwrap_or_else(|| "Shell".into()),
    };
    cut_to(&title, MAX_NAME)
}

/// Caps per text in a push record, in bytes (before the record's own cap).
const MAX_PROMPT: usize = 240;
const MAX_TOOL_INPUT: usize = 240;
const MAX_NAME: usize = 96;
/// The summary is asked for in at most 160 characters and kept to 200 (crate::summary).
pub const MAX_SUMMARY: usize = 320;

/// Largest record sealed: 2048 bytes is about 2,800 base64 characters of ciphertext, under the
/// relay's 3,000 (ios/relay, MAX_CIPHERTEXT).
pub const MAX_RECORD: usize = 2 * PAD_TO;

/// Push records are padded to a multiple of this many bytes: every record is 1024 bytes unless
/// its label (machine name) and an escape-heavy message are unusually long.
pub const PAD_TO: usize = 1024;

/// https anywhere; plain http only to this machine (a dev relay).
fn check_relay(url: &str) -> Result<(), Error> {
    let host = |rest: &str| rest.split('/').next().unwrap_or("").to_string();
    if let Some(rest) = url.strip_prefix("https://") {
        if !host(rest).is_empty() {
            return Ok(());
        }
    } else if let Some(rest) = url.strip_prefix("http://") {
        let h = host(rest);
        let name = if h.starts_with('[') { h.split(']').next().map(|s| format!("{s}]")).unwrap_or_default() } else { h.split(':').next().unwrap_or("").to_string() };
        if matches!(name.as_str(), "127.0.0.1" | "localhost" | "[::1]") {
            return Ok(());
        }
        return Err(bad("relay: http:// is only allowed for localhost; use https://"));
    }
    Err(bad("relay must be an https:// URL"))
}

/// What a relay POST came to.
enum Outcome {
    Sent,
    /// 410: the phone's token is gone.
    Gone,
    /// 400/403: the relay refused the handle.
    Refused(u16),
    /// 429, 5xx or no answer: worth retrying.
    Retry(String),
    Failed(String),
}

fn post(relay: &str, body: &Value) -> Outcome {
    post_to(relay, "/v1/push", body)
}

fn post_to(relay: &str, path: &str, body: &Value) -> Outcome {
    let url = format!("{}{path}", relay.trim_end_matches('/'));
    match ureq::post(&url).timeout(Duration::from_secs(20)).set("content-type", "application/json").send_string(&body.to_string()) {
        Ok(_) => Outcome::Sent,
        Err(ureq::Error::Status(410, _)) => Outcome::Gone,
        Err(ureq::Error::Status(c @ (400 | 403), _)) => Outcome::Refused(c),
        Err(ureq::Error::Status(c, _)) if c == 429 || c >= 500 => Outcome::Retry(format!("relay answered {c}")),
        Err(ureq::Error::Status(c, _)) => Outcome::Failed(format!("relay answered {c}")),
        Err(e) => Outcome::Retry(format!("relay unreachable: {e}")),
    }
}

impl Push {
    /// Registrations live in `dir/push.json`.
    /// Registrations live in `dir/push.json`, Live Activities in `dir/push-activities.json`
    /// (a file of their own, so push.json keeps the format older daemons read).
    pub fn load(dir: &Path) -> Arc<Push> {
        let path = dir.join("push.json");
        let regs = std::fs::read(&path).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        let activities = std::fs::read(Self::activities_path(&path)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        Arc::new(Push { path, inner: Mutex::new(Inner { regs, activities, ..Default::default() }), held: AtomicUsize::new(0), batched: AtomicUsize::new(0), hold_changed: std::sync::OnceLock::new() })
    }

    /// Number of registered push devices (privacy-safe count for `daemon.health`).
    pub fn device_count(&self) -> usize {
        self.inner.lock().unwrap().regs.len()
    }

    fn activities_path(path: &Path) -> PathBuf {
        path.with_file_name("push-activities.json")
    }

    fn save(&self, regs: &[Reg]) {
        self.write(&self.path, &serde_json::to_vec_pretty(regs).unwrap());
    }

    fn save_activities(&self, activities: &[Activity]) {
        self.write(&Self::activities_path(&self.path), &serde_json::to_vec_pretty(activities).unwrap());
    }

    fn write(&self, path: &Path, data: &[u8]) {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        if let Some(dir) = path.parent() {
            let _ = clotho_proto::platform::ensure_private_dir(dir);
        }
        let tmp = path.with_extension("tmp");
        let _ = std::fs::remove_file(&tmp);
        let ok = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp).and_then(|mut f| f.write_all(data));
        if ok.is_ok() {
            let _ = std::fs::rename(&tmp, path);
        }
    }

    pub async fn request(self: &Arc<Self>, method: &str, p: &Value) -> Result<Value, Error> {
        let s = |k: &str| p.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
        match method {
            "push.register" => {
                let need = |k: &str| s(k).map(String::from).ok_or_else(|| bad(format!("missing {k}")));
                let (device, handle, key, label, relay) = (need("device")?, need("handle")?, need("key")?, need("label")?, need("relay")?);
                let env = s("env").unwrap_or("production");
                if !matches!(env, "sandbox" | "production") {
                    return Err(bad("env must be sandbox or production"));
                }
                let clear_enabled = match p.get("clear_enabled") {
                    None | Some(Value::Null) => false,
                    Some(v) => v.as_bool().ok_or_else(|| bad("clear_enabled must be a boolean"))?,
                };
                let done_push = match p.get("done_push") {
                    None | Some(Value::Null) => "auto",
                    Some(v) => match v.as_str() {
                        Some(m @ ("auto" | "always" | "never")) => m,
                        _ => return Err(bad("done_push must be auto, always or never")),
                    },
                };
                if device.len() > 200 || handle.len() > 2048 || label.len() > 500 {
                    return Err(bad("device, handle or label too long"));
                }
                if public_key(&key).is_none() {
                    return Err(bad("key must be a base64 X25519 public key"));
                }
                check_relay(&relay)?;
                let reg = Reg {
                    device,
                    handle,
                    key,
                    label,
                    relay,
                    env: env.into(),
                    created: unix_now(),
                    last_error: None,
                    blocked: false,
                    clear_enabled,
                    done_push: done_push.into(),
                };
                let mut g = self.inner.lock().unwrap();
                g.regs.retain(|r| r.device != reg.device);
                g.regs.push(reg);
                self.save(&g.regs);
                Ok(json!({}))
            }
            "push.unregister" => {
                let device = s("device").ok_or_else(|| bad("missing device"))?;
                let mut g = self.inner.lock().unwrap();
                g.regs.retain(|r| r.device != device);
                self.save(&g.regs);
                if g.activities.iter().any(|a| a.device == device) {
                    g.activities.retain(|a| a.device != device);
                    g.activity_send.retain(|(_, d), _| d != device);
                    self.save_activities(&g.activities);
                }
                Ok(json!({}))
            }
            "push.activity" => {
                let pane = p.get("pane").and_then(Value::as_u64).ok_or_else(|| bad("missing pane"))?;
                let device = s("device").ok_or_else(|| bad("missing device"))?.to_string();
                let token = s("token").ok_or_else(|| bad("missing token"))?.to_string();
                if !(64..=200).contains(&token.len()) || !token.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return Err(bad("token must be 64 to 200 hex characters"));
                }
                let mut g = self.inner.lock().unwrap();
                let reg = g.regs.iter().find(|r| r.device == device).ok_or_else(|| Error { code: "not_found", message: format!("no registration for device {device}") })?;
                let env = s("env").unwrap_or(&reg.env).to_string();
                if !matches!(env.as_str(), "sandbox" | "production") {
                    return Err(bad("env must be sandbox or production"));
                }
                g.activities.retain(|a| !(a.pane == pane && a.device == device));
                g.activities.push(Activity { pane, device: device.clone(), token, env, created: unix_now(), last_error: None });
                g.activity_send.remove(&(pane, device.clone()));
                self.save_activities(&g.activities);
                // Right away with the current state, so a change between the app starting the
                // activity and this request isn't missed. An ended or absent agent waits for the
                // next turn (the user's prompt may not have reached it yet).
                if g.live.get(&pane).is_some_and(|l| !l.ended()) {
                    self.activity_send(&mut g, pane, &device);
                }
                Ok(json!({}))
            }
            "push.activity_end" => {
                let pane = p.get("pane").and_then(Value::as_u64).ok_or_else(|| bad("missing pane"))?;
                let device = s("device").ok_or_else(|| bad("missing device"))?.to_string();
                let mut g = self.inner.lock().unwrap();
                g.activities.retain(|a| !(a.pane == pane && a.device == device));
                g.activity_send.remove(&(pane, device));
                self.save_activities(&g.activities);
                Ok(json!({}))
            }
            "push.list" => {
                let g = self.inner.lock().unwrap();
                let devices: Vec<Value> = g
                    .regs
                    .iter()
                    .map(|r| {
                        json!({
                            "device": r.device,
                            "label": r.label,
                            "relay": r.relay,
                            "env": r.env,
                            "created": r.created,
                            "last_error": r.last_error,
                            "clear_enabled": r.clear_enabled,
                            "done_push": r.done_push,
                        })
                    })
                    .collect();
                let ttl = timing().activity_ttl.as_secs_f64();
                let activities: Vec<Value> = g
                    .activities
                    .iter()
                    .filter(|a| unix_now() - a.created < ttl)
                    .map(|a| json!({"pane": a.pane, "device": a.device, "created": a.created, "last_error": a.last_error}))
                    .collect();
                Ok(json!({"devices": devices, "activities": activities}))
            }
            "push.log" => {
                let limit = match p.get("limit") {
                    None | Some(Value::Null) => 50usize,
                    Some(v) => v.as_u64().ok_or_else(|| bad("limit must be a non-negative integer"))?.clamp(1, PUSH_LOG_MAX as u64) as usize,
                };
                let g = self.inner.lock().unwrap();
                let skip = g.log.len().saturating_sub(limit);
                let entries: Vec<&PushLogEntry> = g.log.iter().skip(skip).collect();
                Ok(json!({"entries": entries, "max": PUSH_LOG_MAX}))
            }
            "push.test" => {
                let device = s("device").ok_or_else(|| bad("missing device"))?;
                let reg = self.inner.lock().unwrap().regs.iter().find(|r| r.device == device).cloned();
                let reg = reg.ok_or_else(|| Error { code: "not_found", message: format!("no registration for device {device}") })?;
                let alert = Alert::basic("clotho", "done", Some("Test alert".into()), unix_now());
                let body = body(&reg, 0, &alert).ok_or_else(|| bad("registered key is invalid"))?;
                let relay = reg.relay.clone();
                let outcome = tokio::task::spawn_blocking(move || post(&relay, &body)).await.unwrap_or(Outcome::Failed("send failed".into()));
                match self.settle(&reg, outcome) {
                    None => Ok(json!({})),
                    Some(e) => Err(Error { code: "relay_error", message: e }),
                }
            }
            _ => Err(Error { code: "unknown_method", message: format!("unknown method {method}") }),
        }
    }

    /// A pane's attention, every time it changes. A rise pushes to every registered phone, at
    /// most once per pane per `per_pane` (a later rise waits and goes out with the latest alert).
    /// A `quiet` rise (the user is at the pane) sends nothing.
    ///
    /// `rewrite`: a notification rewrite under way (crate::summary). The push waits for it up
    /// to `summary::push_wait()`, then goes with whatever `alert.summary` and `alert.needs_user`
    /// hold.
    ///
    /// `hold`: the user is at the Mac, which shows the alert. The push waits this long and goes
    /// only if nobody looked at the pane ([`Push::seen`]) and it still wants the user, with the
    /// rewrite if it came at any time during the hold.
    pub fn attention(
        self: &Arc<Self>,
        pane: u64,
        on: bool,
        alert: Option<Alert>,
        quiet: bool,
        rewrite: Option<tokio::sync::watch::Receiver<Option<crate::summary::Rewrite>>>,
        hold: Option<Duration>,
    ) {
        self.rise(pane, on, alert, quiet, rewrite, hold, None);
    }

    /// After a restart: the pane's push was held when the daemon stopped ([`Push::held_until`]),
    /// and its attention is still up. Held again for the time `left` (none: sent at once), and
    /// dropped as before if the pane is seen or stops asking first.
    pub fn restore_held(self: &Arc<Self>, pane: u64, alert: Alert, left: Duration) {
        self.rise(pane, true, Some(alert), false, None, Some(left), Some("restored"));
    }

    /// After a restart: the pane's push was waiting in its rewrite window or review coalesce batch
    /// when `serve` restarted ([`Push::is_pending_unsent`]), and its attention is still up.
    /// Resumes delivery cleanly (waiting for a fresh rewrite if supplied, else sending at once).
    pub fn restore_pending(
        self: &Arc<Self>,
        pane: u64,
        alert: Alert,
        rewrite: Option<tokio::sync::watch::Receiver<Option<crate::summary::Rewrite>>>,
    ) {
        self.rise(pane, true, Some(alert), false, rewrite, None, None);
    }

    /// Whether `pane` has an unsent, unheld push currently waiting (e.g. inside the 6 s rewrite
    /// window, per-pane interval, or workspace review coalesce batch) so holder meta can persist
    /// it across a `serve` restart.
    pub fn is_pending_unsent(&self, pane: u64) -> bool {
        let g = self.inner.lock().unwrap();
        if g.regs.is_empty() {
            return false;
        }
        let in_batch = g.review_batches.values().any(|items| items.iter().any(|(p, _, _)| *p == pane));
        g.panes
            .get(&pane)
            .is_some_and(|ps| ps.attention && !ps.quiet && ps.held.is_none() && (ps.pending || in_batch))
    }

    /// When the hold of the pane's push ends (unix seconds), if one is held: what the daemon
    /// stores with the pane, to hold it again after a restart.
    pub fn held_until(&self, pane: u64) -> Option<f64> {
        if self.held.load(Ordering::Relaxed) == 0 {
            return None;
        }
        self.inner.lock().unwrap().panes.get(&pane).and_then(|ps| ps.held).map(|(_, until)| until)
    }

    /// `f` runs whenever a hold begins or ends. Set once, by the daemon.
    pub fn on_hold_change(&self, f: impl Fn() + Send + Sync + 'static) {
        let _ = self.hold_changed.set(Box::new(f));
    }

    fn hold_changed(&self) {
        if let Some(f) = self.hold_changed.get() {
            f();
        }
    }

    /// Whether any pane's push is held (one atomic load).
    pub fn holding(&self) -> bool {
        self.held.load(Ordering::Relaxed) > 0
    }

    /// What the agent says changed while its attention stayed up: a push for this rise that
    /// has not gone out yet (held, waiting for its rewrite, or for the per-pane interval) goes
    /// out with this alert (the new text and its label), not the one from the rise. `stale`:
    /// the text is another one, so the rewrite the push waits for is not put into it.
    /// Nothing changes for a push that already went, or was dropped.
    pub fn refresh(&self, pane: u64, alert: Alert, stale: bool) {
        let mut g = self.inner.lock().unwrap();
        if let Some(ps) = g.panes.get_mut(&pane).filter(|ps| ps.attention && ps.pending) {
            ps.alert = Some(alert);
            ps.rewrite_stale |= stale;
        }
    }

    /// Mark a connected client as foreground on `device_id` (`Some`), or clear it (`None`).
    /// APNs alert and clear pushes to that device are suppressed while it is foreground.
    pub fn set_foreground_device(&self, client: u64, device: Option<String>) {
        let mut g = self.inner.lock().unwrap();
        match device {
            Some(d) if !d.is_empty() => {
                g.foreground_devices.insert(client, d);
            }
            _ => {
                g.foreground_devices.remove(&client);
            }
        }
    }

    /// Track whether `pane` currently has Tier-1 (`action`) attention, for `ny` reconciliation
    /// inside encrypted `/v1/push` and `/v1/clear` records.
    pub fn set_action_pane(&self, pane: u64, is_action: bool) {
        let mut g = self.inner.lock().unwrap();
        if is_action {
            g.action_panes.insert(pane);
        } else {
            g.action_panes.remove(&pane);
        }
    }

    /// Re-trigger a fresh push for a pane whose attention stayed up (e.g. a queued FIFO
    /// permission request became head after `agent.decide` answered the earlier one).
    pub fn retrigger(
        self: &Arc<Self>,
        pane: u64,
        alert: Alert,
        rewrite: Option<tokio::sync::watch::Receiver<Option<crate::summary::Rewrite>>>,
        hold: Option<Duration>,
    ) {
        {
            let mut g = self.inner.lock().unwrap();
            if let Some(ps) = g.panes.get_mut(&pane) {
                self.unhold(ps);
                ps.attention = false;
                ps.pending = false;
                ps.last_sent = None;
            }
        }
        self.rise(pane, true, Some(alert), false, rewrite, hold, None);
    }

    /// Schedule a debounced (4s, capped <=15/hr/handle) HPKE-encrypted `POST /v1/clear`
    /// for registered devices with `clear_enabled == true`.
    pub fn notify_cleared(self: &Arc<Self>, pane: u64) {
        let mut g = self.inner.lock().unwrap();
        if !g.regs.iter().any(|r| r.clear_enabled && !r.blocked) {
            return;
        }
        g.pending_clears.insert(pane);
        if g.clear_armed {
            return;
        }
        g.clear_armed = true;
        let wait = timing().clear_debounce;
        drop(g);
        let me = self.clone();
        tokio::spawn(async move {
            tokio::time::sleep(wait).await;
            me.flush_clears();
        });
    }

    fn flush_clears(self: &Arc<Self>) {
        let mut g = self.inner.lock().unwrap();
        g.clear_armed = false;
        let cleared: Vec<u64> = std::mem::take(&mut g.pending_clears).into_iter().collect();
        if cleared.is_empty() {
            return;
        }
        let ny: Vec<u64> = g.action_panes.iter().copied().filter(|p| !cleared.contains(p)).take(MAX_NY).collect();
        let hour = Duration::from_secs(3600);
        let mut sends: Vec<(Reg, Value)> = Vec::new();
        let mut limited = 0usize;
        for i in 0..g.regs.len() {
            if g.regs[i].blocked || !g.regs[i].clear_enabled {
                continue;
            }
            if g.foreground_devices.values().any(|d| d == &g.regs[i].device) {
                continue;
            }
            let key = g.regs[i].handle.clone();
            let sent = g.clear_sent.entry(key).or_default();
            while sent.front().is_some_and(|at| at.elapsed() >= hour) {
                sent.pop_front();
            }
            if sent.len() >= CLEAR_PER_DEVICE_HOUR {
                limited += 1;
                continue;
            }
            sent.push_back(Instant::now());
            let reg = g.regs[i].clone();
            if let Some(b) = clear_body(&reg, &cleared, &ny) {
                sends.push((reg, b));
            }
        }
        let first_pane = cleared[0];
        if !sends.is_empty() {
            push_log_entry(&mut g, "cleared", first_pane, "-", "clear", None, None, false, Some(sends.len()), None);
        }
        if limited > 0 {
            push_log_entry(&mut g, "dropped", first_pane, "-", "clear", None, None, false, Some(limited), Some("clear rate limited"));
        }
        drop(g);
        for (reg, b) in sends {
            let me = self.clone();
            tokio::spawn(async move {
                let relay = reg.relay.clone();
                let outcome = tokio::task::spawn_blocking(move || post_to(&relay, "/v1/clear", &b)).await.unwrap_or(Outcome::Failed("send failed".into()));
                match outcome {
                    Outcome::Gone | Outcome::Refused(_) => {
                        me.settle(&reg, outcome);
                    }
                    _ => {}
                }
            });
        }
    }

    fn remove_from_batches(&self, g: &mut Inner, pane: u64) -> usize {
        let mut removed = 0usize;
        for batch in g.review_batches.values_mut() {
            let before = batch.len();
            batch.retain(|(p, _, _)| *p != pane);
            removed += before - batch.len();
        }
        if removed > 0 {
            self.batched.fetch_sub(removed, Ordering::Relaxed);
        }
        removed
    }

    /// A pending rewrite downgraded a `done` turn to `passive` (e.g. `action_only` or trivial
    /// `< min_turn_secs`): clear its push state, log the drop once if not already dropped, and
    /// return `true` if a push had already been sent (so the caller can schedule `/v1/clear`).
    pub fn downgrade_to_passive(&self, pane: u64, reason: &str) -> bool {
        let mut g = self.inner.lock().unwrap();
        g.action_panes.remove(&pane);
        self.remove_from_batches(&mut g, pane);
        let (already_sent, dropped_alert) = {
            let Some(ps) = g.panes.get_mut(&pane) else { return false };
            let already_sent = ps.attention && !ps.pending && !ps.quiet;
            let had_pending = ps.pending || self.unhold(ps);
            let clear_pp = std::mem::take(&mut ps.persisted_pending);
            ps.attention = false;
            ps.pending = false;
            ps.quiet = true;
            if clear_pp {
                self.hold_changed();
            }
            (already_sent, had_pending.then(|| ps.alert.clone()).flatten())
        };
        if let Some(a) = dropped_alert {
            log_alert_in(&mut g, "dropped", pane, Some(&a), None, Some(reason));
        }
        already_sent
    }

    #[allow(clippy::too_many_arguments)]
    fn rise(
        self: &Arc<Self>,
        pane: u64,
        on: bool,
        alert: Option<Alert>,
        quiet: bool,
        rewrite: Option<tokio::sync::watch::Receiver<Option<crate::summary::Rewrite>>>,
        hold: Option<Duration>,
        hold_reason: Option<&str>,
    ) {
        let mut g = self.inner.lock().unwrap();
        // A closed pane's agent has nobody to call (a last report as its process ends).
        if g.closing.contains(&pane) {
            return;
        }
        if !on {
            self.remove_from_batches(&mut g, pane);
        }
        if g.regs.is_empty() && !on {
            if let Some(mut ps) = g.panes.remove(&pane) {
                if self.unhold(&mut ps) {
                    log_alert_in(&mut g, "dropped", pane, ps.alert.as_ref(), None, Some("attention cleared"));
                }
            }
            return;
        }
        // Without a phone there is nothing to hold (or to log).
        let hold = hold.filter(|_| !g.regs.is_empty());
        let (rose, dropped_alert) = {
            let ps = g.panes.entry(pane).or_default();
            let rose = on && !ps.attention;
            ps.attention = on;
            let mut dropped_alert = None;
            if !on {
                ps.pending = false;
                if std::mem::take(&mut ps.persisted_pending) {
                    self.hold_changed();
                }
                if self.unhold(ps) {
                    dropped_alert = ps.alert.clone();
                }
            }
            (rose, dropped_alert)
        };
        if let Some(a) = dropped_alert {
            log_alert_in(&mut g, "dropped", pane, Some(&a), None, Some("attention cleared"));
        }
        if !rose {
            return;
        }
        // A new rise cancels any pending debounced clear for this pane.
        g.pending_clears.remove(&pane);
        let (rise, alert_for_log) = {
            let ps = g.panes.entry(pane).or_default();
            ps.rise += 1;
            ps.alert = alert;
            ps.quiet = quiet;
            ps.pending = !quiet;
            ps.rewrite_stale = false;
            (ps.rise, ps.alert.clone())
        };
        if quiet {
            log_alert_in(&mut g, "dropped", pane, alert_for_log.as_ref(), None, Some("quiet"));
            return;
        }
        // Held from the rise on (the wait for the rewrite included), so looking at the pane
        // right away drops it.
        if let Some(hold) = hold {
            let ps = g.panes.get_mut(&pane).unwrap();
            self.unhold(ps);
            ps.held = Some((ps.rise, unix_now() + hold.as_secs_f64()));
            self.held.fetch_add(1, Ordering::Relaxed);
            self.hold_changed();
            log_alert_in(&mut g, "held", pane, alert_for_log.as_ref(), None, hold_reason);
        }
        if rewrite.is_none() && hold.is_none() {
            self.schedule(&mut g, pane);
            return;
        }
        // Waiting in the rewrite window (unheld): notify daemon to persist `push_pending` right
        // away so a `serve` restart before the rewrite finishes doesn't lose this push.
        if hold.is_none() && !g.regs.is_empty() {
            if let Some(ps) = g.panes.get_mut(&pane) {
                ps.persisted_pending = true;
            }
            self.hold_changed();
        }
        drop(g);
        let me = self.clone();
        tokio::spawn(async move {
            let mut rewrite = rewrite;
            match hold {
                // Held: the rewrite has the whole hold to arrive.
                Some(hold) => tokio::time::sleep(hold).await,
                None => {
                    if let Some(rx) = rewrite.as_mut() {
                        let _ = tokio::time::timeout(crate::summary::push_wait(), rx.wait_for(Option::is_some)).await;
                    }
                }
            }
            let mut g = me.inner.lock().unwrap();
            let mut upgraded_action = None;
            let mut downgraded_drop: Option<(Option<Alert>, &'static str)> = None;
            {
                let Some(ps) = g.panes.get_mut(&pane) else { return };
                if ps.rise != rise || !ps.attention || ps.quiet {
                    return;
                }
                if hold.is_some() {
                    // Seen at the Mac or cleared in the meantime: dropped, and logged, there.
                    if !ps.held.is_some_and(|(r, _)| r == rise) {
                        return;
                    }
                    me.unhold(ps);
                }
                // The rewrite as it is now: the latest text and label go out (unless the message
                // it was made from has been replaced since).
                let done = rewrite.filter(|_| !ps.rewrite_stale).and_then(|rx| rx.borrow().clone());
                if let (Some(r), Some(a)) = (done, ps.alert.as_mut()) {
                    a.summary = Some(r.text);
                    if let Some(nu) = r.needs_user {
                        a.needs_user = Some(nu);
                        if a.tier.is_some() {
                            if nu {
                                a.tier = Some(AlertTier::Action);
                                a.active_review = false;
                                upgraded_action = Some(true);
                            } else if a.state == "done" {
                                if let Some(reason) = a.drop_if_not_needed {
                                    a.tier = Some(AlertTier::Passive);
                                    let snap = Some(a.clone());
                                    let clear_pp = std::mem::take(&mut ps.persisted_pending);
                                    ps.pending = false;
                                    ps.quiet = true;
                                    if clear_pp {
                                        me.hold_changed();
                                    }
                                    upgraded_action = Some(false);
                                    downgraded_drop = Some((snap, reason));
                                } else if a.quiet_if_not_needed {
                                    a.tier = Some(AlertTier::Review);
                                    let snap = Some(a.clone());
                                    let clear_pp = std::mem::take(&mut ps.persisted_pending);
                                    ps.pending = false;
                                    ps.quiet = true;
                                    if clear_pp {
                                        me.hold_changed();
                                    }
                                    upgraded_action = Some(false);
                                    downgraded_drop = Some((snap, "quiet"));
                                } else {
                                    a.tier = Some(AlertTier::Review);
                                    a.active_review = a.active_if_not_needed;
                                    upgraded_action = Some(false);
                                }
                            }
                        }
                    }
                }
            }
            if let Some(is_action) = upgraded_action {
                if is_action {
                    g.action_panes.insert(pane);
                } else {
                    g.action_panes.remove(&pane);
                }
            }
            if let Some((snap, reason)) = downgraded_drop {
                log_alert_in(&mut g, "dropped", pane, snap.as_ref(), None, Some(reason));
                return;
            }
            me.schedule(&mut g, pane);
        });
    }

    /// End a pane's hold, if it has one. Returns whether it had.
    fn unhold(&self, ps: &mut PaneState) -> bool {
        let had = ps.held.take().is_some();
        if had {
            self.held.fetch_sub(1, Ordering::Relaxed);
            self.hold_changed();
        }
        had
    }

    /// The user looked at the pane (focused it or typed in it, from any client): a push held
    /// for it (or queued in a workspace review coalesce batch) is dropped, the Mac having shown
    /// it. Called per keystroke: two atomic loads when nothing is held or batched.
    pub fn seen(&self, pane: u64) {
        if self.held.load(Ordering::Relaxed) == 0 && self.batched.load(Ordering::Relaxed) == 0 {
            return;
        }
        let mut g = self.inner.lock().unwrap();
        let removed_from_batch = self.remove_from_batches(&mut g, pane);
        let dropped = {
            let Some(ps) = g.panes.get_mut(&pane) else { return };
            let unheld = self.unhold(ps);
            let cleared_pp = if removed_from_batch > 0 { std::mem::take(&mut ps.persisted_pending) } else { false };
            if cleared_pp {
                self.hold_changed();
            }
            if unheld || removed_from_batch > 0 {
                // This rise is not sent, now or delayed.
                ps.quiet = true;
                ps.pending = false;
                ps.alert.clone()
            } else {
                None
            }
        };
        if let Some(a) = dropped {
            log_alert_in(&mut g, "dropped", pane, Some(&a), None, Some("seen at the Mac"));
        }
    }

    /// The daemon decided not to raise attention for an agent that would have alerted
    /// (`settled away`, `muted`, `trivial turn`, `action_only`, `snoozed`): logged, so both
    /// `clothod.log` and `push.log` explain why nothing arrived.
    pub fn dropped(&self, pane: u64, kind: &str, state: &str, needs_user: Option<bool>, reason: &str) {
        let mut g = self.inner.lock().unwrap();
        push_log_entry(&mut g, "dropped", pane, kind, state, Some(AlertTier::Passive), needs_user, false, None, Some(reason));
        drop(g);
        crate::log::line(decision("dropped", pane, kind, state, needs_user, false, None, Some(reason)));
    }

    /// Push the pane's alert now, or once its per-pane interval has passed.
    fn schedule(self: &Arc<Self>, g: &mut Inner, pane: u64) {
        let t = timing();
        let Some(ps) = g.panes.get_mut(&pane) else { return };
        // Already sent, or dropped.
        if !ps.pending {
            return;
        }
        let wait = ps.last_sent.map(|at| (at + t.per_pane).saturating_duration_since(Instant::now())).unwrap_or_default();
        if wait.is_zero() {
            self.dispatch(g, pane);
        } else if ps.delayed != Some(ps.rise) {
            let rise = ps.rise;
            ps.delayed = Some(rise);
            let me = self.clone();
            tokio::spawn(async move {
                tokio::time::sleep(wait).await;
                let mut g = me.inner.lock().unwrap();
                let Some(ps) = g.panes.get_mut(&pane) else { return };
                if ps.delayed == Some(rise) {
                    ps.delayed = None;
                }
                // Only the rise this was delayed for, if it still waits to go: a later rise
                // goes by its own schedule (after its rewrite, or its hold).
                if ps.rise == rise && ps.pending && ps.attention && !ps.quiet && ps.held.is_none() {
                    me.dispatch(&mut g, pane);
                }
            });
        }
    }

    /// Send the pane's current alert (or enqueue into its workspace's 5s Tier-2 `review`
    /// coalescing window).
    fn dispatch(self: &Arc<Self>, g: &mut Inner, pane: u64) {
        let notify_clear = {
            let Some(ps) = g.panes.get_mut(&pane) else { return };
            ps.pending = false;
            std::mem::take(&mut ps.persisted_pending)
        };
        let Some(alert) = g.panes.get(&pane).and_then(|ps| ps.alert.clone()) else { return };
        let rise = g.panes.get(&pane).map(|ps| ps.rise).unwrap_or(0);
        let coalesce = timing().review_coalesce;
        if !coalesce.is_zero() && alert.tier == Some(AlertTier::Review) && !alert.active_review {
            if let Some(wid) = alert.workspace_id {
                let entry = g.review_batches.entry(wid).or_default();
                let arm = entry.is_empty();
                let before = entry.len();
                entry.retain(|(p, _, _)| *p != pane);
                let removed = before - entry.len();
                entry.push((pane, rise, alert));
                if removed == 0 {
                    self.batched.fetch_add(1, Ordering::Relaxed);
                }
                if !notify_clear && !g.regs.is_empty() {
                    if let Some(ps) = g.panes.get_mut(&pane) {
                        ps.persisted_pending = true;
                    }
                    self.hold_changed();
                } else if notify_clear {
                    // Still pending inside the batch; keep `persisted_pending` armed until flush.
                    if let Some(ps) = g.panes.get_mut(&pane) {
                        ps.persisted_pending = true;
                    }
                }
                if arm {
                    let me = self.clone();
                    tokio::spawn(async move {
                        tokio::time::sleep(coalesce).await;
                        me.flush_review_batch(wid);
                    });
                }
                return;
            }
        }
        self.send_alert(g, pane, rise, alert);
        if notify_clear {
            self.hold_changed();
        }
    }

    fn flush_review_batch(self: &Arc<Self>, wid: u64) {
        let mut g = self.inner.lock().unwrap();
        let Some(items) = g.review_batches.remove(&wid) else { return };
        if !items.is_empty() {
            self.batched.fetch_sub(items.len(), Ordering::Relaxed);
        }
        let mut notify_clear = false;
        for (p, _, _) in &items {
            if let Some(ps) = g.panes.get_mut(p) {
                notify_clear |= std::mem::take(&mut ps.persisted_pending);
            }
        }
        let live: Vec<(u64, u64, Alert)> = items
            .into_iter()
            .filter(|(p, rise, _)| g.panes.get(p).is_some_and(|ps| ps.attention && !ps.quiet && ps.rise == *rise))
            .collect();
        if live.is_empty() {
            if notify_clear {
                self.hold_changed();
            }
            return;
        }
        if live.len() == 1 {
            let (pane, rise, alert) = live.into_iter().next().unwrap();
            self.send_alert(&mut g, pane, rise, alert);
            if notify_clear {
                self.hold_changed();
            }
            return;
        }
        let batch: Vec<BatchItem> = live
            .iter()
            .take(MAX_BATCH)
            .map(|(p, _, a)| BatchItem {
                p: *p,
                tb: a.tab.clone().unwrap_or_default(),
                k: a.kind.clone(),
                sm: a.summary.clone().or_else(|| a.message.clone()),
            })
            .collect();
        let (pane, rise, mut primary) = live.into_iter().next().unwrap();
        primary.batch = batch;
        self.send_alert(&mut g, pane, rise, primary);
        if notify_clear {
            self.hold_changed();
        }
    }

    /// Send `alert` for `pane` to every eligible registered phone, within each one's hourly budget.
    fn send_alert(self: &Arc<Self>, g: &mut Inner, pane: u64, rise: u64, mut alert: Alert) {
        if let Some(ps) = g.panes.get_mut(&pane) {
            ps.last_sent = Some(Instant::now());
        }
        // Populate live Tier-1 pane IDs (`ny`) on alerts v2 records (<=16).
        if alert.tier.is_some() && alert.ny.is_none() {
            alert.ny = Some(g.action_panes.iter().copied().take(MAX_NY).collect());
        }
        let hour = Duration::from_secs(3600);
        let (mut devices, mut limited, mut fg_suppressed, mut done_skipped) = (0, 0, 0, 0);
        let is_plain_review = alert.tier == Some(AlertTier::Review) && !alert.active_review;
        for i in 0..g.regs.len() {
            if g.regs[i].blocked {
                continue;
            }
            if g.foreground_devices.values().any(|d| d == &g.regs[i].device) {
                fg_suppressed += 1;
                continue;
            }
            if is_plain_review && g.regs[i].done_push == "never" {
                done_skipped += 1;
                continue;
            }
            let sent = g.sent.entry(g.regs[i].device.clone()).or_default();
            while sent.front().is_some_and(|at| at.elapsed() >= hour) {
                sent.pop_front();
            }
            if sent.len() >= PER_DEVICE_HOUR {
                g.regs[i].last_error = Some(format!("rate limited: {PER_DEVICE_HOUR} alerts in the last hour; dropped one"));
                limited += 1;
                continue;
            }
            sent.push_back(Instant::now());
            let reg = g.regs[i].clone();
            let Some(body) = body(&reg, pane, &alert) else { continue };
            devices += 1;
            let me = self.clone();
            tokio::spawn(async move { me.deliver(reg, body, pane, rise).await });
        }
        // Nothing logged without a phone to send to.
        if devices > 0 {
            log_alert_in(g, "sent", pane, Some(&alert), Some(devices), None);
        }
        if limited > 0 {
            log_alert_in(g, "dropped", pane, Some(&alert), Some(limited), Some("rate limited"));
            self.save(&g.regs);
        }
        if devices == 0 && fg_suppressed > 0 {
            log_alert_in(g, "dropped", pane, Some(&alert), Some(fg_suppressed), Some("foreground device"));
        }
        if devices == 0 && fg_suppressed == 0 && done_skipped > 0 {
            log_alert_in(g, "dropped", pane, Some(&alert), Some(done_skipped), Some("done_push=never"));
        }
    }

    /// POST with retries (backoff) while the pane still wants the user, for up to `give_up`.
    async fn deliver(self: Arc<Self>, reg: Reg, body: Value, pane: u64, rise: u64) {
        let t = timing();
        let deadline = Instant::now() + t.give_up;
        let mut backoff = t.backoff;
        loop {
            let (relay, b) = (reg.relay.clone(), body.clone());
            let outcome = tokio::task::spawn_blocking(move || post(&relay, &b)).await.unwrap_or(Outcome::Failed("send failed".into()));
            let Outcome::Retry(why) = outcome else {
                self.settle(&reg, outcome);
                return;
            };
            if Instant::now() + backoff > deadline {
                self.settle(&reg, Outcome::Failed(format!("{why}; gave up")));
                return;
            }
            tokio::time::sleep(backoff).await;
            backoff = (backoff * 2).min(t.backoff_max);
            // A stale "needs you" must not arrive late.
            let wanted = self.inner.lock().unwrap().panes.get(&pane).is_some_and(|ps| ps.attention && ps.rise == rise);
            if !wanted {
                return;
            }
        }
    }

    /// A pane's agent, every time it changes (None: gone, or nothing an activity can show).
    /// Activities following the pane get an update, or `end` when the turn is over.
    pub fn agent(self: &Arc<Self>, pane: u64, live: Option<Live>) {
        let mut g = self.inner.lock().unwrap();
        let prev = match &live {
            Some(l) => g.live.insert(pane, l.clone()),
            None => g.live.remove(&pane),
        };
        if prev == live || !g.activities.iter().any(|a| a.pane == pane) {
            return;
        }
        match live {
            Some(l) if !l.ended() => {
                let devices: Vec<String> = g.activities.iter().filter(|a| a.pane == pane).map(|a| a.device.clone()).collect();
                for d in devices {
                    self.activity_send(&mut g, pane, &d);
                }
            }
            // Done, error or gone: the final state, then the tokens go.
            Some(l) => self.activity_end(&mut g, pane, &l),
            None => {
                if let Some(p) = prev {
                    self.activity_end(&mut g, pane, &p);
                }
            }
        }
    }

    /// A client closed the pane (its process ends a moment later): a push for it that has not
    /// gone out yet is dropped, and nothing rises for it any more.
    pub fn pane_closing(&self, pane: u64) {
        let mut g = self.inner.lock().unwrap();
        g.closing.insert(pane);
        self.forget(&mut g, pane);
    }

    /// Forget the pane's push state. A push that had not gone out yet (held, waiting for its
    /// rewrite or for the per-pane interval) is dropped and logged: the tasks waiting to send
    /// it, and the retries of one on its way, find no pane and send nothing.
    fn forget(&self, g: &mut Inner, pane: u64) {
        g.action_panes.remove(&pane);
        self.remove_from_batches(g, pane);
        let Some(mut ps) = g.panes.remove(&pane) else { return };
        let held = self.unhold(&mut ps);
        if held || (ps.attention && ps.pending && !g.regs.is_empty()) {
            log_alert_in(g, "dropped", pane, ps.alert.as_ref(), None, Some("pane closed"));
        }
    }

    /// The pane is gone (its process ended): a push not yet out is dropped, and its activities
    /// end with the last state they showed.
    pub fn pane_gone(self: &Arc<Self>, pane: u64) {
        let mut g = self.inner.lock().unwrap();
        g.closing.remove(&pane);
        self.forget(&mut g, pane);
        let last = g.live.remove(&pane);
        if !g.activities.iter().any(|a| a.pane == pane) {
            return;
        }
        match last {
            Some(l) => self.activity_end(&mut g, pane, &l),
            None => {
                g.activities.retain(|a| a.pane != pane);
                g.activity_send.retain(|(p, _), _| *p != pane);
                self.save_activities(&g.activities);
            }
        }
    }

    /// Drop activities past Apple's 8 hours. Returns whether any went.
    fn expire_activities(&self, g: &mut Inner) -> bool {
        let ttl = timing().activity_ttl.as_secs_f64();
        let before = g.activities.len();
        g.activities.retain(|a| unix_now() - a.created < ttl);
        if g.activities.len() == before {
            return false;
        }
        let live: Vec<(u64, String)> = g.activities.iter().map(|a| (a.pane, a.device.clone())).collect();
        g.activity_send.retain(|k, _| live.contains(k));
        self.save_activities(&g.activities);
        true
    }

    /// Send an update for one activity now, or at the end of its gap (with the state then).
    fn activity_send(self: &Arc<Self>, g: &mut Inner, pane: u64, device: &str) {
        let gap = timing().activity_gap;
        let st = g.activity_send.entry((pane, device.to_string())).or_default();
        if st.pending {
            return;
        }
        let wait = st.last_sent.map(|at| (at + gap).saturating_duration_since(Instant::now())).unwrap_or_default();
        if wait.is_zero() {
            self.activity_post(g, pane, device, "update", None);
            return;
        }
        st.pending = true;
        let (me, device) = (self.clone(), device.to_string());
        tokio::spawn(async move {
            tokio::time::sleep(wait).await;
            let mut g = me.inner.lock().unwrap();
            let Some(st) = g.activity_send.get_mut(&(pane, device.clone())) else { return };
            st.pending = false;
            // An end in the meantime dropped the activity; an ended state is the end's to send.
            if g.live.get(&pane).is_some_and(|l| !l.ended()) {
                me.activity_post(&mut g, pane, &device, "update", None);
            }
        });
    }

    /// `end` to every activity of the pane, at once, then forget them.
    fn activity_end(self: &Arc<Self>, g: &mut Inner, pane: u64, last: &Live) {
        let devices: Vec<String> = g.activities.iter().filter(|a| a.pane == pane).map(|a| a.device.clone()).collect();
        for d in &devices {
            self.activity_post(g, pane, d, "end", Some(last.clone()));
        }
        g.activities.retain(|a| a.pane != pane);
        g.activity_send.retain(|(p, _), _| *p != pane);
        self.save_activities(&g.activities);
    }

    /// POST one activity event. Updates go once (a newer one supersedes a failed one); `end` is
    /// retried like alerts.
    fn activity_post(self: &Arc<Self>, g: &mut Inner, pane: u64, device: &str, event: &'static str, last: Option<Live>) {
        if self.expire_activities(g) && !g.activities.iter().any(|a| a.pane == pane && a.device == device) {
            return;
        }
        let Some(live) = last.or_else(|| g.live.get(&pane).cloned()) else { return };
        let Some(act) = g.activities.iter().find(|a| a.pane == pane && a.device == device).cloned() else { return };
        let Some(reg) = g.regs.iter().find(|r| r.device == device && !r.blocked).cloned() else { return };
        let st = g.activity_send.entry((pane, device.to_string())).or_default();
        if event == "update" && st.sent.as_ref() == Some(&live) {
            return;
        }
        let now = unix_now() as u64;
        let timestamp = now.max(st.timestamp + 1);
        st.timestamp = timestamp;
        st.last_sent = Some(Instant::now());
        st.sent = Some(live.clone());
        let mut body = json!({"handle": reg.handle, "token": act.token, "env": act.env, "event": event, "content": live.content(), "timestamp": timestamp});
        if event == "end" {
            body["dismiss"] = json!(timestamp + 300);
        } else {
            body["stale"] = json!(timestamp + 900);
        }
        let me = self.clone();
        let device = device.to_string();
        tokio::spawn(async move {
            let t = timing();
            let deadline = Instant::now() + t.give_up;
            let mut backoff = t.backoff;
            loop {
                let (relay, b) = (reg.relay.clone(), body.clone());
                let outcome = tokio::task::spawn_blocking(move || post_to(&relay, "/v1/activity", &b)).await.unwrap_or(Outcome::Failed("send failed".into()));
                let error = match outcome {
                    Outcome::Sent => None,
                    Outcome::Gone => {
                        let mut g = me.inner.lock().unwrap();
                        g.activities.retain(|a| !(a.pane == pane && a.device == device && a.token == act.token));
                        me.save_activities(&g.activities);
                        return;
                    }
                    Outcome::Retry(why) if event == "end" && Instant::now() + backoff <= deadline => {
                        tokio::time::sleep(backoff).await;
                        backoff = (backoff * 2).min(t.backoff_max);
                        let _ = why;
                        continue;
                    }
                    Outcome::Refused(c) => Some(format!("relay refused the activity ({c})")),
                    Outcome::Retry(e) | Outcome::Failed(e) => Some(e),
                };
                let mut g = me.inner.lock().unwrap();
                if let Some(a) = g.activities.iter_mut().find(|a| a.pane == pane && a.device == device && a.token == act.token) {
                    if a.last_error != error {
                        a.last_error = error;
                        let acts = g.activities.clone();
                        me.save_activities(&acts);
                    }
                }
                return;
            }
        });
    }

    /// Record how a send went on its registration (if that registration is still current).
    /// Returns the error, if any.
    fn settle(&self, reg: &Reg, outcome: Outcome) -> Option<String> {
        let mut g = self.inner.lock().unwrap();
        let Some(i) = g.regs.iter().position(|r| r.device == reg.device && r.handle == reg.handle) else {
            return match outcome {
                Outcome::Sent => None,
                _ => Some("registration changed while sending".into()),
            };
        };
        let error = match outcome {
            Outcome::Sent => None,
            Outcome::Gone => {
                g.regs.remove(i);
                self.save(&g.regs);
                return Some("the phone's push token is no longer valid; registration removed".into());
            }
            Outcome::Refused(c) => {
                g.regs[i].blocked = true;
                Some(format!("relay refused the handle ({c}); waiting for the phone to register again"))
            }
            Outcome::Retry(e) | Outcome::Failed(e) => Some(e),
        };
        if g.regs[i].last_error != error {
            g.regs[i].last_error = error.clone();
            self.save(&g.regs);
        }
        error
    }
}

fn body(reg: &Reg, pane: u64, alert: &Alert) -> Option<Value> {
    let collapse = collapse_id(&reg.label, pane);
    let ciphertext = seal(&reg.key, &plaintext(&reg.label, pane, alert), collapse.as_bytes())?;
    let mut body = json!({"handle": reg.handle, "ciphertext": ciphertext, "collapse_id": collapse});
    if let Some(tier) = alert.tier {
        if tier != AlertTier::Passive {
            body["tier"] = json!(tier.as_str());
        }
    }
    // In the clear, so the relay can leave the sound out: it tells the relay and Apple that a
    // turn finished with nothing for the user to do, and no more.
    //
    // `silent` is either the JSON boolean `true` or not in the body at all. The relay answers
    // 400 to anything that is not a boolean (a `null`), and a 400 blocks the registration until
    // the phone registers again. So it is set here by hand and never goes through a struct
    // field or an `Option`, which would serialise as `null` when absent.
    if silent(alert) && reg.done_push != "always" {
        body["silent"] = json!(true);
    }
    Some(body)
}

fn clear_body(reg: &Reg, cleared: &[u64], ny: &[u64]) -> Option<Value> {
    let collapse = clear_collapse_id(&reg.label);
    let ciphertext = seal(&reg.key, &clear_plaintext(&reg.label, cleared, ny), collapse.as_bytes())?;
    Some(json!({"handle": reg.handle, "ciphertext": ciphertext, "collapse_id": collapse}))
}

#[cfg(test)]
mod tests {
    use super::*;

    // The vector shared with the iOS side (ClothoTests/PushTests). CT_IOS was sealed by iOS
    // (CryptoKit) for Rust to open; CT, CT_PADDED, CT_FULL and CT_PERMISSION were sealed by
    // clothod (resealed in 3be7df2) for iOS to open with SK.
    const SK: &str = "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=";
    const PK: &str = "B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9/AsrhtHHw=";
    const LABEL: &str = "00000000-0000-0000-0000-00000000C10D devbox";
    /// PLAIN (unpadded) sealed to PK by clothod.
    const CT: &str = "7Nr1oOMC39SZcf90z0zGpw6evTVseUzsnkRUWv1Dz3GDqh2klG2lrOSWha+TcMj78vQjWJdV5OHK4XEpXTo5ri24K2/R/Ca6H+6hEMjL19aYfHwIY26pxFi+O4BQYdc7e/Gao2nYt8ZONGK9BnLADuzmSh3FhkrBoNIrE3zlefKhzUbE700B8hKzUGL5eorQ/vAEcJvPX29y1YNtaB5qjuIN25vsqRM25H9l54TJa58geXZqxyDDSWpPyyQcLB0=";
    /// PLAIN sealed to PK by iOS (CryptoKit), AAD = the collapse id; the same string as PushTests.vectorCiphertext.
    /// Rust can't reseal it: if INFO or the suite changes, iOS must seal it again.
    const CT_IOS: &str = "LaMPSZpg7wDeSa1yKp1q9SqiEIXggADLO+ezBn4U+ASwiLzAzxIW/mFiE3NZD9atex8F8qBz71MO52bkXdUDQicnz4HhbuiIsGs9wtoKFYzhZC3un764DD+Oia6eDSVNLpEq+dZ7MGzfC3zaIkHKhDDBk2Ut7/UdoR2JL8pThT1ZBuB3CSHZZ8AGF8gUdjpYzFZaVM6rrDRS25e7dlGvSQi/Y+vaakVJyA8yhPKEfksd9AZIwTNsu+huFFT2jzU=";
    /// PLAIN as clothod sends it since 0.1.11: padded to 1024 bytes.
    const PADDED: &str = r#"{"v":1,"m":"00000000-0000-0000-0000-00000000C10D devbox","p":7,"k":"claude","s":"waiting","msg":"Allow cargo test --release?","t":1761512345.5,"pad":"                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        "}"#;
    /// PADDED sealed to PK (by clothod), for iOS to open with SK.
    const CT_PADDED: &str = "1os6Zx8iJ3Bc8mFS6jX808zzJa+FCOcYMMsicsVk+l7MeFf9SFSQ+BugL0LbWMK8BPSPbUwxMaEMx9vv+tk/keKCDSJzL2N9uzXaKV4wZBhWtWKeyA/VopbuU8AkiuIQBglHHl/3wUBzpkGSKRtnj1m21gToALLQrv0eY3p/dvnM3KxZIVQDk0ygbwbOU5DgU6nlc65g7W7fZ+swgcUVcKIsiKz8sZ5hau6FuIsWdAVZoA6BeXEa3MiDg6War2NkKsV6YXiy2GLbqLujaESWGiMh/vdwqE9mTQkZJmMqZ1hcT6FAqEKFm/I9OUkheONXTxvU+JpjNoqzQjRYmYuf7o+cUfb0y/n6pqNGapTX3Wo2tJZGrcZnHiA6Plh2LoOdOvtDYONZ2o8msQBLW3kbAKmXQhVrBPwmoCFmuACZ6L5l5hmrXhC6T9ryB3tF/7LFwGoHOA9OjNP9jxKXPpeOfVi0t8vYIXRPgK+U7WjOD/fmA7e9sw7f3aqfY8I6wbjyZzepxvG+Ihx4SP0UsaQmwUhcdv08FGn4X3hzwbzg8RU/SZpvD3MdeTG/6Vu2AgUwiwbGwlYZTejB8Lgbg39+VPbGgaRfQehTjST92xir5jHU6yEreM2kQMu+XyY4ZHNj8zq6idApk7l4hI5p4kgIj+4CSi//78VgAmCW7Cxd/NPHr43m07niXZyW2fuIUDgt9iPvSc4gSqhV4m3gme2VRzSgUC3KXDKiHmiOM+DAvBGe8subWB9vLioLM8zsuo3h/peIbHJ+Co8g0A48a2lb11GQXMp/qFNUZsHqGYiF8+Xry/AK/vy9Gy0/OkmmJO8yG3JU9wprvlE+4GMYxXO1RIPdP2Imka+Z1vIGDG+866pyLAKQNQIVubhladTr7mx8B95SzsqDP4DnHW9KGtXvZqYIrT5uqdUoQxW/u7D5DjRua3NSSaMyL4GgpqWtpBkxqiXiWCh4omqClpGgA435tQYcGZTSzDX8T6HqkAMRaUzIggy7leRMUtayWKNOFM8xD6GQk5SVU0edtsfkm/+q04T0nz0Qv3X0gTbrAMKbsvbJGJ0O/IbNgfZfSTmUfyypK5xD8vNjVbUtQUbfR9bnJKK/4h++ylYZG45+EM+Q2HCTqd/CkUd6PluHJmVi0mozOcE3VhMKO6ukB02YNLMYFeu+nAmPQnkjajXkUypD2Ez5iq0BMLA4OD9WQMbLsijHVOfqpkx/lhKz/xvg40YziXbr5OomxNGN7F7YmToZa1ki0M/2ywwTIuYH63TDXW4kl8VEJjDQAGQtVHvoA7mYK5VM8/pyGVyoRWV34wLCqKgXo9aNivxiaOnpzYkD4xmxzZY5vrVT9RfkEyEzR5oh+I81/T+jxmJ7ZbBtGP6QwJkifSYAzrpU3dsZ/W8k9L5JwM8Hz6tgARWg7jNxLUGuLA==";
    /// A done record with every detail (`full()`), padded to 1024 bytes.
    const FULL: &str = r#"{"v":1,"m":"00000000-0000-0000-0000-00000000C10D devbox","p":7,"k":"claude","s":"done","msg":"All 61 tests pass. I fixed the flaky timing test by measuring from the report instead of the first delivery.","t":1761512345.5,"q":"fix the flaky push test on macOS","pj":"clotho","tb":"clothod","w":"clotho","wid":3,"d":254,"pad":"                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         "}"#;
    /// FULL sealed to PK (by clothod), for iOS to open with SK: a record with every detail.
    const CT_FULL: &str = "9opST3exXumrNqA5EzaDfCCQ9hFt7c7zvTyHThUFERC6Kn83TrqqibBRtQNa8KRf099Jr7nhaROwZffD9uF+qo6UJCfwZhRDvO+QuviILs0sXV4Pji5/+eAOaY00QI815TXpoRArqH9p65gJLiyU8O6Eytrcv9ePw9Cowfe9q1yF7JH04hkOIKq28Io+/2gpqRCP8RQWgvZ3I5wUXcuSTZqWCcW4iytVi7DywhrtnCythnT0l0+FR3760cnU9HdWgdIoqMurYiy9uDitrHsQaUrgOydHHTWV85qNrtp8oXkO0JmNCusqFMVad1LUZo600b8bPVprDdVlSiKx5rbfT30a7Gq7OJo67ZIas0kLOBas8j1PrmiqLMS8G1GKcB+9SyvIXXEGCGCK6OO4gptSgKAw5ZOhibTRLRZDGVzC/9EPRpz65k/JWhny9M2Ig1qpS77gu6QKcfW+AlT/PXaI3zL1k/pPnfCvSQL9KAGasKxRxWzEDpal7dhS3ieSbBL1FiDjxS8/Q8dYAMJa3Hg2r5C33GlISrXUiWqJzvah0+bxxUjGJMh0OxDRklZ6REPvsKkVqIcefWYRGRcz6T4763gsTqKU59fzZoXp5tTbzDbYM6nc6+YYdp1MPcsYqTu+HgmGW7R4Nbs6mNVSAsgMfDYydOmxFqVegPIZRDfjNoRxtgr0Y6LfBWEF3yOYbnqnFniimqyu4NzbkWqWOKw1d3HCT0sSPr9cP+TjNaCPXiPToFBHlDPhsvxUL1NioavtIl7P3V7xPxCE7eDlcwFmoHtmvHrhpA93TD60Q/TSFHu9rl6rhIIkR+fBw4pujQTtGd0/laDNZy/CLGznF9RNCaUKjN5FBanTsgf6F20J11d9EC+7G5AtOxQvop2OewGHr3+op+8v3XPMWyjhXmoQQvwA28nvajzAb4oNGd6BlreiTnu3pL2tawxRfUcej55eEty+gp++VeNeRsMDkmSfLSujmV1WffdHUtpPnYqO7w7iUC9MKs0ehUgwL5Q9bEE5YbgJkMj4KUqe3WfkLY5TWlp08cgp/im8PuZq1LRQqeOnCbTCC8WhlWBfSu468Y676YwSwDTm0xfAXoh3S4smP23Xbe4rUDInYOhqDh5pouO87OMpsuqdV8Y4NI/XUQecqZGO57Vph73tu8cnMna3Ksc3YjrO6zzb9q8enECHJkk0Mc4PGm/42ls/spaGUM9hAK4g8WgBNv6jAkZjhE8/TaHKBk9v7mjidjyC6CXZUn7ADexHvXs0Vef4DtnYLc9W5jWMXEGyKemOY0L8F2EABANJ9ObX485dYLxV7Dq5frE+MPAJR0nEZtmYH1I8Gae5bCL13DBpowzsLjvC0H6hMmRczdaX6IzjI1nX4Jc/qojn7crBf7K2KgSUJjBf3ZKqqsHK0AM/l2cmQ+VFtmBrEQ==";
    const PLAIN: &str = r#"{"v":1,"m":"00000000-0000-0000-0000-00000000C10D devbox","p":7,"k":"claude","s":"waiting","msg":"Allow cargo test --release?","t":1761512345.5}"#;

    fn alert() -> Alert {
        Alert::basic("claude", "waiting", Some("Allow cargo test --release?".into()), 1761512345.5)
    }

    #[test]
    fn matches_the_ios_vector() {
        assert_eq!(collapse_id(LABEL, 7), "2d85134107d287e04043e26b56beefb2");
        // Ours is PLAIN padded. CT is PLAIN unpadded, sealed by clothod; CT_IOS is PLAIN
        // unpadded, sealed by iOS.
        let ours = String::from_utf8(plaintext(LABEL, 7, &alert())).unwrap();
        assert_eq!(ours, PADDED);
        assert_eq!(ours.len(), PAD_TO);
        assert_eq!(open(SK, CT_PADDED, collapse_id(LABEL, 7).as_bytes()).unwrap(), PADDED.as_bytes(), "the padded vector for iOS");
        let opened = open(SK, CT, collapse_id(LABEL, 7).as_bytes()).expect("opens the Rust-sealed unpadded ciphertext");
        assert_eq!(String::from_utf8(opened).unwrap(), PLAIN);
        let opened = open(SK, CT_IOS, collapse_id(LABEL, 7).as_bytes()).expect("opens the iOS-sealed (CryptoKit) ciphertext");
        assert_eq!(opened, PLAIN.as_bytes(), "the iOS-sealed vector opens to PLAIN byte for byte");
        assert!(open(SK, CT_IOS, b"another pane").is_none(), "aad binds the collapse id on the iOS-sealed vector too");
        let ours = seal(PK, PLAIN.as_bytes(), collapse_id(LABEL, 7).as_bytes()).unwrap();
        assert_eq!(open(SK, &ours, collapse_id(LABEL, 7).as_bytes()).unwrap(), PLAIN.as_bytes());
        assert!(open(SK, &ours, b"another pane").is_none(), "aad binds the collapse id");
    }

    #[test]
    fn long_messages_are_cut_on_a_char_boundary() {
        let a = Alert { message: Some("é".repeat(300)), ..alert() };
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 1, &a)).unwrap();
        let msg = v["msg"].as_str().unwrap();
        assert!(msg.len() <= MAX_MSG && msg.len() >= MAX_MSG - 1, "{}", msg.len());
    }

    /// A done alert with every detail, as a real Claude turn produces it.
    fn full() -> Alert {
        Alert {
            kind: "claude".into(),
            state: "done".into(),
            message: Some("All 61 tests pass. I fixed the flaky timing test by measuring from the report instead of the first delivery.".into()),
            since: 1761512345.5,
            prompt: Some("fix the flaky push test on macOS".into()),
            tool: None,
            tool_input: None,
            request: None,
            duration: Some(254),
            workspace_id: Some(3),
            workspace: Some("clotho".into()),
            tab: Some("clothod".into()),
            project: Some("clotho".into()),
            summary: None,
            needs_user: None,
            ..Default::default()
        }
    }

    #[test]
    fn the_summary_goes_in_sm_only_when_there_is_one() {
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 7, &full())).unwrap();
        assert!(v.get("sm").is_none(), "{v}");
        let a = Alert { summary: Some("All tests pass. The flaky test is fixed.".into()), ..full() };
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 7, &a)).unwrap();
        assert_eq!(v["sm"], "All tests pass. The flaky test is fixed.");
        assert_eq!(v["msg"], full().message.unwrap(), "msg is kept");
        // Long and escape-heavy everything: the record still fits, and msg is cut before sm.
        let big = |c: &str| Some(c.repeat(2000));
        let a = Alert { message: big("\\"), prompt: big("\\"), tool_input: big("\\"), summary: big("s"), ..full() };
        let raw = plaintext(LABEL, 7, &a);
        assert!(raw.len() <= MAX_RECORD, "{}", raw.len());
        let v: Value = serde_json::from_slice(&raw).unwrap();
        assert_eq!(v["sm"].as_str().unwrap().len(), MAX_SUMMARY, "{v}");
    }

    #[test]
    fn the_label_goes_in_nu_only_when_known() {
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 7, &full())).unwrap();
        assert!(v.get("nu").is_none(), "{v}");
        for nu in [true, false] {
            let raw = plaintext(LABEL, 7, &Alert { needs_user: Some(nu), ..full() });
            assert_eq!(raw.len(), PAD_TO, "still one padded size");
            let v: Value = serde_json::from_slice(&raw).unwrap();
            assert_eq!(v["nu"], json!(nu));
            assert_eq!(v["msg"], full().message.unwrap(), "the rest is unchanged");
        }
    }

    fn test_reg() -> Reg {
        Reg {
            device: "d".into(),
            handle: "h".into(),
            key: PK.into(),
            label: LABEL.into(),
            relay: "https://relay.example".into(),
            env: "production".into(),
            created: 0.0,
            last_error: None,
            blocked: false,
            clear_enabled: false,
            done_push: "auto".into(),
        }
    }

    #[test]
    fn only_a_plain_done_is_silent() {
        let reg = test_reg();
        let body_of = |state: &str, nu: Option<bool>| body(&reg, 7, &Alert { state: state.into(), needs_user: nu, ..full() }).unwrap();
        let b = body_of("done", Some(false));
        assert_eq!(b["silent"], json!(true));
        assert!(open(SK, b["ciphertext"].as_str().unwrap(), b["collapse_id"].as_str().unwrap().as_bytes()).is_some(), "the record is sealed as before");
        for (state, nu) in [("done", Some(true)), ("done", None), ("waiting", Some(true)), ("waiting", Some(false)), ("error", Some(true)), ("error", Some(false)), ("error", None)] {
            assert!(body_of(state, nu).get("silent").is_none(), "{state} {nu:?}");
        }
        // The test alert (`push.test`) has no label: it sounds.
        let test = body(&reg, 0, &Alert::basic("clotho", "done", Some("Test alert".into()), 1.0)).unwrap();
        assert!(test.get("silent").is_none());
    }

    /// `silent` is the JSON boolean `true`, or the body has no such key: the relay answers 400
    /// to a `null`, which blocks the registration.
    #[test]
    fn silent_is_true_or_absent() {
        let reg = test_reg();
        for state in ["starting", "running", "waiting", "done", "error", "idle", ""] {
            for nu in [None, Some(true), Some(false)] {
                let b = body(&reg, 7, &Alert { state: state.into(), needs_user: nu, ..full() }).unwrap();
                let text = b.to_string();
                let quiet = state == "done" && nu == Some(false);
                assert_eq!(text.contains(r#""silent":true"#), quiet, "{state} {nu:?}: {text}");
                assert_eq!(text.matches(r#""silent""#).count(), usize::from(quiet), "{state} {nu:?}: {text}");
                assert!(!text.contains(r#""silent":null"#) && !text.contains(r#""silent":false"#), "{state} {nu:?}: {text}");
                match b.get("silent") {
                    Some(v) => assert!(quiet && *v == Value::Bool(true), "{state} {nu:?}: {v}"),
                    None => assert!(!quiet, "{state} {nu:?}"),
                }
                // Nothing else in the body is null either.
                assert!(b.as_object().unwrap().values().all(|v| !v.is_null()), "{state} {nu:?}: {text}");
            }
        }
    }

    #[test]
    fn the_shown_title_is_the_apps() {
        let cwd = Some("/home/me/Projects/clotho");
        // The Tab's own title wins, as it is.
        assert_eq!(shown_title(Some("deploys"), Some("✳ Fixing tests"), cwd), "deploys");
        assert_eq!(shown_title(Some(""), Some("vim"), cwd), "vim", "an empty Tab title is none");
        // The pane's title, without its status glyph.
        for (title, want) in [
            ("✳ Fixing tests", "Fixing tests"),
            ("⠋ Building", "Building"),
            ("· Thinking", "Thinking"),
            ("* Fixing tests", "Fixing tests"),
            ("• one", "one"),
            ("● ready", "ready"),
            ("✢  two spaces ", "two spaces"),
            ("\u{1F916} bot", "bot"),
            ("→ next", "next"),
            ("  vim main.rs  ", "vim main.rs"),
            // A glyph that is part of a word, letters, digits and plain punctuation stay.
            ("✳Fixing", "✳Fixing"),
            ("*scratch*", "*scratch*"),
            ("(main) zsh", "(main) zsh"),
            ("# root", "# root"),
            ("~ home", "~ home"),
            ("+ plus", "+ plus"),
            ("é accent", "é accent"),
            ("✳ ✳ twice", "✳ twice"),
        ] {
            assert_eq!(shown_title(None, Some(title), cwd), want, "{title:?}");
        }
        // A bare Claude Code is the folder.
        assert_eq!(shown_title(None, Some("Claude Code"), cwd), "clotho");
        assert_eq!(shown_title(None, Some("✳ Claude Code"), cwd), "clotho");
        assert_eq!(shown_title(None, Some("Claude Code"), Some("/home/me/Projects/clotho/")), "clotho");
        assert_eq!(shown_title(None, Some("Claude Code"), None), "Claude Code");
        assert_eq!(shown_title(None, Some("Claude Code"), Some("/")), "Claude Code");
        assert_eq!(shown_title(None, Some("Claude Code review"), cwd), "Claude Code review");
        // No title (none, blank, or only a glyph): the folder.
        for title in [None, Some(""), Some("   "), Some("✳"), Some(" ✳ ")] {
            assert_eq!(shown_title(None, title, cwd), "clotho", "{title:?}");
        }
        assert_eq!(shown_title(None, None, Some("/")), "/");
        // Nothing at all.
        assert_eq!(shown_title(None, None, None), "Shell");
        assert_eq!(shown_title(None, Some("✳"), Some("")), "Shell");
        // Held to the record's cap for names, on a char boundary.
        for long in [shown_title(Some(&"é".repeat(200)), None, None), shown_title(None, Some(&"é".repeat(200)), None), shown_title(None, None, Some(&format!("/tmp/{}", "é".repeat(200))))] {
            assert_eq!(long, "é".repeat(MAX_NAME / 2));
        }
    }

    /// A done turn that asks something (`nu` true), and a plain done one (`nu` false).
    fn nu_true() -> Alert {
        Alert { message: Some("Both fixes are ready. Should I push them, or do you want to read the diff first?".into()), needs_user: Some(true), ..full() }
    }

    fn nu_false() -> Alert {
        Alert { needs_user: Some(false), ..full() }
    }

    /// A done turn that asks something: `nu_true()`, padded to 1024 bytes.
    const NU_TRUE: &str = r#"{"v":1,"m":"00000000-0000-0000-0000-00000000C10D devbox","p":7,"k":"claude","s":"done","msg":"Both fixes are ready. Should I push them, or do you want to read the diff first?","t":1761512345.5,"q":"fix the flaky push test on macOS","pj":"clotho","tb":"clothod","w":"clotho","wid":3,"d":254,"nu":true,"pad":"                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           "}"#;
    /// NU_TRUE sealed to PK (by clothod, `print_vectors`), for iOS to open with SK.
    const CT_NU_TRUE: &str = "Dx3qmBHkrYzps9SKQuYVYsuIBJhO11enqxWxSjXHS2DmafmsPY9YgzURuM6WdkLYzWtz9KS0iYIJSwPfmAsarSx25k0E1GmWHU+NYxnvaQnMONLhTWQ3lnGhOOa2+uZPKHCQkDmG8qohNP1wah+piyNtzWcJ4vwlntHF2H/urb03fYn1/9ToF5QVcSGc4m7xiAKok2XT1hlFG5t7o/kfIniekFHxJlIcSPgNrYlz0Xwd83k7e4FHkdTqBL0RQFUlEaa7SgbbMxPG4Sv+Z+RKi3H1ibrzU5bmsFL/BUscYQV3d4BK2Mql5iPhTduiB4HJaWgUU3pkn+p2unczy/p/cR1Ok7PLXsvyNUUUDaSFbVSOTOOz3QZnPNxbkvO95Rkw/kg7mZqcmE0M/yaHrBWA8K7tZn/ZpRTF4qYvhrT1xqtqaf+CVo49dbKncdPc8yNsZ6r11h2c6lXp8NsH38aYDBgJYGZYigkYuq4kxB0nM2XlqhE1FF+V7TThSxIoIct0I7S3x+JjbxiKMYO9VxBqUZ3znqsQ2Z9Bz7OIeax1SBocESoDhFSpPsGdRV2VKQdvPF7DfHxLkjaGhi9EB3wV8fl+9eL+ZYuj4OqFfbrw2NfkA9abpwVq75gzQiuVuRyZiV0j1zzs+AEbtWOIBQMeiQbEwyQ0w0117DBKcQAEbYALnvF+eWGs95mazzvI+tqrWS1JUZdkzqTdG7PDaWDLgAi9tTBVI3B1J8VBl7565t12/0R5oRwNEyJjcowmtM/Vo8IDFpPhFP1wlIelgBA4K1rgwfwzZqN3ZRfdxfpmg3jfwUi0XCwxyolOV/gZYAdHLmtd9I4Bk60so8C8Z1KOEZN3/H3YWeKuJQXfNJofPjOn5LLsH0zG6pVR49cj1RmaCW92ix17KSdhLQMX7gFL0wShadtEAe+4hhwRiRmmrXy6EUGAtc0do+tpY7V4IQgAxTGH8jKsh9gweBAcZ21ZaP/yqbcXjrlZH5YW1HHPzZyrbmLTxcyDRsbwNCh4/H2hWGyr57UCDB0yQdF5DS62xwzJJjOXVg8U+EJDvvLAwY+Wm3+Y36CXqqxScWFaCvrVpT+oZv0TfM0jJXRKTSmjs5sVs9JmPzjqwXFtpypKUlLpEOxYv6I2V4PmPvQZnX6XkrDXqGCS47vw3W4kXQ6hKFAFf+kvAxmfQKakzysgQ7qVyL00SmFVovdNp7JU9BTcFLb0hCsCl2HmYQSf26AbGkBg63IpkxjfMx4Y3g7sCe7w9IxQgNZbfOOdrBmaP6hEkYlq9luI2G84Rib67hi+65Qqv4r9gFHk5m21i5bY25+UgdTXwqsz9v68ZBR/0OVPrFi5zFd5W4oXnnGl0mPvkcbEGxyUaYv8fMb9ulVbZlbbUG+lpyvT6Pytbq0BlWmBk4lTf1cVySOlKkVLnqj3Dg==";
    /// A plain done turn: `nu_false()`, padded to 1024 bytes.
    const NU_FALSE: &str = r#"{"v":1,"m":"00000000-0000-0000-0000-00000000C10D devbox","p":7,"k":"claude","s":"done","msg":"All 61 tests pass. I fixed the flaky timing test by measuring from the report instead of the first delivery.","t":1761512345.5,"q":"fix the flaky push test on macOS","pj":"clotho","tb":"clothod","w":"clotho","wid":3,"d":254,"nu":false,"pad":"                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              "}"#;
    /// NU_FALSE sealed to PK (by clothod, `print_vectors`), for iOS to open with SK.
    const CT_NU_FALSE: &str = "AYfkADlh+MiCzsIrrzGqBccHN5eNWxlsaDP6y8ygEH4KIXwNUO5M8Hlof0t+fm7mQwg80GPcId9ZJeo4DB1n22tNlG8xlWepFDLaqKrwsifcK32rkKul5dl9KhXj8FwfKM023+fcum9M2+zg2wFJpAmbbP9QeXSxCWrRPmIaFPL6WpHaWGyfshSRNJjOL4gEd6oRCIWcyR739iQaB0ZIfdC11Etlu3L60uIxvkTTlzDKHEr5aXZ9PDWOamOp7eaIWF877EcaF03ZTOXbWhWUBoXQsWpb6yjtxOD1cMkCJWZfZqBhc7WzE/vMTPCA4K9x+oInMsrvqku3l2CIQSMpAkTg80OrEYcrgI696XbbyUfbXu206ENIhUY6Wxm4x0SeL2p5ynbU6dA8x4NQQpEbs2yNQ2yFjCPD89V6FZ4FVuIXRzOEGbyshIGzGedU3xduvFmwp/AznJl5p+KQX9lN3EbDqy+RhSV/ntNN3jKQ7NyRMxQU/9iDnOThisUnuRy2iUN+fCjJNxYZG1xuKpmHe/GFVq+BlV8+5pZFwtW7Q2G777vhtsZ/F4v7URhrK/Tli3g8w2bRr8o/o8mrqyRLWkgt2QqdBEkipBnDIucKabZIKOPHnBHkVJnk5inXdFAMHtWG4eahFv2Dc9TXMiOHTHpQKeXBEZuy8OEr8dKtaYJzt2PQA/zv3PA8kt9XL3CcQYUVXR9YehVvzVDJGOPy+6jpZlWs7tNv4SRlcXisP2iY5SAS0MS+Bn3Y+M+iG+EQDMarfTNdvVYX56mUByLUPixcHMBGIjGDu8UBnghMRW/oQfdwySAb8bV3I/1yD+10uEFKesFtU3NtelDlatrxRT7oLQYBPR7dG4x5UbtqtYfwqaAn8x+MEBBxVmunQ5Ft1phRsVcX8HcSoJ0aYS6TuV+KrsHV7ZQng9IcuoYJKOSeF/PgrIaBHPCX5xC27i+gXL4QmFyl/EL/+ZucCT7gY8QWiTKopkELy5i+kshNK/ARCmbBBLtQA2bdjoebmxVAEXx+cl7pah9wCsQ6QAby7v84kuZlABUckRC0Epa9vp74sVVQu7IUvpeuWGOdCusOCavvAQKgaBoW9toQr0Q4jIzpPH5GhyekixlWdEc97rCOzdFqxphRDcB2Qx91lQZnU1CtRrbbsa2j9MeECgBsq/ZfJYeTcp8je0gV+RShJRaQdHLR4+StrF3IfyHFqyGXs54YO6WcfPbD5zng8sLsvZvssOiT0Sv46LrevWcyxYUwbS8XVHLJ92Rb89RjtGNQijf8jJAud511PkKbIJMbUkUgxatB+0h6pVBAx3D3IWXt2arqG3OgZfh7H1t+g8YPSxGHKlAXVf9MI7ppnxO8QurOJ4PLtjZaL9Wdw7IsvdkV8XUx3XsDe3YajCk/w2vG2b1aLebkx0tLT3u0us9TqQ==";

    #[test]
    fn the_nu_vectors_open() {
        let aad = collapse_id(LABEL, 7);
        for (name, alert, plain, ct, nu) in [("NU_TRUE", nu_true(), NU_TRUE, CT_NU_TRUE, true), ("NU_FALSE", nu_false(), NU_FALSE, CT_NU_FALSE, false)] {
            assert_eq!(plain.len(), PAD_TO, "{name}");
            assert_eq!(std::str::from_utf8(&plaintext(LABEL, 7, &alert)).unwrap(), plain, "{name}");
            assert_eq!(open(SK, ct, aad.as_bytes()).unwrap(), plain.as_bytes(), "{name}");
            assert!(open(SK, ct, b"another pane").is_none(), "{name}: aad binds the collapse id");
            let v: Value = serde_json::from_str(plain).unwrap();
            assert_eq!((v["s"].clone(), v["nu"].clone()), (json!("done"), json!(nu)), "{name}");
        }
    }

    /// Seals the `nu` vectors anew, to paste in above: `cargo test -p clothod --lib
    /// print_vectors -- --ignored --nocapture`. Every run seals anew (HPKE is randomised), so
    /// new ciphertexts must be copied to the iOS side too (ClothoTests/PushTests).
    #[test]
    #[ignore]
    fn print_vectors() {
        let aad = collapse_id(LABEL, 7);
        for (name, a) in [("NU_TRUE", nu_true()), ("NU_FALSE", nu_false())] {
            let plain = plaintext(LABEL, 7, &a);
            println!("{name}: {}", std::str::from_utf8(&plain).unwrap());
            println!("CT_{name}: {}", seal(PK, &plain, aad.as_bytes()).unwrap());
        }
    }

    #[test]
    fn decisions_are_logged_without_the_alerts_text() {
        assert_eq!(decision("sent", 7, "claude", "done", Some(false), true, Some(2), None), "push sent pane=7 agent=claude state=done label=done silent devices=2");
        assert_eq!(decision("sent", 7, "claude", "done", Some(false), false, Some(1), None), "push sent pane=7 agent=claude state=done label=done devices=1");
        assert_eq!(decision("dropped", 7, "claude", "done", Some(false), true, None, Some("settled away")), "push dropped pane=7 agent=claude state=done label=done reason=settled away");
        assert_eq!(decision("held", 7, "claude", "waiting", Some(true), false, None, None), "push held pane=7 agent=claude state=waiting label=needs-you");
        assert_eq!(decision("dropped", 3, "codex", "done", None, false, None, Some("seen at the Mac")), "push dropped pane=3 agent=codex state=done label=unknown reason=seen at the Mac");
        assert_eq!(decision("dropped", 3, "claude", "done", Some(true), false, Some(1), Some("rate limited")), "push dropped pane=3 agent=claude state=done label=needs-you devices=1 reason=rate limited");
        // A reported kind is any text: it stays one word on one line.
        assert_eq!(decision("dropped", 1, "my agent\nx", "", None, false, None, Some("muted")), "push dropped pane=1 agent=my-agent-x state=- label=unknown reason=muted");
    }

    /// A held push goes when the hold ends, unless the pane was seen or stopped asking first.
    #[test]
    fn a_held_push_is_dropped_when_the_pane_is_seen() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let dir = tempfile::tempdir().unwrap();
            let push = Push::load(dir.path());
            // Nothing listens there: the send itself fails, after the decision under test.
            let reg = json!({"device": "d", "handle": "h", "key": PK, "label": LABEL, "relay": "http://127.0.0.1:1"});
            assert!(push.request("push.register", &reg).await.is_ok());
            let hold = Some(Duration::from_millis(150));
            let after = Duration::from_millis(400);
            let sent = |pane: u64| push.inner.lock().unwrap().panes.get(&pane).is_some_and(|ps| ps.last_sent.is_some());
            let held = || push.held.load(Ordering::Relaxed);
            let rise = |pane: u64| push.attention(pane, true, Some(full()), false, None, hold);
            let settle = || tokio::time::sleep(Duration::from_millis(30));

            rise(1);
            rise(2);
            rise(3);
            settle().await;
            assert_eq!(held(), 3);
            assert!(!sent(1) && !sent(2) && !sent(3), "nothing goes during the hold");
            push.seen(9);
            assert_eq!(held(), 3, "another pane seen changes nothing");
            push.seen(2);
            push.attention(3, false, None, false, None, None);
            assert_eq!(held(), 1);
            tokio::time::sleep(after).await;
            assert_eq!(held(), 0);
            assert!(sent(1), "not seen: sent when the hold ends");
            assert!(!sent(2), "seen at the Mac: dropped");
            assert!(!sent(3), "attention cleared: dropped");

            // Held from the rise on, the wait for the rewrite included: seen then is dropped too.
            let (_tx, rx) = tokio::sync::watch::channel(None);
            push.attention(6, true, Some(full()), false, Some(rx), hold);
            assert_eq!(held(), 1);
            push.seen(6);
            assert_eq!(held(), 0);
            tokio::time::sleep(after).await;
            assert!(!sent(6), "seen while its rewrite ran: dropped");

            // A rewrite that comes at any time during the hold goes out with the push.
            let (tx, rx) = tokio::sync::watch::channel(None);
            push.attention(7, true, Some(Alert { needs_user: Some(false), ..full() }), false, Some(rx), hold);
            tokio::time::sleep(Duration::from_millis(100)).await;
            assert!(!sent(7));
            tx.send(Some(crate::summary::Rewrite { text: "It asks which one.".into(), needs_user: Some(true) })).unwrap();
            tokio::time::sleep(after).await;
            let latest = push.inner.lock().unwrap().panes[&7].alert.clone().unwrap();
            assert!(sent(7));
            assert_eq!((latest.summary.as_deref(), latest.needs_user), (Some("It asks which one."), Some(true)));

            // A quiet rise is never held; without a hold it goes at once.
            push.attention(4, true, Some(full()), true, None, hold);
            push.attention(5, true, Some(full()), false, None, None);
            settle().await;
            assert_eq!(held(), 0);
            assert!(!sent(4) && sent(5));
        });
    }

    /// What the daemon stores of a hold, and takes back after a restart: when it ends. Every
    /// begin and end of a hold is told, so it is stored then.
    #[test]
    fn a_hold_can_be_stored_and_held_again() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let dir = tempfile::tempdir().unwrap();
            let push = Push::load(dir.path());
            let reg = json!({"device": "d", "handle": "h", "key": PK, "label": LABEL, "relay": "http://127.0.0.1:1"});
            assert!(push.request("push.register", &reg).await.is_ok());
            let changes = Arc::new(AtomicUsize::new(0));
            let n = changes.clone();
            push.on_hold_change(move || {
                n.fetch_add(1, Ordering::Relaxed);
            });
            let changed = || changes.swap(0, Ordering::Relaxed);
            let sent = |pane: u64| push.inner.lock().unwrap().panes.get(&pane).is_some_and(|ps| ps.last_sent.is_some());

            assert_eq!(push.held_until(1), None);
            push.attention(1, true, Some(full()), false, None, Some(Duration::from_secs(60)));
            let until = push.held_until(1).expect("held");
            assert!((until - unix_now() - 60.0).abs() < 5.0, "{until}");
            assert_eq!(changed(), 1, "the hold began");
            push.seen(1);
            assert_eq!((push.held_until(1), changed()), (None, 1), "the hold ended");

            // After a restart: held for what was left, then sent.
            push.restore_held(2, full(), Duration::from_millis(150));
            assert!(push.held_until(2).is_some() && !sent(2));
            assert_eq!(changed(), 1);
            tokio::time::sleep(Duration::from_millis(400)).await;
            assert!(sent(2) && push.held_until(2).is_none());
            assert_eq!(changed(), 1, "sent: the hold ended");
            // Nothing left of the hold: sent at once.
            push.restore_held(3, full(), Duration::ZERO);
            tokio::time::sleep(Duration::from_millis(50)).await;
            assert!(sent(3) && push.held_until(3).is_none());
            // Seen after the restart: dropped, as before it.
            push.restore_held(4, full(), Duration::from_millis(150));
            push.seen(4);
            tokio::time::sleep(Duration::from_millis(400)).await;
            assert!(!sent(4));
        });
    }

    /// The agent's message changed during the hold: the push that goes out is the new one, and
    /// the rewrite of the earlier message is not put into it.
    #[test]
    fn a_held_push_goes_out_with_the_latest_message() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let dir = tempfile::tempdir().unwrap();
            let push = Push::load(dir.path());
            let reg = json!({"device": "d", "handle": "h", "key": PK, "label": LABEL, "relay": "http://127.0.0.1:1"});
            assert!(push.request("push.register", &reg).await.is_ok());
            let plain = Alert { message: Some("All tests pass.".into()), needs_user: Some(false), ..full() };
            let asks = Alert { message: Some("Should I push?".into()), summary: Some("Should I push?".into()), needs_user: Some(true), ..full() };
            let now = |pane: u64| push.inner.lock().unwrap().panes[&pane].alert.clone().unwrap();

            // Already sent: nothing to replace.
            push.attention(1, true, Some(plain.clone()), false, None, None);
            push.refresh(1, asks.clone(), true);
            assert_eq!(now(1).needs_user, Some(false));

            let (tx, rx) = tokio::sync::watch::channel(None);
            push.attention(2, true, Some(plain), false, Some(rx), Some(Duration::from_millis(150)));
            push.refresh(2, asks, true);
            tx.send(Some(crate::summary::Rewrite { text: "The tests pass.".into(), needs_user: Some(false) })).unwrap();
            tokio::time::sleep(Duration::from_millis(400)).await;
            let a = now(2);
            assert!(push.inner.lock().unwrap().panes[&2].last_sent.is_some());
            assert_eq!((a.message.as_deref(), a.summary.as_deref(), a.needs_user), (Some("Should I push?"), Some("Should I push?"), Some(true)));
        });
    }

    /// A push delayed by the per-pane interval belongs to its rise. When that rise cleared and
    /// another rose (still waiting for its rewrite), the delayed send is not that one's: the
    /// new rise goes once, with its rewrite; without a rewrite, once the interval has passed.
    #[test]
    fn a_delayed_push_is_not_sent_for_a_later_rise() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let dir = tempfile::tempdir().unwrap();
            let push = Push::load(dir.path());
            let reg = json!({"device": "d", "handle": "h", "key": PK, "label": LABEL, "relay": "http://127.0.0.1:1"});
            assert!(push.request("push.register", &reg).await.is_ok());
            let sent = || push.inner.lock().unwrap().sent.get("d").map_or(0, |s| s.len());
            // The pane's last push went so long ago that 300 ms of its interval are left.
            let left = Duration::from_millis(300);
            let age = |pane: u64| {
                let at = Instant::now().checked_sub(timing().per_pane - left).unwrap();
                push.inner.lock().unwrap().panes.get_mut(&pane).unwrap().last_sent = Some(at);
            };
            let ask = Alert { message: Some("Should I push?".into()), needs_user: Some(true), ..full() };

            // Sent; cleared; a rise that is delayed; cleared; a rise that waits for its rewrite.
            push.attention(1, true, Some(ask.clone()), false, None, None);
            assert_eq!(sent(), 1);
            age(1);
            push.attention(1, false, None, false, None, None);
            push.attention(1, true, Some(ask.clone()), false, None, None);
            push.attention(1, false, None, false, None, None);
            let (tx, rx) = tokio::sync::watch::channel(None);
            push.attention(1, true, Some(ask.clone()), false, Some(rx), None);
            tokio::time::sleep(left + Duration::from_millis(200)).await;
            assert_eq!(sent(), 1, "the delayed send of the earlier rise took the new one, without its rewrite");
            tx.send(Some(crate::summary::Rewrite { text: "It asks whether to push.".into(), needs_user: Some(true) })).unwrap();
            tokio::time::sleep(Duration::from_millis(200)).await;
            assert_eq!(sent(), 2, "sent once the rewrite came");
            {
                let g = push.inner.lock().unwrap();
                let ps = &g.panes[&1];
                assert_eq!(ps.alert.as_ref().unwrap().summary.as_deref(), Some("It asks whether to push."));
                assert!(!ps.pending && ps.delayed.is_none(), "nothing left to send a second time");
            }

            // The same without a rewrite: the later rise still goes, once, when the interval ends.
            push.attention(2, true, Some(ask.clone()), false, None, None);
            assert_eq!(sent(), 3);
            age(2);
            push.attention(2, false, None, false, None, None);
            push.attention(2, true, Some(ask.clone()), false, None, None);
            push.attention(2, false, None, false, None, None);
            push.attention(2, true, Some(ask), false, None, None);
            assert_eq!(sent(), 3, "within the interval");
            tokio::time::sleep(left + Duration::from_millis(200)).await;
            assert_eq!(sent(), 4);
            let g = push.inner.lock().unwrap();
            assert!(!g.panes[&2].pending && g.panes[&2].delayed.is_none());
        });
    }

    #[test]
    fn records_carry_the_turns_details() {
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 7, &full())).unwrap();
        for (k, want) in [("q", json!("fix the flaky push test on macOS")), ("d", json!(254)), ("wid", json!(3)), ("w", json!("clotho")), ("tb", json!("clothod")), ("pj", json!("clotho"))] {
            assert_eq!(v[k], want, "{k}");
        }
        assert!(v.get("tool").is_none() && v.get("cmd").is_none(), "absent details are left out: {v}");
        let waiting = Alert { state: "waiting".into(), message: Some("Claude needs your permission to use Bash".into()), tool: Some("Bash".into()), tool_input: Some("npm test".into()), duration: None, ..full() };
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 7, &waiting)).unwrap();
        assert_eq!((v["tool"].clone(), v["cmd"].clone()), (json!("Bash"), json!("npm test")));
        assert!(v.get("d").is_none());
        // A basic alert is byte for byte what older daemons sent (the shared vector).
        assert_eq!(std::str::from_utf8(&plaintext(LABEL, 7, &alert())).unwrap(), PADDED);
    }

    /// Every text at its cap, in 4-byte characters and in characters JSON escapes six-fold:
    /// the record stays within MAX_RECORD (the relay's limit), and texts are cut in order:
    /// a later one is cut only once every earlier one is empty.
    #[test]
    fn full_records_fit_and_cut_the_result_first() {
        for ch in ["\u{1F600}", "\u{1}", "é"] {
            let big = |n: usize| Some(ch.repeat(n));
            let a = Alert { message: big(400), prompt: big(240), tool: big(96), tool_input: big(240), workspace: big(96), tab: big(96), project: big(96), request: Some("f".repeat(16)), ..full() };
            let rec = plaintext(&ch.repeat(100), 7, &a);
            assert!(rec.len() <= MAX_RECORD && rec.len() % PAD_TO == 0, "{ch:?}: {}", rec.len());
            assert!(seal(PK, &rec, b"x").unwrap().len() <= 3000);
            let v: Value = serde_json::from_slice(&rec).unwrap();
            let caps = [("msg", MAX_MSG), ("q", MAX_PROMPT), ("cmd", MAX_TOOL_INPUT), ("pj", MAX_NAME), ("tb", MAX_NAME), ("w", MAX_NAME)];
            let len = |k: &str| v[k].as_str().map_or(0, str::len);
            let full_len = |cap: usize| cap - cap % ch.len();
            for (i, (k, cap)) in caps.iter().enumerate() {
                if len(k) < full_len(*cap) {
                    for (earlier, _) in &caps[..i] {
                        assert_eq!(len(earlier), 0, "{ch:?}: {k} was cut while {earlier} was not empty");
                    }
                }
            }
            if ch == "\u{1}" {
                assert!(len("msg") < full_len(MAX_MSG), "six-fold escapes overflow: the result is cut first");
            }
        }
    }

    /// A permission wait with its request id (`rq`), for iOS's Allow/Deny actions.
    fn permission() -> Alert {
        Alert {
            state: "waiting".into(),
            message: Some("Claude needs your permission to use Bash".into()),
            prompt: Some("run the phone test".into()),
            tool: Some("Bash".into()),
            tool_input: Some("date > /tmp/clotho-phone-test.txt".into()),
            request: Some("87b99bd3910be450".into()),
            duration: None,
            ..full()
        }
    }

    /// The permission vector iOS pins: its notification gets the Allow/Deny category and the
    /// request id from `rq`.
    const PERMISSION: &str = r#"{"v":1,"m":"00000000-0000-0000-0000-00000000C10D devbox","p":7,"k":"claude","s":"waiting","msg":"Claude needs your permission to use Bash","t":1761512345.5,"q":"run the phone test","cmd":"date > /tmp/clotho-phone-test.txt","pj":"clotho","tb":"clothod","w":"clotho","wid":3,"tool":"Bash","rq":"87b99bd3910be450","pad":"                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                "}"#;
    /// PERMISSION sealed to PK by clothod, for iOS to open with SK.
    const CT_PERMISSION: &str = "GO2U6qxLoSfGq56/pQlDPdcXC6pJtnjUBjnruelxeHZxNvOlIk4/0MmiOYevavq8+s2cs7dzeqV9hgTbCYdTX8kgf6TGyhpbHlerT7vzQA3IIDPlh5d3LXSwRYarSZ6UOtL2SGDU+HvMj2k72XpbaHu27shLXVi7mKb8DzC2V3wuEFm8jWKIQLI30k48olIzv46a34pAeOkxBeS3yThDIb6v4s+jlCSw2o9dNBmOmT40O/oU0VS7RPevdnWf39QjHn8HUWzltUCigV4sgN4/V02I1VDqiGNEOfSw3jOZNsv8UUuF+AZwYuxGfWOLex91CTs21kwIHNfEaPcESRLSecqgK4z+NZQuuYB7YL/5q3l0pyui+aF1Z1KzQssEPZopLLgCquQAHvYzEBfUqg2GTRz2qUTc28Z5jimEswO3AGTHz+Nmcx7mnjw7aLqZpUqjXAUYJk9Wsu2m6h6FIQj2sid2XVAtrB7gEK8PDjyWYhi5nIg9z+Kmfv158SOpwJHbRbLPRvSRQ563xKtZ6FULUIpuIBt9b9Deg38L0e/nM81x9RN3aCp4xaMNNKSrFLZ7xlmzomjrUrT0PHiRxoE6rx4h0C6uKJNnfYKvKlxmAUfIWXUuPzdlsPnM9jfh9bxxLhbu9YH1SmIfTD/53gegGSAaankmEiO9cIfB9FXTlEaAviMB6A2zQOQeZn1aZpadviRPgJeIJ/Abv22FhuWtCB4MF/c/Z/d01vOQGLvHqGYIkAqrBJ67UB/KuFde/owadwwZVYNmoMk8P9nt4gbU8Lf/J3g5wYVO2bEv8XregYBMHiVVgAXTb5dfMew/Rh0SFOBsrQwOBdK/lGUfse3DJPrYs95bd+qg2g/TxGjxowK1+tAc+elLeVC/XzW7GHxIfbQA4Hd/VTsbHgOhszt/X/Eq7Gm4+x5FEprXuEkFVSeODNv3CqObv5OChyK2+uLmH73HfbY4s/0C92sZ6UH1VRMpESvNvFkfgkyXR17FpuRa6k25fXrfNPxIWXsmyCGB9L4Q3Hi8vUEkkZd/o+5KjUmg+7qfcNpivTeNWbjVVb4+akgXOwvQ01/qCku4qMXLBbo4pfLlbmscPr9nYVFj4Pvw5W357d163SYTEusThclJtz0tk5nv/qqJQCcXJ8VxU5+pW1/n63L/eC7JUWoRc9b34jfMypWk4W2rL8Fg7mk1/yshIEBKjzZDyxO6HU6AbX9ixrXYGUJjDHVJKPZ95MOssxIbMa7X7B3GRe/wmzUW8GF+WeBTGPdDkCCmt6ugzAci7osqf5M+skfWo9iWbreTQWYSHiJdwKZN3qqORyxzvumONgopxQ8YZH2sINLorneaUrPCplLr9txQ9S23lmYGP74Yocny+AkhWe1X/ylgOBsU0YkW+nLf3h91SVvhduaVBdQaI0iIE4n9K04owQ==";

    #[test]
    fn the_permission_vector_opens() {
        assert_eq!(std::str::from_utf8(&plaintext(LABEL, 7, &permission())).unwrap(), PERMISSION);
        assert_eq!(open(SK, CT_PERMISSION, collapse_id(LABEL, 7).as_bytes()).unwrap(), PERMISSION.as_bytes());
        let v: Value = serde_json::from_str(PERMISSION).unwrap();
        assert_eq!((v["s"].clone(), v["rq"].clone(), v["tool"].clone()), (json!("waiting"), json!("87b99bd3910be450"), json!("Bash")));
    }

    #[test]
    fn live_activity_kinds_fit_the_relay() {
        let kind = |k: &str| Live { kind: k.into(), state: "running".into(), since: 1, started: 1, ..Default::default() }.content()["kind"].as_str().unwrap().to_string();
        assert_eq!(kind("claude"), "claude");
        assert_eq!(kind("Claude Code"), "claude-code");
        assert_eq!(kind("9lives"), "other");
        assert_eq!(kind(""), "other");
        assert_eq!(kind("ünï"), "other");
        assert_eq!(kind(&"a".repeat(40)).len(), 32);
    }

    #[test]
    fn live_activity_detail_fits_the_relay() {
        let live = |tool: Option<&str>, detail: Option<&str>, msg: Option<&str>| {
            Live { kind: "claude".into(), state: "waiting".into(), since: 1, started: 1, tool: tool.map(Into::into), detail: detail.map(Into::into), msg: msg.map(Into::into), ..Default::default() }.content()
        };
        // Absent keys are left out: older apps decode the rest.
        let bare = live(None, None, None);
        assert_eq!(bare.as_object().unwrap().len(), 4, "{bare}");
        let c = live(Some("Bash"), Some("npm test\n  && echo ok"), Some("Claude needs\tyour permission"));
        assert_eq!((c["tool"].as_str(), c["detail"].as_str(), c["msg"].as_str()), (Some("Bash"), Some("npm test && echo ok"), Some("Claude needs your permission")));
        // Tools the relay wouldn't take are left out; empty text too.
        assert_eq!(live(Some("mcp__github__create_pr"), None, None)["tool"], "mcp__github__create_pr");
        for t in ["", "two words", "naïve", &"a".repeat(65)] {
            assert!(live(Some(t), None, None).get("tool").is_none(), "{t}");
        }
        assert!(live(None, Some(" \n\t "), Some("")).as_object().unwrap().len() == 4);
        // Line separators go too; caps hold in UTF-8 bytes of the escaped string, ellipsis
        // included, whatever the text.
        assert_eq!(live_text("a\u{2028}b\u{2029}c\u{85}d", 100).as_deref(), Some("a b c d"));
        for text in ["x".repeat(1000), "é".repeat(1000), "🙂".repeat(1000), "\"".repeat(1000), "\\".repeat(1000), format!("a{}", "😀".repeat(500))] {
            let c = live(None, Some(&text), Some(&text));
            for (k, max) in [("detail", LIVE_DETAIL_MAX), ("msg", LIVE_MSG_MAX)] {
                let v = c[k].as_str().unwrap();
                let escaped = serde_json::to_string(v).unwrap().len() - 2;
                assert!(escaped <= max && escaped > max - 8, "{k}: {escaped} bytes");
                assert!(v.ends_with('…') && v.chars().count() <= max && v.encode_utf16().count() <= max);
            }
        }
        assert_eq!(live_text(&"y".repeat(LIVE_MSG_MAX), LIVE_MSG_MAX).unwrap().len(), LIVE_MSG_MAX, "exactly at the cap: kept whole");
        // The worst case stays well inside the relay's content cap.
        let worst = live(Some(&"m".repeat(64)), Some(&"\"".repeat(999)), Some(&"🙂".repeat(999)));
        assert!(worst.to_string().len() < 1024, "{}", worst.to_string().len());
    }

    #[test]
    fn the_full_vector_opens() {
        assert_eq!(std::str::from_utf8(&plaintext(LABEL, 7, &full())).unwrap(), FULL);
        assert_eq!(open(SK, CT_FULL, collapse_id(LABEL, 7).as_bytes()).unwrap(), FULL.as_bytes());
    }

    #[test]
    fn records_are_padded_to_a_fixed_size() {
        let len = |m: Option<&str>| plaintext(LABEL, 3, &Alert { message: m.map(String::from), ..alert() }).len();
        let sizes = [len(None), len(Some("y")), len(Some(&"a".repeat(MAX_MSG))), len(Some(&"\"".repeat(MAX_MSG)))];
        assert_eq!(sizes, [PAD_TO; 4], "every message length looks the same");
        // Escapes six-fold (control characters) in the message and the label: still at most
        // MAX_RECORD, and the relay takes the ciphertext.
        let worst = plaintext(&"\u{1}".repeat(500), 3, &Alert { message: Some("\u{1}".repeat(MAX_MSG)), ..alert() });
        assert_eq!(worst.len(), MAX_RECORD);
        let ct = seal(PK, &worst, b"x").unwrap();
        assert!(ct.len() <= 3000, "{} base64 chars", ct.len());
        assert!(serde_json::from_slice::<Value>(&worst).is_ok());
    }

    /// TLS works in this build (static musl builds bundle their own roots). Needs the network,
    /// so opt in: CLOTHOD_TEST_HTTPS=1.
    #[test]
    fn https_reaches_a_real_server() {
        if std::env::var_os("CLOTHOD_TEST_HTTPS").is_none() {
            return;
        }
        match post("https://example.com", &json!({})) {
            Outcome::Retry(e) if e.starts_with("relay unreachable") => panic!("{e}"),
            _ => {}
        }
    }

    #[test]
    fn relay_urls() {
        for ok in ["https://clotho-push.example.workers.dev", "http://127.0.0.1:8787", "http://localhost:8787/", "http://[::1]:1"] {
            assert!(check_relay(ok).is_ok(), "{ok}");
        }
        for no in ["http://example.com", "http://127.0.0.1.evil.com", "ftp://x", "https://", "http://localhostx:1"] {
            assert!(check_relay(no).is_err(), "{no}");
        }
    }

    #[test]
    fn v2_push_record_fields_padding_and_trim_order() {
        let a = Alert {
            tier: Some(AlertTier::Action),
            src: Some("hook".into()),
            replyable: Some(true),
            git_changes: Some("+128 -32 · 6f".into()),
            choices: vec!["Postgres".into(), "SQLite".into()],
            ny: Some((1..=30).collect()),
            batch: (1..=6).map(|i| BatchItem { p: i, tb: format!("Tab {i}"), k: "claude".into(), sm: Some("Finished work.".into()) }).collect(),
            ..full()
        };
        let rec = plaintext(LABEL, 7, &a);
        assert!(rec.len() <= MAX_RECORD && rec.len() % PAD_TO == 0, "{}", rec.len());
        let ct = seal(PK, &rec, collapse_id(LABEL, 7).as_bytes()).unwrap();
        assert!(ct.len() <= 3000);
        let opened: Value = serde_json::from_slice(&open(SK, &ct, collapse_id(LABEL, 7).as_bytes()).unwrap()).unwrap();
        assert_eq!(opened["tr"], "a");
        assert_eq!(opened["src"], "hook");
        assert_eq!(opened["replyable"], true);
        assert_eq!(opened["gc"], "+128 -32 · 6f");
        assert_eq!(opened["choices"], json!(["Postgres", "SQLite"]));
        assert_eq!(opened["ny"].as_array().unwrap().len(), MAX_NY);
        assert_eq!(opened["batch"].as_array().unwrap().len(), MAX_BATCH);
    }

    #[test]
    fn clear_record_is_strictly_1024_bytes_and_capped() {
        let cleared: Vec<u64> = (1..=50).collect();
        let ny: Vec<u64> = (100..=150).collect();
        let plain = clear_plaintext(LABEL, &cleared, &ny);
        assert_eq!(plain.len(), PAD_TO, "clear record must be strictly 1024B");
        let cid = clear_collapse_id(LABEL);
        assert_eq!(cid.len(), 32);
        assert_ne!(cid, collapse_id(LABEL, 0));
        let ct = seal(PK, &plain, cid.as_bytes()).unwrap();
        assert_eq!(ct.len(), 1432, "1024B HPKE ciphertext must fit relay MAX_CLEAR_CIPHERTEXT (1600)");
        let v: Value = serde_json::from_slice(&open(SK, &ct, cid.as_bytes()).unwrap()).unwrap();
        assert_eq!(v["v"], 2);
        assert_eq!(v["op"], "clear");
        assert_eq!(v["m"], LABEL);
        assert_eq!(v["cleared"].as_array().unwrap().len(), MAX_NY);
        assert_eq!(v["ny"].as_array().unwrap().len(), MAX_NY);
    }

    #[test]
    fn outer_body_tier_and_done_push_semantics() {
        let mut reg = Reg {
            device: "d1".into(),
            handle: "h1".into(),
            key: PK.into(),
            label: LABEL.into(),
            relay: "https://relay.example".into(),
            env: "production".into(),
            created: 0.0,
            last_error: None,
            blocked: false,
            clear_enabled: true,
            done_push: "auto".into(),
        };
        let action = Alert { tier: Some(AlertTier::Action), ..alert() };
        let b = body(&reg, 7, &action).unwrap();
        assert_eq!(b["tier"], "action");
        assert!(b.get("silent").is_none());

        let review = Alert { state: "done".into(), needs_user: Some(false), tier: Some(AlertTier::Review), ..alert() };
        let b = body(&reg, 7, &review).unwrap();
        assert_eq!(b["tier"], "review");
        assert_eq!(b["silent"], true);

        let watch = Alert { active_review: true, ..review.clone() };
        let b = body(&reg, 7, &watch).unwrap();
        assert_eq!(b["tier"], "review");
        assert!(b.get("silent").is_none());

        reg.done_push = "always".into();
        let b = body(&reg, 7, &review).unwrap();
        assert_eq!(b["tier"], "review");
        assert!(b.get("silent").is_none());
    }

    /// `pt` says the texts came from the pane's output (the agent's `plain_text`): only when so.
    #[test]
    fn the_record_has_pt_only_for_text_from_the_panes_output() {
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 7, &full())).unwrap();
        assert!(v.get("pt").is_none());
        let a = Alert { kind: "antigravity".into(), state: "waiting".into(), src: Some("osc".into()), plain: true, ..full() };
        let v: Value = serde_json::from_slice(&plaintext(LABEL, 7, &a)).unwrap();
        assert_eq!((&v["pt"], &v["src"]), (&json!(true), &json!("osc")));
        // The plain record's bytes are as before (the iOS vector).
        assert_eq!(String::from_utf8(plaintext(LABEL, 7, &alert())).unwrap(), PADDED);
    }

    /// The Live Activity's content has no such key: the relay refuses keys it does not know.
    #[test]
    fn live_activity_content_keys_are_unchanged() {
        let c = Live {
            kind: "antigravity".into(),
            state: "waiting".into(),
            since: 10,
            started: 5,
            tool: Some("run_command".into()),
            detail: Some("npm test".into()),
            msg: Some("Allow `npm test`?".into()),
            src: Some("osc".into()),
            replyable: Some(false),
        }
        .content();
        let mut keys: Vec<&str> = c.as_object().unwrap().keys().map(String::as_str).collect();
        keys.sort();
        assert_eq!(keys, ["detail", "kind", "msg", "replyable", "since", "src", "started", "state", "tool"]);
    }

    #[test]
    fn live_activity_includes_src_and_replyable() {
        let c = Live {
            kind: "claude".into(),
            state: "waiting".into(),
            since: 10,
            started: 5,
            src: Some("hook".into()),
            replyable: Some(true),
            ..Default::default()
        }
        .content();
        assert_eq!(c["src"], "hook");
        assert_eq!(c["replyable"], true);
        // Invalid src is omitted.
        let bad = Live { kind: "claude".into(), state: "running".into(), since: 1, started: 1, src: Some("bogus".into()), ..Default::default() }.content();
        assert!(bad.get("src").is_none());
    }

    #[test]
    fn seen_on_batched_review_and_downgrade_clear_pending_and_notify() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let dir = tempfile::tempdir().unwrap();
            let push = Push::load(dir.path());
            let reg = json!({"device": "d", "handle": "h", "key": PK, "label": LABEL, "relay": "http://127.0.0.1:1"});
            assert!(push.request("push.register", &reg).await.is_ok());
            let changes = Arc::new(AtomicUsize::new(0));
            let n = changes.clone();
            push.on_hold_change(move || {
                n.fetch_add(1, Ordering::Relaxed);
            });
            let changed = || changes.swap(0, Ordering::Relaxed);

            // 1. Tier-2 `review` alert enters 5s workspace batch -> `is_pending_unsent` is true,
            //    `on_hold_change` fires once.
            let review = Alert {
                state: "done".into(),
                needs_user: Some(false),
                tier: Some(AlertTier::Review),
                workspace_id: Some(9),
                ..full()
            };
            push.attention(10, true, Some(review), false, None, None);
            assert!(push.is_pending_unsent(10));
            assert_eq!(changed(), 1, "entering review batch notifies persist");

            // `seen()` cancels the batched push: clears `is_pending_unsent`, notifies
            // `on_hold_change`, marks quiet, and logs the drop.
            push.seen(10);
            assert!(!push.is_pending_unsent(10), "seen must clear pending state");
            assert_eq!(changed(), 1, "cancelling batched push notifies persist");
            assert!(push.inner.lock().unwrap().panes[&10].quiet);
            assert!(push.inner.lock().unwrap().log.iter().any(|e| e.pane == 10 && e.decision == "dropped" && e.reason.as_deref() == Some("seen at the Mac")));

            // 2. Unheld push waiting for rewrite that downgrades to `passive` also clears
            //    `is_pending_unsent` and notifies `on_hold_change`.
            let (tx, rx) = tokio::sync::watch::channel(None);
            let downgrade = Alert {
                state: "done".into(),
                needs_user: Some(true),
                tier: Some(AlertTier::Action),
                drop_if_not_needed: Some("trivial turn"),
                ..full()
            };
            push.attention(11, true, Some(downgrade), false, Some(rx), None);
            assert!(push.is_pending_unsent(11));
            assert_eq!(changed(), 1, "entering rewrite wait notifies persist");
            tx.send(Some(crate::summary::Rewrite { text: "All done.".into(), needs_user: Some(false) })).unwrap();
            tokio::time::sleep(Duration::from_millis(80)).await;
            assert!(!push.is_pending_unsent(11), "downgraded drop must clear pending state");
            assert_eq!(changed(), 1, "downgraded drop notifies persist");
        });
    }

    #[test]
    fn push_payload_rk_and_qs_respect_hpke_padding_and_graceful_degradation() {
        // 1. Typical AskUserQuestion alert fits cleanly inside 1024B HPKE block with rk + qs + choices.
        let qs = vec![
            PushQuestion {
                q: "Which database should we use?".into(),
                h: Some("Database".into()),
                ms: false,
                o: vec![
                    PushQuestionOption { l: "PostgreSQL".into(), d: Some("Relational DB".into()) },
                    PushQuestionOption { l: "SQLite".into(), d: None },
                ],
            },
            PushQuestion {
                q: "Select features".into(),
                h: Some("Features".into()),
                ms: true,
                o: vec![
                    PushQuestionOption { l: "Auth".into(), d: Some("OAuth2".into()) },
                    PushQuestionOption { l: "Metrics".into(), d: None },
                ],
            },
        ];
        let a = Alert {
            state: "waiting".into(),
            message: None,
            tool: Some("AskUserQuestion".into()),
            tool_input: Some("Which database should we use?".into()),
            request: Some("abc123".into()),
            tier: Some(AlertTier::Action),
            req_kind: Some("q".into()),
            choices: vec!["PostgreSQL".into(), "SQLite".into()],
            questions: qs,
            duration: None,
            ..full()
        };
        let rec = plaintext(LABEL, 7, &a);
        assert_eq!(rec.len(), PAD_TO, "normal question push fits 1024B block");
        let ct = seal(PK, &rec, b"cid").unwrap();
        assert!(ct.len() <= 3000);
        let v: Value = serde_json::from_slice(&rec).unwrap();
        assert_eq!(v["rk"], "q");
        assert_eq!(v["choices"], json!(["PostgreSQL", "SQLite"]));
        assert_eq!(v["qs"].as_array().unwrap().len(), 2);
        assert!(v["qs"][0].get("ms").is_none(), "ms: false omitted to save bytes");
        assert_eq!(v["qs"][1]["ms"], true);
        assert_eq!(v["qs"][0]["h"], "Database");
        assert_eq!(v["qs"][0]["o"][0]["d"], "Relational DB");
        assert!(v["qs"][0]["o"][1].get("d").is_none());

        // 2. Plan mode emits rk = "p" and omits qs.
        let plan = Alert {
            state: "waiting".into(),
            message: None,
            tool: Some("ExitPlanMode".into()),
            tool_input: Some("Refactor auth".into()),
            request: Some("plan123".into()),
            req_kind: Some("p".into()),
            duration: None,
            ..full()
        };
        let pv: Value = serde_json::from_slice(&plaintext(LABEL, 7, &plan)).unwrap();
        assert_eq!(pv["rk"], "p");
        assert!(pv.get("qs").is_none());

        // 3. Large multi-question payload with long descriptions degrades by dropping `d` first
        //    while keeping all questions & labels intact within 2048B.
        let big_desc_qs: Vec<PushQuestion> = (0..4)
            .map(|i| PushQuestion {
                q: format!("Question {i}: pick an option"),
                h: Some(format!("Step {i}")),
                ms: i % 2 == 1,
                o: (0..4)
                    .map(|j| PushQuestionOption {
                        l: format!("Choice {i}-{j}"),
                        d: Some("x".repeat(140)),
                    })
                    .collect(),
            })
            .collect();
        let big_desc = Alert { questions: big_desc_qs, ..a.clone() };
        let rec_desc = plaintext(LABEL, 7, &big_desc);
        assert!(rec_desc.len() <= MAX_RECORD && rec_desc.len() % PAD_TO == 0, "{}", rec_desc.len());
        assert!(seal(PK, &rec_desc, b"cid").unwrap().len() <= 3000);
        let vd: Value = serde_json::from_slice(&rec_desc).unwrap();
        assert_eq!(vd["rk"], "q");
        assert_eq!(vd["qs"].as_array().unwrap().len(), 4, "all 4 questions kept after dropping descriptions");
        assert!(vd["qs"].as_array().unwrap().iter().all(|q| q["o"].as_array().unwrap().iter().all(|o| o.get("d").is_none())));

        // 4. Extreme 4-question escape-heavy payload omits `qs` cleanly before exceeding 2048B
        //    (never truncating individual question keys or sending a partial subset).
        let huge_qs: Vec<PushQuestion> = (0..4)
            .map(|i| PushQuestion {
                q: format!("Q{i}-{}", "\"".repeat(280)),
                h: Some("H".repeat(48)),
                ms: true,
                o: (0..6)
                    .map(|j| PushQuestionOption {
                        l: format!("L{j}-{}", "\"".repeat(90)),
                        d: Some("\"".repeat(140)),
                    })
                    .collect(),
            })
            .collect();
        let extreme = Alert { questions: huge_qs, ..a.clone() };
        let rec_ext = plaintext(LABEL, 7, &extreme);
        assert!(rec_ext.len() <= MAX_RECORD && rec_ext.len() % PAD_TO == 0, "{}", rec_ext.len());
        assert!(seal(PK, &rec_ext, b"cid").unwrap().len() <= 3000);
        let ve: Value = serde_json::from_slice(&rec_ext).unwrap();
        assert_eq!(ve["rk"], "q");
        assert!(ve.get("qs").is_none(), "oversized qs omitted cleanly rather than partial");
        assert_eq!(ve["choices"], json!(["PostgreSQL", "SQLite"]));

        // 5. Multi-byte UTF-8 question key (> 360 bytes even though <= 300 chars) or option label
        //    (> 140 bytes even though <= 120 chars) omits `qs` whole rather than truncating keys/labels.
        let wide_q = "日".repeat(150); // 150 chars (<= 300), 450 bytes (> 360)
        assert!(wide_q.chars().count() <= crate::agents::QUESTION_MAX && wide_q.len() > MAX_QS_Q);
        let wide_agent_qs = vec![crate::agents::AgentQuestion {
            question: wide_q.clone(),
            header: Some("DB".into()),
            multi_select: false,
            options: vec![crate::agents::QuestionOption { label: "Yes".into(), description: None }],
        }];
        assert!(PushQuestion::from_agent_questions(&wide_agent_qs).is_empty(), "oversized UTF-8 question key must omit qs whole");
        let wide_alert = Alert {
            questions: vec![PushQuestion {
                q: wide_q,
                h: None,
                ms: false,
                o: vec![PushQuestionOption { l: "Yes".into(), d: None }],
            }],
            ..a.clone()
        };
        let vw: Value = serde_json::from_slice(&plaintext(LABEL, 7, &wide_alert)).unwrap();
        assert_eq!(vw["rk"], "q");
        assert!(vw.get("qs").is_none(), "plaintext must omit qs when multi-byte UTF-8 q exceeds MAX_QS_Q");
        assert_eq!(vw["choices"], json!(["PostgreSQL", "SQLite"]));

        let wide_label = "é".repeat(80); // 80 chars (<= 120), 160 bytes (> 140)
        assert!(wide_label.chars().count() <= crate::agents::OPTION_LABEL_MAX && wide_label.len() > MAX_QS_L);
        let wide_label_qs = vec![crate::agents::AgentQuestion {
            question: "Pick?".into(),
            header: None,
            multi_select: false,
            options: vec![crate::agents::QuestionOption { label: wide_label, description: None }],
        }];
        assert!(PushQuestion::from_agent_questions(&wide_label_qs).is_empty(), "oversized UTF-8 option label must omit qs whole");

        // Multi-byte UTF-8 within byte cap stays verbatim (never truncated).
        let ok_wide = "é".repeat(100); // 200 bytes <= 360
        let ok_qs = vec![crate::agents::AgentQuestion {
            question: ok_wide.clone(),
            header: Some("é".repeat(40)), // 80 bytes > 64 -> display-only h is trimmed
            multi_select: false,
            options: vec![crate::agents::QuestionOption { label: "é".repeat(50), description: Some("é".repeat(100)) }],
        }];
        let built = PushQuestion::from_agent_questions(&ok_qs);
        assert_eq!(built.len(), 1);
        assert_eq!(built[0].q, ok_wide);
        assert_eq!(built[0].o[0].l, "é".repeat(50));
    }
}
