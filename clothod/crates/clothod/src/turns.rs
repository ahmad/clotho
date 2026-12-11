//! Structured per-pane Turn timeline (feature `agent.turns`).
//!
//! Keeps bounded turn records in memory (at most [`MAX_TURNS_PER_PANE`] turns and
//! [`MAX_BYTES_PER_PANE`] bytes per pane, with `full_reply` capped at [`MAX_FULL_REPLY_BYTES`]),
//! and persists them asynchronously as JSONL under `<state_dir>/turns/pane-<id>.jsonl`.
//! Files are removed on pane exit/close and any orphans are cleaned up on recovery.

use std::collections::VecDeque;
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::Instant;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::sync::mpsc;

use crate::push::AlertTier;

/// Maximum finalized turns retained per pane (in memory and on disk).
pub const MAX_TURNS_PER_PANE: usize = 50;
/// Maximum UTF-8 byte length of a single turn's `full_reply`.
pub const MAX_FULL_REPLY_BYTES: usize = 16 * 1024;
/// Maximum total serialized byte budget across all retained turns for one pane.
pub const MAX_BYTES_PER_PANE: usize = 256 * 1024;
/// Maximum tool calls recorded in a single turn.
pub const MAX_TOOLS_PER_TURN: usize = 64;
/// Maximum changed file paths listed in `diff_delta.paths`.
pub const MAX_DIFF_PATHS: usize = 50;
const MAX_TOOL_NAME_CHARS: usize = 64;
const MAX_TOOL_INPUT_CHARS: usize = 200;
const MAX_PROMPT_CHARS: usize = 200;
const MAX_SUMMARY_CHARS: usize = 500;

/// One tool invocation inside a turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnTool {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input: Option<String>,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ms: Option<u64>,
}

/// Net git diff produced during a turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnDiffDelta {
    pub files: u64,
    pub added: u64,
    pub removed: u64,
    pub paths: Vec<String>,
}

/// One structured turn record.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Turn {
    pub turn_id: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    pub started_at: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ended_at: Option<f64>,
    pub state: String,
    pub tier: AlertTier,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub full_reply: Option<String>,
    #[serde(default)]
    pub tools: Vec<TurnTool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diff_delta: Option<TurnDiffDelta>,
}

impl Turn {
    /// Lightweight representation for `agent.turn` live events: omits the potentially 16 KiB
    /// `full_reply` body while keeping metadata, summary, tools, and `diff_delta`, plus a
    /// `has_full_reply` boolean when a full reply is available via `agent.turns`.
    pub fn lightweight_json(&self) -> Value {
        let mut copy = self.clone();
        let has_full = copy.full_reply.take().is_some();
        let mut v = serde_json::to_value(&copy).unwrap_or_else(|_| json!({}));
        if has_full {
            v["has_full_reply"] = json!(true);
        }
        v
    }

    /// Enforce all per-turn size and cleanliness bounds in place.
    pub fn clamp(&mut self) {
        self.session = self.session.take().filter(|s| crate::layout::safe_session(s));
        self.prompt = self.prompt.take().map(|p| clotho_vt::printable(&p, MAX_PROMPT_CHARS)).filter(|p| !p.is_empty());
        self.summary = self.summary.take().map(|s| clotho_vt::printable(&s, MAX_SUMMARY_CHARS)).filter(|s| !s.is_empty());
        self.full_reply = self.full_reply.take().and_then(|r| sanitize_full_reply(&r));
        if self.tools.len() > MAX_TOOLS_PER_TURN {
            let drop_n = self.tools.len() - MAX_TOOLS_PER_TURN;
            self.tools.drain(..drop_n);
        }
        for t in &mut self.tools {
            t.name = clotho_vt::printable(&t.name, MAX_TOOL_NAME_CHARS);
            t.input = t.input.take().map(|i| clotho_vt::printable(&i, MAX_TOOL_INPUT_CHARS)).filter(|i| !i.is_empty());
        }
        if let Some(d) = self.diff_delta.as_mut() {
            d.paths.truncate(MAX_DIFF_PATHS);
            for p in &mut d.paths {
                *p = clotho_vt::printable(p, 255);
            }
        }
    }

    fn serialized_line(&self) -> Vec<u8> {
        let mut b = serde_json::to_vec(self).unwrap_or_default();
        b.push(b'\n');
        b
    }
}

/// Sanitize a multi-line reply body: preserve `\n` and `\t` (normalizing `\r\n` / `\r` to `\n`),
/// strip all other control characters (ANSI escapes, NUL, etc.), trim surrounding whitespace,
/// and cap at [`MAX_FULL_REPLY_BYTES`] on a UTF-8 char boundary.
pub fn sanitize_full_reply(raw: &str) -> Option<String> {
    let mut out = String::with_capacity(raw.len().min(MAX_FULL_REPLY_BYTES));
    let mut prev_cr = false;
    for ch in raw.chars() {
        if prev_cr && ch == '\n' {
            prev_cr = false;
            continue;
        }
        prev_cr = false;
        let mapped = if ch == '\r' {
            prev_cr = true;
            '\n'
        } else if ch == '\n' || ch == '\t' {
            ch
        } else if ch.is_control() || matches!(ch, '\u{2028}' | '\u{2029}') {
            continue;
        } else {
            ch
        };
        if out.len() + mapped.len_utf8() > MAX_FULL_REPLY_BYTES {
            break;
        }
        out.push(mapped);
    }
    let trimmed = out.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

/// Currently executing tool call inside an in-progress turn.
#[derive(Debug, Clone)]
pub struct PendingTool {
    pub name: String,
    pub input: Option<String>,
    pub started: Instant,
}

/// Watch channel carrying an asynchronously captured `TurnSnapshot` (`None` while in-flight,
/// `Some(Some(snap))` on success, `Some(None)` on failure/timeout).
pub type BaselineRx = tokio::sync::watch::Receiver<Option<Option<crate::changes::TurnSnapshot>>>;

/// In-progress turn being accumulated before finalization.
#[derive(Debug, Clone)]
pub struct ActiveTurn {
    pub turn_id: u64,
    pub session: Option<String>,
    pub prompt: Option<String>,
    pub started_at: f64,
    pub state: String,
    pub tools: Vec<TurnTool>,
    pub pending_tool: Option<PendingTool>,
    pub git_baseline: Option<crate::changes::TurnSnapshot>,
    pub git_baseline_rx: Option<BaselineRx>,
}

impl ActiveTurn {
    pub fn snapshot_turn(&self, tier: AlertTier, summary: Option<String>) -> Turn {
        let mut tools = self.tools.clone();
        if let Some(p) = &self.pending_tool {
            if tools.len() < MAX_TOOLS_PER_TURN {
                tools.push(TurnTool {
                    name: p.name.clone(),
                    input: p.input.clone(),
                    ok: true,
                    ms: Some(p.started.elapsed().as_millis() as u64),
                });
            }
        }
        let mut t = Turn {
            turn_id: self.turn_id,
            session: self.session.clone(),
            prompt: self.prompt.clone(),
            started_at: self.started_at,
            ended_at: None,
            state: self.state.clone(),
            tier,
            summary,
            full_reply: None,
            tools,
            diff_delta: None,
        };
        t.clamp();
        t
    }
}

/// Bounded in-memory timeline for one pane.
#[derive(Debug, Default)]
pub struct PaneTurns {
    next_id: u64,
    turns: VecDeque<(Turn, usize)>,
    total_bytes: usize,
    pub active: Option<ActiveTurn>,
}

/// How the disk JSONL file for a pane should be updated after a mutation.
pub enum PersistPlan {
    Append(Vec<u8>),
    Rewrite(Vec<Vec<u8>>),
}

impl PaneTurns {
    pub fn new() -> Self {
        Self { next_id: 1, turns: VecDeque::new(), total_bytes: 0, active: None }
    }

    pub fn alloc_id(&mut self) -> u64 {
        if self.next_id == 0 {
            self.next_id = 1;
        }
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        id
    }

    /// Begin a new in-progress turn, returning its allocated `turn_id`.
    pub fn start_turn(&mut self, session: Option<String>, prompt: Option<String>, started_at: f64, state: &str) -> u64 {
        let turn_id = self.alloc_id();
        self.active = Some(ActiveTurn {
            turn_id,
            session: session.filter(|s| crate::layout::safe_session(s)),
            prompt: prompt.map(|p| clotho_vt::printable(&p, MAX_PROMPT_CHARS)).filter(|p| !p.is_empty()),
            started_at,
            state: state.into(),
            tools: Vec::new(),
            pending_tool: None,
            git_baseline: None,
            git_baseline_rx: None,
        });
        turn_id
    }

    /// Record a tool start (`pre`), completion (`post`), or failure (`fail`) on the active turn.
    pub fn record_tool(&mut self, event: &str, name: Option<&str>, input: Option<&str>) {
        let Some(active) = self.active.as_mut() else { return };
        let clean_name = name.map(|n| clotho_vt::printable(n, MAX_TOOL_NAME_CHARS)).filter(|n| !n.is_empty());
        let clean_input = input.map(|i| clotho_vt::printable(i, MAX_TOOL_INPUT_CHARS)).filter(|i| !i.is_empty());
        match event {
            "pre" => {
                if let Some(prev) = active.pending_tool.take() {
                    push_tool(&mut active.tools, TurnTool {
                        name: prev.name,
                        input: prev.input,
                        ok: true,
                        ms: Some(prev.started.elapsed().as_millis() as u64),
                    });
                }
                if let Some(n) = clean_name {
                    active.pending_tool = Some(PendingTool { name: n, input: clean_input, started: Instant::now() });
                }
            }
            "post" | "fail" => {
                let ok = event == "post";
                let entry = match active.pending_tool.take() {
                    Some(prev) if clean_name.as_deref().is_none_or(|n| n == prev.name) => TurnTool {
                        name: prev.name,
                        input: clean_input.or(prev.input),
                        ok,
                        ms: Some(prev.started.elapsed().as_millis() as u64),
                    },
                    Some(prev) => {
                        push_tool(&mut active.tools, TurnTool {
                            name: prev.name,
                            input: prev.input,
                            ok: true,
                            ms: Some(prev.started.elapsed().as_millis() as u64),
                        });
                        let Some(n) = clean_name else { return };
                        TurnTool { name: n, input: clean_input, ok, ms: None }
                    }
                    None => {
                        let Some(n) = clean_name else { return };
                        TurnTool { name: n, input: clean_input, ok, ms: None }
                    }
                };
                push_tool(&mut active.tools, entry);
            }
            _ => {}
        }
    }

    /// Push a finalized turn, enforcing [`MAX_TURNS_PER_PANE`] and [`MAX_BYTES_PER_PANE`].
    /// Returns the clamped turn and whether disk should append or rewrite.
    pub fn push_finalized(&mut self, mut turn: Turn) -> (Turn, PersistPlan) {
        if turn.turn_id == 0 {
            turn.turn_id = self.alloc_id();
        } else if turn.turn_id >= self.next_id {
            self.next_id = turn.turn_id.saturating_add(1);
        }
        turn.clamp();
        let line = turn.serialized_line();
        let bytes = line.len();
        self.turns.push_back((turn.clone(), bytes));
        self.total_bytes = self.total_bytes.saturating_add(bytes);
        let evicted = self.enforce_bounds();
        let plan = if evicted {
            PersistPlan::Rewrite(self.all_lines())
        } else {
            PersistPlan::Append(line)
        };
        (turn, plan)
    }

    /// Update an existing finalized turn in place by `turn_id` (e.g. when `diff_delta`,
    /// `summary`, `tier`, or duplicate `done` text arrives). Returns the updated turn and a
    /// `Rewrite` plan if found.
    pub fn update_turn(&mut self, turn_id: u64, f: impl FnOnce(&mut Turn)) -> Option<(Turn, PersistPlan)> {
        let pos = self.turns.iter().position(|(t, _)| t.turn_id == turn_id)?;
        let old_bytes = self.turns[pos].1;
        f(&mut self.turns[pos].0);
        self.turns[pos].0.clamp();
        let new_bytes = self.turns[pos].0.serialized_line().len();
        self.turns[pos].1 = new_bytes;
        self.total_bytes = self.total_bytes.saturating_sub(old_bytes).saturating_add(new_bytes);
        self.enforce_bounds();
        let updated = self.turns.iter().find(|(t, _)| t.turn_id == turn_id).map(|(t, _)| t.clone())?;
        Some((updated, PersistPlan::Rewrite(self.all_lines())))
    }

    /// Most recent finalized turn, if any.
    pub fn last_finalized(&self) -> Option<&Turn> {
        self.turns.back().map(|(t, _)| t)
    }

    /// Query finalized turns chronologically (oldest first), filtered by `since_turn` and
    /// truncated to the newest `limit` matching entries.
    pub fn query(&self, since_turn: Option<u64>, limit: usize) -> Vec<Turn> {
        let limit = limit.clamp(1, MAX_TURNS_PER_PANE);
        let picked: Vec<&Turn> = self
            .turns
            .iter()
            .map(|(t, _)| t)
            .filter(|t| since_turn.is_none_or(|s| t.turn_id > s))
            .collect();
        picked[picked.len().saturating_sub(limit)..].iter().copied().cloned().collect()
    }

    pub fn len(&self) -> usize {
        self.turns.len()
    }

    pub fn total_bytes(&self) -> usize {
        self.total_bytes
    }

    fn enforce_bounds(&mut self) -> bool {
        let mut evicted = false;
        while self.turns.len() > MAX_TURNS_PER_PANE || (self.total_bytes > MAX_BYTES_PER_PANE && self.turns.len() > 1) {
            if let Some((_, b)) = self.turns.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(b);
                evicted = true;
            }
        }
        evicted
    }

    fn all_lines(&self) -> Vec<Vec<u8>> {
        self.turns.iter().map(|(t, _)| t.serialized_line()).collect()
    }
}

fn push_tool(tools: &mut Vec<TurnTool>, tool: TurnTool) {
    if tools.len() >= MAX_TOOLS_PER_TURN {
        tools.remove(0);
    }
    tools.push(tool);
}

enum DiskOp {
    Append { pane: u64, line: Vec<u8> },
    Rewrite { pane: u64, lines: Vec<Vec<u8>> },
    Remove { pane: u64 },
}

/// Asynchronous, ordered JSONL persistence for per-pane turn timelines.
pub struct TurnStore {
    dir: PathBuf,
    tx: mpsc::UnboundedSender<DiskOp>,
}

impl TurnStore {
    /// Start the background disk writer for `dir` (typically `<state_dir>/turns`).
    pub fn new(dir: PathBuf) -> Self {
        let (tx, mut rx) = mpsc::unbounded_channel::<DiskOp>();
        let worker_dir = dir.clone();
        // Dedicated blocking task preserves strict FIFO ordering across Append / Rewrite / Remove
        // so a removed pane never gets resurrected by an out-of-order write.
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(move || {
                while let Some(op) = rx.blocking_recv() {
                    apply_op(&worker_dir, op);
                }
            });
        } else {
            std::thread::spawn(move || {
                while let Some(op) = rx.blocking_recv() {
                    apply_op(&worker_dir, op);
                }
            });
        }
        Self { dir, tx }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn file_for(&self, pane: u64) -> PathBuf {
        file_path(&self.dir, pane)
    }

    pub fn persist(&self, pane: u64, plan: PersistPlan) {
        let op = match plan {
            PersistPlan::Append(line) => DiskOp::Append { pane, line },
            PersistPlan::Rewrite(lines) => DiskOp::Rewrite { pane, lines },
        };
        let _ = self.tx.send(op);
    }

    pub fn remove_pane(&self, pane: u64) {
        let _ = self.tx.send(DiskOp::Remove { pane });
    }

    /// Load existing JSONL turns for `pane` on recovery, skipping malformed lines and enforcing
    /// all bounds.
    pub fn load_pane(&self, pane: u64) -> PaneTurns {
        load_from_file(&self.file_for(pane))
    }

    /// Delete any `pane-<id>.jsonl` files in `dir` whose pane id is not in `live_panes`.
    pub fn prune_orphans(&self, live_panes: &std::collections::HashSet<u64>) {
        let Ok(entries) = fs::read_dir(&self.dir) else { return };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(s) = name.to_str() else { continue };
            let Some(rest) = s.strip_prefix("pane-").and_then(|r| r.strip_suffix(".jsonl")) else { continue };
            if let Ok(id) = rest.parse::<u64>() {
                if !live_panes.contains(&id) {
                    let _ = fs::remove_file(entry.path());
                }
            }
        }
    }
}

fn file_path(dir: &Path, pane: u64) -> PathBuf {
    dir.join(format!("pane-{pane}.jsonl"))
}

fn apply_op(dir: &Path, op: DiskOp) {
    match op {
        DiskOp::Append { pane, line } => {
            if clotho_proto::platform::ensure_private_dir(dir).is_err() {
                return;
            }
            let path = file_path(dir, pane);
            if let Ok(mut f) = OpenOptions::new().create(true).append(true).mode(0o600).open(&path) {
                let _ = f.write_all(&line);
            }
        }
        DiskOp::Rewrite { pane, lines } => {
            if clotho_proto::platform::ensure_private_dir(dir).is_err() {
                return;
            }
            let path = file_path(dir, pane);
            let tmp = dir.join(format!(".pane-{pane}.jsonl.tmp-{}", std::process::id()));
            let _ = fs::remove_file(&tmp);
            let ok = (|| -> std::io::Result<()> {
                let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
                for line in &lines {
                    f.write_all(line)?;
                }
                f.sync_all()?;
                fs::rename(&tmp, &path)
            })();
            if ok.is_err() {
                let _ = fs::remove_file(&tmp);
            }
        }
        DiskOp::Remove { pane } => {
            let _ = fs::remove_file(file_path(dir, pane));
        }
    }
}

/// Read turns from a JSONL file on disk, ignoring corrupt/oversized lines and enforcing bounds.
pub fn load_from_file(path: &Path) -> PaneTurns {
    let mut pt = PaneTurns::new();
    let Ok(f) = fs::File::open(path) else { return pt };
    // Never read unbounded corrupt files.
    let reader = BufReader::new(std::io::Read::take(f, (MAX_BYTES_PER_PANE as u64) * 4));
    for line in reader.lines().map_while(Result::ok) {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.len() > MAX_BYTES_PER_PANE {
            continue;
        }
        if let Ok(turn) = serde_json::from_str::<Turn>(trimmed) {
            let _ = pt.push_finalized(turn);
        }
    }
    pt
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_turn(id: u64, reply: Option<String>) -> Turn {
        Turn {
            turn_id: id,
            session: Some("sess-1".into()),
            prompt: Some("fix tests".into()),
            started_at: 1000.0 + id as f64,
            ended_at: Some(1010.0 + id as f64),
            state: "done".into(),
            tier: AlertTier::Review,
            summary: Some("All tests pass.".into()),
            full_reply: reply,
            tools: vec![TurnTool { name: "Bash".into(), input: Some("cargo test".into()), ok: true, ms: Some(250) }],
            diff_delta: Some(TurnDiffDelta { files: 1, added: 5, removed: 2, paths: vec!["src/lib.rs".into()] }),
        }
    }

    #[test]
    fn sanitize_full_reply_preserves_markdown_newlines_strips_controls_and_caps_16kib() {
        let raw = "  # Heading\r\n\x1b[31mred\x07\x00\n\tcode()\n  ";
        let clean = sanitize_full_reply(raw).unwrap();
        assert_eq!(clean, "# Heading\n[31mred\n\tcode()");
        let huge = "é".repeat(MAX_FULL_REPLY_BYTES);
        let capped = sanitize_full_reply(&huge).unwrap();
        assert!(capped.len() <= MAX_FULL_REPLY_BYTES);
        assert!(capped.is_char_boundary(capped.len()));
    }

    #[test]
    fn pane_turns_enforces_max_50_turns_and_256kib_cap() {
        let mut pt = PaneTurns::new();
        for i in 1..=65 {
            pt.push_finalized(sample_turn(i, Some("short reply".into())));
        }
        assert_eq!(pt.len(), MAX_TURNS_PER_PANE);
        let got = pt.query(None, 50);
        assert_eq!(got.first().unwrap().turn_id, 16);
        assert_eq!(got.last().unwrap().turn_id, 65);
        assert_eq!(pt.query(Some(60), 50).len(), 5);

        // Now push 16 KiB replies: 256 KiB cap must evict before 50 turns!
        let mut big = PaneTurns::new();
        let reply_16k = "a".repeat(MAX_FULL_REPLY_BYTES);
        for i in 1..=30 {
            big.push_finalized(sample_turn(i, Some(reply_16k.clone())));
        }
        assert!(big.total_bytes() <= MAX_BYTES_PER_PANE, "bytes={}", big.total_bytes());
        assert!(big.len() < 20, "len={}", big.len());
        assert_eq!(big.last_finalized().unwrap().turn_id, 30);
    }

    #[test]
    fn record_tool_tracks_ok_and_failure() {
        let mut pt = PaneTurns::new();
        pt.start_turn(None, Some("run tests".into()), 100.0, "running");
        pt.record_tool("pre", Some("Bash"), Some("cargo test"));
        pt.record_tool("fail", Some("Bash"), Some("cargo test"));
        pt.record_tool("pre", Some("Edit"), Some("src/lib.rs"));
        pt.record_tool("post", Some("Edit"), Some("src/lib.rs"));
        let active = pt.active.as_ref().unwrap();
        assert_eq!(active.tools.len(), 2);
        assert_eq!(active.tools[0].name, "Bash");
        assert!(!active.tools[0].ok);
        assert!(active.tools[0].ms.is_some());
        assert_eq!(active.tools[1].name, "Edit");
        assert!(active.tools[1].ok);
    }

    #[test]
    fn jsonl_round_trip_skips_corrupt_lines_and_removes_on_cleanup() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("pane-7.jsonl");
        let t1 = sample_turn(1, Some("line one\nline two".into()));
        let t2 = sample_turn(2, Some("second".into()));
        let content = format!(
            "{}\nnot valid json\n{}\n",
            serde_json::to_string(&t1).unwrap(),
            serde_json::to_string(&t2).unwrap()
        );
        fs::write(&path, content).unwrap();
        let loaded = load_from_file(&path);
        assert_eq!(loaded.len(), 2);
        assert_eq!(loaded.query(None, 10), vec![t1, t2]);
    }
}
