//! `clothod report` (called by agent hooks, or by hand with `--state`) and `clothod hooks`
//! (installs those hooks into the agents' configuration). docs/protocol.md, "Agents".

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{bail, Context, Result};
use clotho_proto::{platform, Frame};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::layout::safe_session;

/// Marks the hook entries `clothod hooks install` adds, so they can be found and removed.
const MARKER: &str = "# clotho-agent-status";
/// `$0` of the Codex notify wrapper; marks it as ours.
const CODEX_ARG0: &str = "clotho-notify";

/// The words `clothod report` takes as a state: the agent states, and `clear` (no agent).
const REPORT_STATES: [&str; 6] = ["starting", "running", "waiting", "done", "error", "clear"];

const REPORT_FLAGS: [&str; 11] = [
    "--state",
    "--agent",
    "--kind",
    "--message",
    "--tail",
    "--session",
    "--needs-user",
    "--claude-hook",
    "--gemini-hook",
    "--antigravity-hook",
    "--codex-notify",
];

const REPORT_USAGE: &str = "usage: clothod report --state <starting|running|waiting|done|error|clear> [--kind NAME] [--message TEXT] [--needs-user yes|no] [--tail TEXT]";

/// Why a by-hand `clothod report --state ...` failed: its exit status and what it prints.
#[derive(Debug, PartialEq)]
struct Failure {
    code: i32,
    message: String,
}

fn usage(what: impl std::fmt::Display) -> Failure {
    Failure { code: 2, message: format!("{what}\n{REPORT_USAGE}") }
}

fn failed(message: impl Into<String>) -> Failure {
    Failure { code: 1, message: message.into() }
}

/// A payload `clothod report` reads for an agent's own hook.
#[derive(Debug, PartialEq)]
enum HookInput {
    /// `--claude-hook`: Claude Code's hook JSON on stdin.
    Claude,
    /// `--gemini-hook`: Gemini CLI's hook JSON on stdin. Retired from `clothod hooks`, but
    /// entries installed earlier still call it until they are uninstalled.
    Gemini,
    /// `--antigravity-hook`: Antigravity's (`agy`) hook JSON on stdin.
    Antigravity,
    /// `--codex-notify <JSON>`: Codex's notify payload, the next argument.
    Codex(String),
}

/// `clothod report`'s arguments.
#[derive(Debug, Default, PartialEq)]
struct ReportArgs {
    state: Option<String>,
    kind: Option<String>,
    message: Option<String>,
    session: Option<String>,
    tail: Option<String>,
    needs_user: Option<bool>,
    hook: Option<HookInput>,
    /// The state was given as `--state`: the form people and scripts type, which says what went
    /// wrong. Every other form is a hook's, and silent.
    by_hand: bool,
}

/// Read `clothod report`'s arguments, in any order. A bare word is the state only if it is a
/// state word, so `report --kind mytool --state waiting` never reads `mytool` as the state.
/// What can't be read (an unknown state or flag, a flag without its value) is an error with
/// `--state` and skipped without it: installed hooks must keep working whatever a newer agent
/// passes them.
fn parse_report(args: &[String]) -> Result<ReportArgs, Failure> {
    let mut r = ReportArgs { by_hand: args.iter().any(|a| a == "--state"), ..Default::default() };
    let mut bad: Option<String> = None;
    let mut flagged: Option<String> = None;
    let mut it = args.iter().peekable();
    while let Some(a) = it.next() {
        // The next argument, unless it is one of our flags: `--kind --state waiting` is a kind
        // left out, not a kind called `--state`.
        let mut value = |bad: &mut Option<String>| {
            let v = it.next_if(|v| !REPORT_FLAGS.contains(&v.as_str())).cloned();
            if v.is_none() {
                bad.get_or_insert(format!("{a} needs a value"));
            }
            v
        };
        match a.as_str() {
            "--state" => flagged = value(&mut bad),
            "--agent" | "--kind" => r.kind = value(&mut bad),
            "--message" => r.message = value(&mut bad),
            "--tail" => r.tail = value(&mut bad),
            "--session" => r.session = value(&mut bad).filter(|s| safe_session(s)),
            "--needs-user" => match value(&mut bad).as_deref() {
                Some("yes") => r.needs_user = Some(true),
                Some("no") => r.needs_user = Some(false),
                Some(v) => {
                    bad.get_or_insert(format!("--needs-user takes yes or no, not `{v}`"));
                }
                None => {}
            },
            "--claude-hook" => r.hook = Some(HookInput::Claude),
            "--gemini-hook" => r.hook = Some(HookInput::Gemini),
            "--antigravity-hook" => r.hook = Some(HookInput::Antigravity),
            "--codex-notify" => r.hook = Some(HookInput::Codex(it.next().cloned().unwrap_or_else(|| "{}".into()))),
            s if !s.starts_with("--") && r.state.is_none() && REPORT_STATES.contains(&s) => r.state = Some(s.into()),
            s => {
                bad.get_or_insert(format!("unexpected argument `{s}`"));
            }
        }
    }
    if !r.by_hand {
        return Ok(r);
    }
    if let Some(b) = bad {
        return Err(usage(b));
    }
    match flagged {
        Some(s) if REPORT_STATES.contains(&s.as_str()) => r.state = Some(s),
        Some(s) => return Err(usage(format!("unknown state `{s}`"))),
        None => {}
    }
    Ok(r)
}

/// `clothod report ...`: tell the daemon what the agent in this pane is doing.
///
/// Hooks run it on every agent event (a bare state word, `--claude-hook`, `--gemini-hook`,
/// `--antigravity-hook`, `--codex-notify`), so in those forms it is quick, never prints, and always "succeeds":
/// outside clotho or with no daemon it just does nothing. `--state` is the form to type or
/// script: it prints what went wrong and exits 2 for a usage error, 1 when the report didn't
/// reach the pane's daemon or the daemon refused it.
pub fn report(args: &[String]) -> i32 {
    if args.first().map(String::as_str) == Some("--claude-permission") {
        let _ = try_permission();
        return 0;
    }
    // When the hook started, before its stdin is read: agent.report's `at`, which lets the daemon
    // tell a late Interrupt from one about the turn that is running now, and a stopped turn's
    // late hooks from new work.
    let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64());
    let by_hand = args.iter().any(|a| a == "--state");
    match try_report(args, std::env::var("CLOTHO_PANE").ok(), at, daemon_sockets) {
        Err(f) if by_hand => {
            eprintln!("clothod report: {}", f.message);
            f.code
        }
        _ => 0,
    }
}

/// The JSON a hook wrote to stdin.
fn stdin_json() -> Option<Value> {
    let mut input = String::new();
    std::io::stdin().take(1 << 20).read_to_string(&mut input).ok()?;
    serde_json::from_str(&input).ok()
}

/// How many times a report goes round the daemons while none of them takes it and one of them
/// doesn't know the pane yet, and how long it waits between two rounds.
const REPORT_ROUNDS: usize = 4;
const REPORT_ROUND_GAP: Duration = Duration::from_millis(25);

/// `pane` is `$CLOTHO_PANE`; `at` is when the hook started (unix seconds); `sockets` lists the
/// daemons to try (only called once there is something to send).
fn try_report(args: &[String], pane: Option<String>, at: f64, sockets: impl FnOnce() -> Vec<PathBuf>) -> Result<(), Failure> {
    let Some((params, by_hand)) = report_params(args, pane, at, stdin_json)? else { return Ok(()) };
    let sockets = sockets();
    // What the last daemon that answered said against the report.
    let mut refused: Option<String> = None;
    for round in 1..=REPORT_ROUNDS {
        // Whether a daemon said `not_found` this round.
        let mut unknown = false;
        for sock in &sockets {
            match send_report(sock, "agent.report", &params, Some(Duration::from_millis(500))) {
                Ok(Ok(_)) => return Ok(()),
                Ok(Err(e)) => {
                    let text = e["message"].as_str().unwrap_or("the daemon refused the report").to_string();
                    // Another daemon's pane (the id isn't its own, or this process isn't in it): try
                    // the next. Anything else is this daemon's answer.
                    let elsewhere = matches!(e["code"].as_str(), Some("wrong_pane" | "not_found"));
                    if by_hand && !elsewhere {
                        return Err(failed(text));
                    }
                    unknown |= e["code"] == "not_found";
                    refused = Some(text);
                }
                Err(_) => {}
            }
        }
        // A report can come before its pane exists in the daemon: the holder forks the pane's
        // command before serve registers the pane on `Spawned`, so a program that reports as it
        // starts is told `not_found`. While a daemon says that (and none took the report), go
        // round again shortly. Another daemon's `wrong_pane` does not end it: with two daemons
        // on a machine the other one can have a pane of the same small id, with other processes
        // in it, while the right daemon has not registered its own yet. A daemon that didn't
        // answer says nothing, and when `wrong_pane` is all that was said nothing is waited for.
        if !unknown || round == REPORT_ROUNDS {
            break;
        }
        std::thread::sleep(REPORT_ROUND_GAP);
    }
    Err(failed(refused.unwrap_or_else(|| "no clothod reachable".into())))
}

/// agent.report's params for these arguments, and whether the report was made by hand. None when
/// there is nothing to report. `at` is when the hook started (unix seconds), sent with an
/// Interrupt. `stdin` reads the hook's JSON, and only a hook form calls it.
fn report_params(args: &[String], pane: Option<String>, at: f64, stdin: impl FnOnce() -> Option<Value>) -> Result<Option<(Value, bool)>, Failure> {
    let ReportArgs { mut state, mut kind, mut message, mut session, tail, mut needs_user, hook, by_hand } = parse_report(args)?;
    let pane = match pane.as_deref().map(str::parse::<u64>) {
        Some(Ok(p)) => p,
        Some(Err(_)) => return Err(failed("CLOTHO_PANE is not a pane id")),
        None => return Err(failed("not in a Clotho pane (CLOTHO_PANE is not set)")),
    };
    // Turn context: what the user asked, the tool in use (agent.report's prompt/tool/tool_input).
    let mut extra: Vec<(&str, String)> = Vec::new();
    let mut choices: Vec<String> = Vec::new();
    let mut questions: Vec<AgentQuestion> = Vec::new();
    let mut question: Option<Value> = None;
    // agent.report's `interrupted`: a Claude turn the user (or something) stopped.
    let mut interrupted = false;
    // agent.report's `at`, on every Claude Code hook report: it tells the hooks of a turn an
    // Interrupt stopped (which can come after the Interrupt's report) from new work.
    let mut hook_at: Option<f64> = None;
    match hook {
        Some(HookInput::Claude) => {
            let Some(v) = stdin() else { return Ok(None) };
            let Some(s) = claude_hook_state(&v) else { return Ok(None) };
            state = Some(s.into());
            kind = Some("claude".into());
            message = v["message"].as_str().map(String::from);
            session = v["session_id"].as_str().filter(|s| safe_session(s)).map(String::from);
            let (m, e) = claude_hook_context(&v);
            hook_at = Some(at);
            if v["hook_event_name"] == "Interrupt" {
                // A stopped turn: only a stop the user didn't make (`source: system`) needs them,
                // and only that one says anything.
                interrupted = true;
                needs_user = Some(v["source"] == "system");
                message = m;
            } else if m.is_some() {
                message = m;
            }
            if v["hook_event_name"] == "PreToolUse" {
                if let Some(name) = v["tool_name"].as_str() {
                    choices = tool_choices(name, &v["tool_input"]);
                    questions = tool_questions(name, &v["tool_input"]);
                }
            }
            extra = e;
        }
        Some(HookInput::Gemini) => {
            let Some(v) = stdin() else { return Ok(None) };
            let Some((s, m, e)) = gemini_hook(&v) else { return Ok(None) };
            state = Some(s.into());
            kind = Some("gemini".into());
            message = m;
            extra = e;
        }
        Some(HookInput::Antigravity) => {
            let Some(v) = stdin() else { return Ok(None) };
            let Some(r) = antigravity_hook(&v) else { return Ok(None) };
            state = Some(r.state.into());
            kind = Some("antigravity".into());
            message = r.message;
            session = r.session;
            extra = r.extra;
            // Never `choices`: see [`antigravity_hook`].
            questions = r.questions;
            question = r.question;
        }
        Some(HookInput::Codex(payload)) => {
            let Ok(v) = serde_json::from_str::<Value>(&payload) else { return Ok(None) };
            if v["type"] != "agent-turn-complete" {
                return Ok(None);
            }
            state = Some("done".into());
            kind = Some("codex".into());
            // The thread is the session `codex resume <id>` takes (Codex 0.164's payload
            // carries it as "thread-id").
            session = v["thread-id"].as_str().filter(|s| safe_session(s)).map(String::from);
            let reply = v["last-assistant-message"].as_str();
            message = reply.map(|m| one_line(m, RESULT_MAX));
            extra.extend(reply.and_then(reply_tail).map(|t| ("tail", t)));
            extra.extend(reply.and_then(crate::turns::sanitize_full_reply).map(|r| ("full_reply", r)));
            // The user's messages in this turn, oldest first: the last one is what they asked.
            let asked = v["input-messages"].as_array().and_then(|m| m.last()).and_then(Value::as_str).map(user_prompt);
            extra.extend(asked.map(|q| ("prompt", q)));
        }
        None => {}
    }
    let Some(state) = state else { return Ok(None) };
    let mut params = json!({"pane": pane, "state": state, "pid": std::process::id()});
    // A `starting` in a hook's form is the agent's own word that a session began (Claude
    // Code's, Antigravity's and Gemini's `SessionStart`, Copilot's `sessionStart`): the one
    // `starting` nothing may ever follow, since no hook says "at the prompt, with nothing
    // asked". The daemon lets that one come to rest (agent.report's `session_start`). A
    // `--state starting`, a script's or a person's, is theirs to end, and is not marked.
    if state == "starting" && !by_hand {
        params["session_start"] = json!(true);
    }
    for (k, v) in [("kind", kind), ("message", message), ("session", session), ("tail", tail)] {
        if let Some(v) = v {
            params[k] = json!(v);
        }
    }
    if let Some(n) = needs_user {
        params["needs_user"] = json!(n);
    }
    if interrupted {
        params["interrupted"] = json!(true);
    }
    if let Some(at) = hook_at {
        params["at"] = json!(at);
    }
    for (k, v) in extra {
        params[k] = json!(v);
    }
    if !choices.is_empty() {
        params["choices"] = json!(choices);
    }
    if !questions.is_empty() {
        params["questions"] = json!(questions);
    }
    if let Some(q) = question {
        params["question"] = q;
    }
    Ok(Some((params, by_hand)))
}

/// `clothod report --claude-permission`, Claude Code's PermissionRequest hook: ask the pane's
/// daemon, which shows the request to the apps, and wait for a decision. Print Claude's
/// answer for allow or deny (including `updatedInput` with structured `answers` for
/// `AskUserQuestion`); print nothing (Claude's own dialog, on screen all along, decides)
/// when the request is retired, the user answered in the terminal, or there's no daemon.
fn try_permission() -> Result<()> {
    let Some(pane) = std::env::var("CLOTHO_PANE").ok().and_then(|p| p.parse::<u64>().ok()) else { return Ok(()) };
    // When the hook started (agent.permission's `at`): a request from a turn an Interrupt
    // already ended is told by it, and left to Claude's own dialog.
    let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64());
    let mut input = String::new();
    std::io::stdin().take(1 << 20).read_to_string(&mut input)?;
    let v: Value = serde_json::from_str(&input)?;
    let Some(tool) = v["tool_name"].as_str() else { return Ok(()) };
    if should_skip_permission(&v, tool) {
        return Ok(());
    }
    let req_kind = req_kind_for_tool(tool);
    let original_questions = (tool == "AskUserQuestion")
        .then(|| v.get("tool_input").and_then(|ti| ti.get("questions")).filter(|q| q.is_array()).cloned())
        .flatten();
    let mut params = json!({
        "pane": pane,
        "pid": std::process::id(),
        "kind": "claude",
        "tool": tool.chars().take(64).collect::<String>(),
        "req_kind": req_kind,
        "key": tool_key(tool, &v["tool_input"]),
        "at": at,
    });
    if let Some(i) = tool_input(tool, &v["tool_input"]) {
        params["tool_input"] = json!(i);
    }
    let choices = tool_choices(tool, &v["tool_input"]);
    if !choices.is_empty() {
        params["choices"] = json!(choices);
    }
    let questions = tool_questions(tool, &v["tool_input"]);
    if !questions.is_empty() {
        params["questions"] = json!(questions);
    }
    if let Some(s) = v["session_id"].as_str().filter(|s| safe_session(s)) {
        params["session"] = json!(s);
    }
    for sock in daemon_sockets() {
        // No time limit: the answer comes when someone decides. Claude ends the hook at its
        // timeout, and the daemon notices the connection go.
        let Ok(Ok(r)) = send_report(&sock, "agent.permission", &params, None) else { continue };
        if let Some(out) = permission_hook_output(tool, original_questions.as_ref(), &r) {
            println!("{out}");
        }
        return Ok(());
    }
    Ok(())
}

/// Format Claude Code's `PermissionRequest` hook output JSON from the daemon's `agent.permission`
/// reply. When `behavior == "allow"` for `AskUserQuestion` with non-empty `answers`, emits
/// `updatedInput: { questions, answers }` preserving the original `questions` array intact.
fn permission_hook_output(tool: &str, original_questions: Option<&Value>, r: &Value) -> Option<Value> {
    let behavior = r["decision"].as_str().filter(|d| matches!(*d, "allow" | "deny"))?;
    let mut decision = json!({"behavior": behavior});
    if let Some(m) = r["message"].as_str().filter(|_| behavior == "deny") {
        decision["message"] = json!(m);
    }
    if behavior == "allow" && tool == "AskUserQuestion" {
        if let Some(ans) = r.get("answers").and_then(Value::as_object).filter(|a| !a.is_empty()) {
            let mut mapped = Map::with_capacity(ans.len());
            let orig_pairs: Vec<(String, String)> = original_questions
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|q| q.get("question").and_then(Value::as_str))
                        .map(|raw| (clotho_vt::printable(&one_line(raw, QUESTION_MAX), QUESTION_MAX), raw.to_string()))
                        .collect()
                })
                .unwrap_or_default();
            for (k, v) in ans {
                let target_key = orig_pairs
                    .iter()
                    .find(|(sanitized, _)| sanitized == k)
                    .map(|(_, raw)| raw.clone())
                    .unwrap_or_else(|| k.clone());
                mapped.insert(target_key, v.clone());
            }
            let qs = original_questions.cloned().unwrap_or_else(|| json!([]));
            decision["updatedInput"] = json!({"questions": qs, "answers": Value::Object(mapped)});
        }
    }
    Some(json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": decision}}))
}

/// Whether a Claude Code `PermissionRequest` hook should exit immediately with no output rather
/// than blocking for an in-app decision.
///
/// - In-process subagents carry a non-empty `agent_id` (same `claude` PID as the parent, so
///   `nested_agent()`'s OS process check cannot see them). Background subagents have no terminal
///   approval dialog (`noApprovalSurface`), and deferring avoids blocking them for up to an hour
///   behind a phantom AskBar (real foreground subagent prompts still alert via `Notification`).
/// - Under `bypassPermissions` or `dontAsk`, Claude is not prompting the user to approve regular
///   tool calls (`req_kind == "permission"`); interactive tools like `AskUserQuestion` and
///   `ExitPlanMode` still show their prompt and are kept.
fn should_skip_permission(v: &Value, tool: &str) -> bool {
    if v.get("agent_id").and_then(Value::as_str).is_some_and(|id| !id.is_empty()) {
        return true;
    }
    let mode = v.get("permission_mode").and_then(Value::as_str);
    if matches!(mode, Some("bypassPermissions" | "dontAsk")) && req_kind_for_tool(tool) == "permission" {
        return true;
    }
    false
}

/// Identifies one tool call: its name and input. PermissionRequest and PostToolUse carry the
/// same two, so the call the user answered in the terminal retires its request.
/// For `AskUserQuestion`, Claude Code adds `answers` onto `tool_input` in `PostToolUse` once the
/// user answers in the terminal; hashing only `questions` keeps both hooks on the same key.
fn tool_key(name: &str, input: &Value) -> String {
    use sha2::Digest;
    let canonical = if name == "AskUserQuestion" {
        input.get("questions").unwrap_or(input)
    } else {
        input
    };
    let h = sha2::Sha256::digest(format!("{name}\n{canonical}").as_bytes());
    h.iter().take(8).map(|b| format!("{b:02x}")).collect()
}

/// The pane's daemon: named by the pane's environment (newer holders), else the default socket,
/// else any registered daemon. Each checks `pid` is really in its pane and refuses otherwise, so
/// a pane id that exists in two daemons can't be reported to the wrong one.
fn daemon_sockets() -> Vec<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(s) = std::env::var_os("CLOTHOD_SOCKET").filter(|s| !s.is_empty()) {
        candidates.push(s.into());
    }
    candidates.push(platform::runtime_dir().join("clothod.sock"));
    if let Ok(entries) = std::fs::read_dir(platform::registry_dir()) {
        let mut registered: Vec<(u32, PathBuf)> = entries
            .flatten()
            .filter_map(|e| Some((e.file_name().to_str()?.parse().ok()?, PathBuf::from(std::fs::read_to_string(e.path()).ok()?.trim()))))
            .filter(|(pid, _)| platform::process_alive(*pid))
            .collect();
        registered.sort();
        candidates.extend(registered.into_iter().map(|(_, s)| s));
    }
    let mut seen = Vec::new();
    candidates.retain(|s| {
        let new = !seen.contains(s);
        seen.push(s.clone());
        new
    });
    candidates
}

/// Claude Code's text for its idle reminder, for builds that don't send `notification_type`.
const CLAUDE_IDLE_MESSAGE: &str = "Claude is waiting for your input";

/// The state a Claude Code hook event reports, or None for events that say nothing new about
/// whether the agent needs the user (they leave its state, and attention, as they are).
fn claude_hook_state(v: &Value) -> Option<&'static str> {
    Some(match v["hook_event_name"].as_str().unwrap_or("") {
        // Compaction (auto or /compact) is the same session carrying on, not a new one: it
        // must not clear a raised attention for the next reminder to raise it again.
        "SessionStart" if v["source"] == "compact" => return None,
        "SessionStart" => "starting",
        "UserPromptSubmit" | "PreToolUse" | "PostToolUse" | "PostToolUseFailure" => "running",
        // Only a prompt the user must answer waits: permission and elicitation dialogs (and
        // types newer than this build, to be safe). `idle_prompt` repeats, a minute later, a turn
        // end the user was already told about; `auth_success` needs nothing.
        "Notification" => match v["notification_type"].as_str() {
            Some("idle_prompt" | "auth_success") => return None,
            None if v["message"] == CLAUDE_IDLE_MESSAGE => return None,
            _ => "waiting",
        },
        // A turn the user (or a hook, a permission check, a service) stopped: it is over. Whether
        // it needs the user is the report's `needs_user` (see `report_params`).
        "Stop" | "Interrupt" => "done",
        // The turn ended on an API error (rate limit, auth, billing, the server).
        "StopFailure" => "error",
        "SessionEnd" => "clear",
        _ => return None,
    })
}

/// Longest result (an agent's last reply), prompt line and tool input sent, in chars.
const RESULT_MAX: usize = 300;
const PROMPT_MAX: usize = 120;
const TOOL_INPUT_MAX: usize = 160;
/// Longest end of a reply sent (agent.report's `tail`), in chars: where a long reply asks its
/// question or says what's left, which the first RESULT_MAX chars miss.
const TAIL_MAX: usize = 600;
/// Most choices extracted from `AskUserQuestion`, and longest choice label (chars).
pub const MAX_CHOICES: usize = 6;
pub const CHOICE_MAX: usize = 80;
/// Structured `AskUserQuestion` bounds (feature `agent.questions`).
pub const MAX_QUESTIONS: usize = 4;
pub const QUESTION_MAX: usize = 300;
pub const QUESTION_HEADER_MAX: usize = 48;
pub const MAX_QUESTION_OPTIONS: usize = 6;
pub const OPTION_LABEL_MAX: usize = 120;
pub const OPTION_DESC_MAX: usize = 200;

/// One structured option on an `AskUserQuestion` prompt (`agent.questions`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuestionOption {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// One structured question in an `AskUserQuestion` prompt (`agent.questions`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentQuestion {
    pub question: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub header: Option<String>,
    #[serde(default)]
    pub multi_select: bool,
    pub options: Vec<QuestionOption>,
}

/// Classify a permission request's tool into `"question"`, `"plan"`, or `"permission"`.
pub fn req_kind_for_tool(tool: &str) -> &'static str {
    match tool {
        "AskUserQuestion" => "question",
        "ExitPlanMode" | "EnterPlanMode" => "plan",
        _ => "permission",
    }
}

/// Parse an explicit `req_kind` field, falling back to [`req_kind_for_tool`].
pub fn parse_req_kind(v: &Value, tool: &str) -> &'static str {
    match v.get("req_kind").and_then(Value::as_str) {
        Some("question") => "question",
        Some("plan") => "plan",
        Some("permission") => "permission",
        _ => req_kind_for_tool(tool),
    }
}

/// A raw question's options: its `options` array, else its `choices` array.
fn raw_options(q: &Value) -> &[Value] {
    q.get("options").and_then(Value::as_array).or_else(|| q.get("choices").and_then(Value::as_array)).map(Vec::as_slice).unwrap_or_default()
}

/// A raw option's label (the option itself when it is a string, else its `label`, `title` or
/// `value`), one line and printable. None when nothing of it is left: the option is unusable.
fn option_label(opt: &Value) -> Option<String> {
    let raw = opt
        .as_str()
        .or_else(|| opt.get("label").and_then(Value::as_str))
        .or_else(|| opt.get("title").and_then(Value::as_str))
        .or_else(|| opt.get("value").and_then(Value::as_str))?;
    Some(clotho_vt::printable(&one_line(raw, OPTION_LABEL_MAX), OPTION_LABEL_MAX)).filter(|l| !l.is_empty())
}

/// Whether a raw question takes several options: its `multiSelect`, `multi_select` or
/// `is_multi_select`.
fn raw_multi(q: &Value) -> bool {
    q.get("multiSelect").or_else(|| q.get("multi_select")).or_else(|| q.get("is_multi_select")).and_then(Value::as_bool).unwrap_or(false)
}

fn parse_question_item(q: &Value) -> Option<AgentQuestion> {
    let raw_q = q.get("question").and_then(Value::as_str)?;
    let question = clotho_vt::printable(&one_line(raw_q, QUESTION_MAX), QUESTION_MAX);
    if question.is_empty() {
        return None;
    }
    let header = q
        .get("header")
        .and_then(Value::as_str)
        .map(|h| clotho_vt::printable(&one_line(h, QUESTION_HEADER_MAX), QUESTION_HEADER_MAX))
        .filter(|h| !h.is_empty());
    let multi_select = raw_multi(q);
    let options = raw_options(q)
        .iter()
        .filter_map(|opt| {
            let label = option_label(opt)?;
            let description = opt
                .get("description")
                .and_then(Value::as_str)
                .map(|d| clotho_vt::printable(&one_line(d, OPTION_DESC_MAX), OPTION_DESC_MAX))
                .filter(|d| !d.is_empty());
            Some(QuestionOption { label, description })
        })
        .take(MAX_QUESTION_OPTIONS)
        .collect();
    Some(AgentQuestion { question, header, multi_select, options })
}

/// Sanitize a `questions` array from `agent.permission` / `agent.report` RPC params.
pub fn parse_questions(v: &Value) -> Vec<AgentQuestion> {
    v.get("questions")
        .and_then(Value::as_array)
        .map(|arr| arr.iter().filter_map(parse_question_item).take(MAX_QUESTIONS).collect())
        .unwrap_or_default()
}

/// Structured questions extracted from `AskUserQuestion`'s `tool_input`, sanitized and bounded.
pub fn tool_questions(name: &str, input: &Value) -> Vec<AgentQuestion> {
    if name != "AskUserQuestion" {
        return Vec::new();
    }
    let parsed = parse_questions(input);
    if !parsed.is_empty() {
        return parsed;
    }
    parse_question_item(input).into_iter().collect()
}

/// `text` on one line: whitespace runs (newlines too) become one space; at most `max` chars.
fn one_line(text: &str, max: usize) -> String {
    let mut out = String::new();
    for w in text.split_whitespace() {
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(w);
        if out.chars().count() >= max {
            break;
        }
    }
    out.chars().take(max).collect()
}

/// The end of a reply longer than RESULT_MAX: its last TAIL_MAX chars, on one line. None for a
/// shorter reply, whose message is already the whole of it.
fn reply_tail(text: &str) -> Option<String> {
    let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let chars = line.chars().count();
    if chars <= RESULT_MAX {
        return None;
    }
    let start = line.char_indices().nth(chars.saturating_sub(TAIL_MAX)).map_or(0, |(i, _)| i);
    Some(line[start..].to_string())
}

/// The first line of a prompt the user typed, or "" for one the agent's app injected (another
/// agent's message, a finished background task): "" tells the daemon the turn has no prompt,
/// rather than show the wrapper's text.
fn user_prompt(prompt: &str) -> String {
    let t = prompt.trim_start();
    let injected = t.starts_with('<') || ["<cross-session-message", "<task-notification", "<teammate-message"].iter().any(|w| prompt.contains(w));
    if injected {
        return String::new();
    }
    one_line(t.lines().find(|l| !l.trim().is_empty()).unwrap_or(""), PROMPT_MAX)
}

fn count_text_lines(s: &str) -> usize {
    if s.is_empty() { 0 } else { s.lines().count() }
}

/// Choice labels from structured question tools (`AskUserQuestion`), bounded and one-line.
pub fn tool_choices(name: &str, input: &Value) -> Vec<String> {
    if name != "AskUserQuestion" {
        return Vec::new();
    }
    let options = input
        .get("questions")
        .and_then(Value::as_array)
        .and_then(|q| q.first())
        .and_then(|q| q.get("options"))
        .and_then(Value::as_array)
        .or_else(|| input.get("options").and_then(Value::as_array))
        .or_else(|| input.get("choices").and_then(Value::as_array));
    let Some(options) = options else { return Vec::new() };
    options
        .iter()
        .filter_map(|opt| {
            opt.as_str()
                .or_else(|| opt.get("label").and_then(Value::as_str))
                .or_else(|| opt.get("title").and_then(Value::as_str))
                .or_else(|| opt.get("value").and_then(Value::as_str))
        })
        .map(|s| clotho_vt::printable(&one_line(s, CHOICE_MAX), CHOICE_MAX))
        .filter(|s| !s.is_empty())
        .take(MAX_CHOICES)
        .collect()
}

/// A tool call's key input: the command, the file (with diff/line summary for Edit/Write/MultiEdit),
/// the question (`AskUserQuestion`), plan summary (`ExitPlanMode`), the pattern, the URL... else
/// its first text.
pub fn tool_input(name: &str, input: &Value) -> Option<String> {
    match name {
        "AskUserQuestion" => {
            let q = input
                .get("questions")
                .and_then(Value::as_array)
                .and_then(|qs| qs.first())
                .and_then(|q| q.get("question"))
                .and_then(Value::as_str)
                .or_else(|| input.get("question").and_then(Value::as_str))
                .or_else(|| input.as_object()?.values().find_map(Value::as_str))?;
            let line = one_line(q, TOOL_INPUT_MAX);
            return (!line.is_empty()).then_some(line);
        }
        "ExitPlanMode" => {
            if let Some(plan) = input.get("plan").and_then(Value::as_str).map(str::trim).filter(|p| !p.is_empty()) {
                let first = plan.lines().map(str::trim).find(|l| !l.is_empty()).unwrap_or(plan);
                let clean = first.trim_start_matches('#').trim_start();
                let line = one_line(if clean.is_empty() { plan } else { clean }, TOOL_INPUT_MAX);
                if !line.is_empty() {
                    return Some(line);
                }
            }
            if let Some(prompts) = input.get("allowedPrompts").and_then(Value::as_array) {
                let joined: Vec<&str> = prompts.iter().filter_map(|p| p.get("prompt").and_then(Value::as_str)).filter(|s| !s.trim().is_empty()).collect();
                if !joined.is_empty() {
                    return Some(one_line(&joined.join("; "), TOOL_INPUT_MAX));
                }
            }
            if let Some(text) = input.as_object().and_then(|o| o.values().find_map(Value::as_str)) {
                let line = one_line(text, TOOL_INPUT_MAX);
                if !line.is_empty() {
                    return Some(line);
                }
            }
            return Some("Review and approve plan".into());
        }
        "Edit" => {
            if let Some(path) = input.get("file_path").and_then(Value::as_str) {
                if let (Some(old), Some(new)) = (input.get("old_string").and_then(Value::as_str), input.get("new_string").and_then(Value::as_str)) {
                    let (old_n, new_n) = (count_text_lines(old), count_text_lines(new));
                    return Some(one_line(&format!("{path} (+{new_n} -{old_n})"), TOOL_INPUT_MAX));
                }
                return Some(one_line(path, TOOL_INPUT_MAX));
            }
        }
        "Write" => {
            if let Some(path) = input.get("file_path").and_then(Value::as_str) {
                if let Some(content) = input.get("content").and_then(Value::as_str) {
                    let n = count_text_lines(content);
                    let unit = if n == 1 { "line" } else { "lines" };
                    return Some(one_line(&format!("{path} ({n} {unit})"), TOOL_INPUT_MAX));
                }
                return Some(one_line(path, TOOL_INPUT_MAX));
            }
        }
        "MultiEdit" => {
            if let Some(path) = input.get("file_path").and_then(Value::as_str) {
                if let Some(edits) = input.get("edits").and_then(Value::as_array).filter(|e| !e.is_empty()) {
                    let n = edits.len();
                    let unit = if n == 1 { "edit" } else { "edits" };
                    return Some(one_line(&format!("{path} ({n} {unit})"), TOOL_INPUT_MAX));
                }
                return Some(one_line(path, TOOL_INPUT_MAX));
            }
        }
        _ => {}
    }
    let key = match name {
        "Bash" | "run_shell_command" => "command",
        "Read" | "Write" | "Edit" | "MultiEdit" | "NotebookEdit" => "file_path",
        "Glob" | "Grep" => "pattern",
        "WebFetch" => "url",
        "WebSearch" => "query",
        "Task" | "Agent" => "description",
        _ => "",
    };
    let text = input.get(key).and_then(Value::as_str).or_else(|| input.as_object()?.values().find_map(Value::as_str))?;
    Some(one_line(text, TOOL_INPUT_MAX))
}

/// The turn context in a Claude Code hook's payload: a message that replaces the hook's own
/// (the reply a turn ended with), and agent.report's prompt / tool / tool_input.
fn claude_hook_context(v: &Value) -> (Option<String>, Vec<(&'static str, String)>) {
    match v["hook_event_name"].as_str().unwrap_or("") {
        "UserPromptSubmit" => (None, vec![("prompt", v["prompt"].as_str().map(user_prompt).unwrap_or_default()), ("retire", "all".into())]),
        // The call ran: the user allowed it (here or in the terminal), so its request is done.
        "PostToolUse" => {
            let mut e = Vec::new();
            if let Some(name) = v["tool_name"].as_str() {
                e.push(("retire", tool_key(name, &v["tool_input"])));
                e.push(("tool", name.chars().take(64).collect()));
                e.extend(tool_input(name, &v["tool_input"]).map(|i| ("tool_input", i)));
            }
            e.push(("tool_event", "post".into()));
            (None, e)
        }
        "PostToolUseFailure" => {
            let mut e = Vec::new();
            if let Some(name) = v["tool_name"].as_str() {
                e.push(("retire", tool_key(name, &v["tool_input"])));
                e.push(("tool", name.chars().take(64).collect()));
                e.extend(tool_input(name, &v["tool_input"]).map(|i| ("tool_input", i)));
            }
            let err_text = v["error"]
                .as_str()
                .or_else(|| v["message"].as_str())
                .or_else(|| v["tool_response"].as_str())
                .map(|m| one_line(m, RESULT_MAX))
                .filter(|m| !m.is_empty());
            e.extend(err_text.map(|m| ("tool_error", m)));
            e.push(("tool_event", "fail".into()));
            (None, e)
        }
        "PreToolUse" => {
            let Some(name) = v["tool_name"].as_str() else { return (None, vec![]) };
            let mut e = vec![("tool", name.chars().take(64).collect())];
            e.extend(tool_input(name, &v["tool_input"]).map(|i| ("tool_input", i)));
            e.push(("tool_event", "pre".into()));
            (None, e)
        }
        // Only a permission prompt is about the tool in use: any other wait (a question)
        // clears it, so the phone never offers to allow a tool the question isn't about.
        "Notification" if !is_permission(v) => (None, vec![("tool", String::new())]),
        "Stop" => {
            let reply = v["last_assistant_message"].as_str();
            let mut e = vec![("retire", "all".into())];
            e.extend(reply.and_then(reply_tail).map(|t| ("tail", t)));
            e.extend(reply.and_then(crate::turns::sanitize_full_reply).map(|r| ("full_reply", r)));
            (reply.map(|m| one_line(m, RESULT_MAX)).filter(|m| !m.is_empty()), e)
        }
        // Claude Code 2.1.335+: the turn was stopped. The user's own stop (`user`), another
        // session's (`session`) or one this build doesn't know says nothing; a stop by a hook, a
        // plugin, a permission check or a service (`system`) says what stopped it.
        "Interrupt" => {
            let message = (v["source"] == "system").then(|| {
                let why = match v["reason"].as_str() {
                    None | Some("stop") => "",
                    Some("permission_denied") => " (permission denied)",
                    Some("rewind") => " (rewind)",
                    Some(_) => " (other)",
                };
                one_line(&format!("Claude Code stopped this turn{why}"), RESULT_MAX)
            });
            (message, vec![("retire", "all".into())])
        }
        // The turn ended on an API error: what Claude last said, else the error's details, else
        // its type. The daemon cuts a message to length but doesn't clean it, so it's done here.
        "StopFailure" => {
            let clean = |t: &str| Some(clotho_vt::printable(&one_line(t, RESULT_MAX), RESULT_MAX)).filter(|t| !t.is_empty());
            let text = |k: &str| v[k].as_str().and_then(clean);
            let m = text("last_assistant_message")
                .or_else(|| text("error_details"))
                .or_else(|| text("error").and_then(|e| clean(&format!("API error: {e}"))))
                .unwrap_or_else(|| "API error".into());
            (Some(m), vec![("retire", "all".into())])
        }
        _ => (None, vec![]),
    }
}

/// A Notification asking permission for a tool: `permission_prompt`, or (older Claude Code,
/// no type) a message that says so.
fn is_permission(v: &Value) -> bool {
    match v["notification_type"].as_str() {
        Some(t) => t == "permission_prompt",
        None => v["message"].as_str().is_some_and(|m| m.contains("permission")),
    }
}

/// What a Gemini CLI hook event reports: the state, a message, and agent.report's prompt / tool
/// / tool_input / tail. None for events that say nothing about the agent's state. The payload
/// is Gemini CLI's hook input (its docs/hooks/reference.md): `hook_event_name` with `prompt`
/// (BeforeAgent), `tool_name` and `tool_input` (BeforeTool, AfterTool), `prompt_response`
/// (AfterAgent) or `message` (Notification, whose one type is a tool's permission prompt).
#[allow(clippy::type_complexity)]
fn gemini_hook(v: &Value) -> Option<(&'static str, Option<String>, Vec<(&'static str, String)>)> {
    Some(match v["hook_event_name"].as_str().unwrap_or("") {
        "SessionStart" => ("starting", None, vec![]),
        "BeforeAgent" => ("running", None, vec![("prompt", v["prompt"].as_str().map(user_prompt).unwrap_or_default())]),
        "BeforeTool" => {
            let mut e = Vec::new();
            if let Some(name) = v["tool_name"].as_str() {
                e.push(("tool", name.chars().take(64).collect()));
                e.extend(tool_input(name, &v["tool_input"]).map(|i| ("tool_input", i)));
                e.push(("tool_event", "pre".into()));
            }
            ("running", None, e)
        }
        // The tool ran: a wait for its permission is over.
        "AfterTool" => {
            let mut e = Vec::new();
            if let Some(name) = v["tool_name"].as_str() {
                e.push(("tool", name.chars().take(64).collect()));
                e.extend(tool_input(name, &v["tool_input"]).map(|i| ("tool_input", i)));
            }
            e.push(("tool_event", "post".into()));
            ("running", None, e)
        }
        "AfterAgent" => {
            let reply = v["prompt_response"].as_str();
            let mut e: Vec<(&'static str, String)> = reply.and_then(reply_tail).map(|t| ("tail", t)).into_iter().collect();
            e.extend(reply.and_then(crate::turns::sanitize_full_reply).map(|r| ("full_reply", r)));
            ("done", reply.map(|m| one_line(m, RESULT_MAX)).filter(|m| !m.is_empty()), e)
        }
        "Notification" => ("waiting", v["message"].as_str().map(|m| one_line(m, RESULT_MAX)).filter(|m| !m.is_empty()), vec![]),
        "SessionEnd" => ("clear", None, vec![]),
        _ => return None,
    })
}

/// What an Antigravity hook event reports.
#[derive(Debug, PartialEq)]
struct AntigravityReport {
    state: &'static str,
    message: Option<String>,
    /// The conversation `agy --conversation=<id>` resumes.
    session: Option<String>,
    /// agent.report's prompt / tool / tool_input / tool_event / tool_error / tail / full_reply.
    extra: Vec<(&'static str, String)>,
    /// What an `ask_question` call is asking (PreToolUse only), cut to agent.report's caps.
    questions: Vec<AgentQuestion>,
    /// agent.report's `question`: the call's id and what its picker holds, uncut. Only with
    /// `questions`, and only when the id is one clothod will keep.
    question: Option<Value>,
}

/// What an Antigravity (`agy`) hook event reports, or None for events that say nothing about
/// the agent's state. The payload is Antigravity's hook input (its bundled docs, hooks.md):
/// camelCase, with `hookEventName`, `conversationId`, `lastUserInput` and `transcriptPath` on
/// every event, `invocationNum` (PreInvocation), `toolCall` and `error` (PreToolUse,
/// PostToolUse), `terminationReason`, `error` and `fullyIdle` (Stop).
///
/// Antigravity's hooks have no permission event, and PreToolUse fires for every tool whether or
/// not it will ask, so no permission request is ever sent. The one tool that always waits for
/// the user is `ask_question`: its PreToolUse comes before the picker is drawn and carries what
/// it asks, which goes out as `questions`, with `question` (the call's id, how many questions,
/// and how many options the first has, both uncut) when the id is usable. Every other event
/// sends neither, which clears them in the daemon, except another tool's events while the
/// question is open: the daemon keeps them through those.
///
/// `choices` is never sent: the apps answer a choice by typing its label and Enter, and in
/// Antigravity's picker Enter takes the highlighted option, whichever label was typed.
fn antigravity_hook(v: &Value) -> Option<AntigravityReport> {
    let conversation = v["conversationId"].as_str();
    let root = v["rootConversationId"].as_str();
    // A subagent's events carry the conversation that started it: its Stop must not end the
    // root's turn, so none of its events report. (agy 1.5.27 sends `rootConversationId` equal
    // to `conversationId` on the root's events; it is not in the bundled docs, and no
    // subagent's payload was captured: that half is unverified.)
    if root.is_some_and(|r| conversation != Some(r)) {
        return None;
    }
    let session = root.or(conversation).filter(|s| safe_session(s)).map(String::from);
    let tool = || {
        let mut e = Vec::new();
        if let Some(name) = v["toolCall"]["name"].as_str() {
            e.push(("tool", name.chars().take(64).collect()));
            e.extend(antigravity_tool_input(name, &v["toolCall"]["args"]).map(|i| ("tool_input", i)));
        }
        e
    };
    let (mut questions, mut question) = (Vec::new(), None);
    let (state, message, extra): (&'static str, Option<String>, Vec<(&'static str, String)>) = match v["hookEventName"].as_str().unwrap_or("") {
        "SessionStart" => ("starting", None, vec![]),
        // Before every model call, not once per prompt: only call 0 starts the turn. (agy
        // 1.5.27 sends the 0; protojson may leave a zero out, so absent is 0 too.)
        "PreInvocation" => match v["invocationNum"].as_u64().unwrap_or(0) {
            0 => ("running", None, vec![("prompt", v["lastUserInput"].as_str().map(user_prompt).unwrap_or_default())]),
            _ => ("running", None, vec![]),
        },
        "PreToolUse" => {
            let mut e = tool();
            e.push(("tool_event", "pre".into()));
            if v["toolCall"]["name"] == ANTIGRAVITY_ASK {
                (questions, question) = antigravity_question(&v["toolCall"]);
            }
            ("running", None, e)
        }
        "PostToolUse" => {
            let mut e = tool();
            match v["error"].as_str().map(|m| one_line(m, RESULT_MAX)).filter(|m| !m.is_empty()) {
                Some(err) => {
                    e.push(("tool_error", err));
                    e.push(("tool_event", "fail".into()));
                }
                None => e.push(("tool_event", "post".into())),
            }
            ("running", None, e)
        }
        "Stop" => match v["terminationReason"].as_str().unwrap_or("") {
            "ERROR" => ("error", v["error"].as_str().map(|m| one_line(m, RESULT_MAX)).filter(|m| !m.is_empty()), vec![]),
            // Background tasks are still going, so the agent isn't done. From the bundled docs
            // only: no `fullyIdle: false` payload was captured.
            _ if v["fullyIdle"].as_bool() == Some(false) => ("running", None, vec![]),
            "USER_CANCELED" => ("done", None, vec![]),
            // The payload has no reply: it is the last thing the transcript records.
            _ => {
                let reply = v["transcriptPath"].as_str().and_then(|p| antigravity_last_reply(Path::new(p)));
                let reply = reply.as_deref();
                let mut e: Vec<(&'static str, String)> = reply.and_then(reply_tail).map(|t| ("tail", t)).into_iter().collect();
                e.extend(reply.and_then(crate::turns::sanitize_full_reply).map(|r| ("full_reply", r)));
                ("done", reply.map(|m| one_line(m, RESULT_MAX)).filter(|m| !m.is_empty()), e)
            }
        },
        _ => return None,
    };
    Some(AntigravityReport { state, message, session, extra, questions, question })
}

/// Antigravity's tool that asks the user: its arguments are `questions`, each with `question`,
/// `options` and `is_multi_select`.
pub(crate) const ANTIGRAVITY_ASK: &str = "ask_question";

/// Most questions of an `ask_question` call that agent.report's `question.steps` describes.
const ANTIGRAVITY_STEPS_MAX: usize = 16;

/// An `ask_question` call's questions (cut to [`MAX_QUESTIONS`] and [`MAX_QUESTION_OPTIONS`]) and
/// agent.report's `question` for it: `{"id", "count", "options", "steps"}`, where `count` is how
/// many questions the call has and `options` how many the first one has, both uncut, since they
/// say which keys the picker takes. `steps` has one `{"options", "multi"}` per question, in the
/// call's order: how many options that question has (uncut too) and whether it takes several.
/// A call of more than [`ANTIGRAVITY_STEPS_MAX`] questions has no `steps`: only its first
/// question is described, as before `steps` existed. No `question` (the questions are for
/// viewing only) when the id is missing or not 1-64 of `[A-Za-z0-9_-]`, or when any question
/// of the call, or any option of any of its questions, is unusable. That is counted over the
/// whole raw arrays, past the caps too: an unusable entry is dropped from what is listed, and
/// every one after it would then sit one line above its place in the picker.
fn antigravity_question(call: &Value) -> (Vec<AgentQuestion>, Option<Value>) {
    let questions = parse_questions(&call["args"]);
    let raw = call["args"]["questions"].as_array().map(Vec::as_slice).unwrap_or_default();
    let count = raw.len();
    let options = raw.first().map(raw_options).unwrap_or_default().len();
    let id = call["id"].as_str().filter(|i| (1..=64).contains(&i.len()) && i.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-'));
    let whole = raw.iter().all(|q| parse_question_item(q).is_some() && raw_options(q).iter().all(|o| option_label(o).is_some()));
    let question = id.filter(|_| whole && !questions.is_empty()).map(|id| {
        let mut question = json!({"id": id, "count": count, "options": options});
        if count <= ANTIGRAVITY_STEPS_MAX {
            question["steps"] = raw.iter().map(|q| json!({"options": raw_options(q).len(), "multi": raw_multi(q)})).collect();
        }
        question
    });
    (questions, question)
}

/// An Antigravity tool call's key input: the command line for `run_command`, the first question
/// for `ask_question`, else whatever [`tool_input`] makes of a tool it doesn't know (the first
/// text among its arguments).
fn antigravity_tool_input(name: &str, args: &Value) -> Option<String> {
    if name == ANTIGRAVITY_ASK {
        return args["questions"][0]["question"].as_str().map(|t| one_line(t, TOOL_INPUT_MAX)).filter(|t| !t.is_empty());
    }
    let key = match name {
        "run_command" => "CommandLine",
        _ => "",
    };
    let own = args.get(key).and_then(Value::as_str).map(|t| one_line(t, TOOL_INPUT_MAX));
    own.or_else(|| tool_input(name, args)).filter(|t| !t.is_empty())
}

/// Most of an Antigravity transcript read for the turn's reply: its end.
const ANTIGRAVITY_TRANSCRIPT_MAX: u64 = 1 << 20;

/// The reply the turn that just stopped ended with, from Antigravity's transcript (JSON lines,
/// one per step): the `content` of the last `PLANNER_RESPONSE`. The search goes back from the
/// end and stops at the line that records the user's input (`USER_INPUT`), so an earlier
/// turn's reply is never taken for this one's. Anything unexpected (no such file, not a
/// regular file, a line that isn't JSON, a last response that only called tools) is no reply.
fn antigravity_last_reply(path: &Path) -> Option<String> {
    use std::io::{Seek, SeekFrom};
    if !std::fs::metadata(path).ok()?.is_file() {
        return None;
    }
    let mut f = std::fs::File::open(path).ok()?;
    let start = f.metadata().ok()?.len().saturating_sub(ANTIGRAVITY_TRANSCRIPT_MAX);
    f.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = Vec::new();
    f.take(ANTIGRAVITY_TRANSCRIPT_MAX).read_to_end(&mut buf).ok()?;
    let mut text = &buf[..];
    if start > 0 {
        // The read began inside a line: drop what's left of it.
        text = &text[text.iter().position(|b| *b == b'\n')? + 1..];
    }
    for line in text.rsplit(|b| *b == b'\n') {
        if line.iter().all(u8::is_ascii_whitespace) {
            continue;
        }
        let step: Value = serde_json::from_slice(line).ok()?;
        match step["type"].as_str() {
            Some("PLANNER_RESPONSE") => return step["content"].as_str().filter(|c| !c.trim().is_empty()).map(String::from),
            Some("USER_INPUT") => return None,
            _ => {}
        }
    }
    None
}

/// One attempt: Ok(Ok(result)) if this daemon took the request, Ok(Err(error)) if it refused it
/// (another daemon's pane, typically): the reply's `error`, with its `code` and `message`.
fn send_report(socket: &Path, method: &str, params: &Value, timeout: Option<Duration>) -> Result<std::result::Result<Value, Value>> {
    let mut s = UnixStream::connect(socket)?;
    s.set_read_timeout(timeout)?;
    s.set_write_timeout(Some(Duration::from_millis(500)))?;
    let hello = json!({"id": 1, "method": "hello", "params": {"protocol": clotho_proto::PROTOCOL, "client": "clothod-report"}});
    let mut out = Frame::Json(hello).encode();
    out.extend(Frame::Json(json!({"id": 2, "method": method, "params": params})).encode());
    s.write_all(&out)?;
    // Wait for the reply: it says whether this was the right daemon, and keeps quick
    // successive hooks in order.
    loop {
        let mut len = [0u8; 4];
        s.read_exact(&mut len)?;
        let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
        s.read_exact(&mut body)?;
        if body.first() == Some(&clotho_proto::frame::T_JSON) {
            let v: Value = serde_json::from_slice(&body[1..])?;
            if v["id"] == 2 {
                return Ok(v.get("result").cloned().ok_or_else(|| v.get("error").cloned().unwrap_or(Value::Null)));
            }
        }
    }
}

// ---- sessions of agents without hooks --------------------------------------------------------

/// Where Claude Code keeps its per-process records (`<pid>.json`): `$CLAUDE_CONFIG_DIR/sessions`,
/// or `~/.claude/sessions`.
fn claude_sessions_dir() -> Option<PathBuf> {
    let base = std::env::var_os("CLAUDE_CONFIG_DIR").filter(|d| !d.is_empty()).map(PathBuf::from).or_else(|| home().ok().map(|h| h.join(".claude")))?;
    Some(base.join("sessions"))
}

/// The session of the running Claude Code with this pid, from the record Claude Code keeps for
/// it (`<pid>.json`: `pid`, `sessionId`, `cwd`), for an agent found by detection, which no hook
/// told its session. Read only. The record must name this pid and the process's own cwd (a
/// stale record of a dead process whose pid was reused never matches), and the id must be one
/// clothod would type; anything else (no record, another format) is `None`.
pub fn claude_session_of(pid: u32) -> Option<String> {
    claude_session_in(&claude_sessions_dir()?, pid, &platform::process_cwd(pid)?)
}

fn claude_session_in(dir: &Path, pid: u32, cwd: &Path) -> Option<String> {
    let mut text = String::new();
    std::fs::File::open(dir.join(format!("{pid}.json"))).ok()?.take(64 * 1024).read_to_string(&mut text).ok()?;
    let v: Value = serde_json::from_str(&text).ok()?;
    let named = v.get("pid").and_then(|p| p.as_u64().or_else(|| p.as_str()?.parse().ok()));
    if named != Some(pid as u64) {
        return None;
    }
    let canon = |p: &Path| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf());
    if canon(Path::new(v.get("cwd")?.as_str()?)) != canon(cwd) {
        return None;
    }
    v.get("sessionId")?.as_str().filter(|s| safe_session(s)).map(String::from)
}

// ---- hooks ---------------------------------------------------------------------------------

fn home() -> Result<PathBuf> {
    std::env::var_os("HOME").filter(|h| !h.is_empty()).map(PathBuf::from).context("HOME is not set")
}

/// The command every hook runs: the newest installed clothod (`<base>/current`), only inside a
/// clotho pane, never failing. `$CLOTHOD_REPORT` overrides the binary (tests, dev builds).
fn report_command(args: &str) -> String {
    report_command_for(&platform::install_base().join("current").join("clothod"), args)
}

fn report_command_for(bin: &Path, args: &str) -> String {
    format!(
        r#"c=${{CLOTHOD_REPORT:-}}; [ -n "$c" ] || c={}; [ -n "$CLOTHO_PANE" ] && [ -x "$c" ] && "$c" report {args}; true {MARKER}"#,
        sh_quote(&bin.to_string_lossy())
    )
}

/// One shell word in single quotes: the install path is spliced into hook commands, and a home
/// directory may contain `"`, `$` or backquotes.
fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn claude_settings_in(base: &Path) -> PathBuf {
    base.join(".claude").join("settings.json")
}

fn gemini_settings_in(base: &Path) -> PathBuf {
    base.join(".gemini").join("settings.json")
}

/// Antigravity's user-level hooks file: an object of named hooks, of which ours is `clotho`.
fn antigravity_hooks_in(base: &Path) -> PathBuf {
    base.join(".gemini").join("config").join("hooks.json")
}

fn codex_config_in(base: &Path) -> PathBuf {
    base.join(".codex").join("config.toml")
}

fn copilot_hooks_file_in(base: &Path, honor_copilot_home: bool) -> PathBuf {
    let dir = if honor_copilot_home {
        match std::env::var_os("COPILOT_HOME").filter(|d| !d.is_empty()) {
            Some(d) => PathBuf::from(d),
            None => base.join(".copilot"),
        }
    } else {
        base.join(".copilot")
    };
    dir.join("hooks").join("clotho.json")
}

fn claude_settings() -> Result<PathBuf> {
    Ok(claude_settings_in(&home()?))
}

/// Gemini CLI's user settings, whose `hooks` object has Claude Code's shape (its
/// docs/hooks/index.md). Only `hooks uninstall gemini` still goes there.
fn gemini_settings() -> Result<PathBuf> {
    Ok(gemini_settings_in(&home()?))
}

fn antigravity_hooks() -> Result<PathBuf> {
    Ok(antigravity_hooks_in(&home()?))
}

/// Our own file among Copilot CLI's user-level hook files: it loads every `*.json` in
/// `$COPILOT_HOME/hooks/`, by default `~/.copilot/hooks/` (GitHub's hooks reference).
fn copilot_hooks_file() -> Result<PathBuf> {
    Ok(copilot_hooks_file_in(&home()?, true))
}

fn codex_config() -> Result<PathBuf> {
    Ok(codex_config_in(&home()?))
}

/// Claude Code events and their matcher (tool events need one). `Interrupt` goes in only for a
/// Claude Code that knows it (see [`CLAUDE_INTERRUPT_MIN`]).
const CLAUDE_EVENTS: [(&str, Option<&str>); 11] = [
    ("SessionStart", None),
    ("UserPromptSubmit", None),
    ("PreToolUse", Some("*")),
    ("PostToolUse", Some("*")),
    ("PostToolUseFailure", Some("*")),
    ("PermissionRequest", Some("*")),
    ("Notification", None),
    ("Stop", None),
    ("StopFailure", None),
    ("Interrupt", None),
    ("SessionEnd", None),
];

/// The first Claude Code with the `Interrupt` hook event: "Requires Claude Code v2.1.335 or
/// later" (https://code.claude.com/docs/en/hooks.md). An older one doesn't just ignore an event
/// it doesn't know: it skips the entry and shows a Settings Warning dialog on every interactive
/// start (https://code.claude.com/docs/en/settings.md, "Fix a broken settings file"; from
/// 2.1.101 on, per its CHANGELOG, only the unknown entry is dropped and the other hooks still
/// run). So `Interrupt` is written only for a Claude Code known to be this new. `StopFailure`
/// needs no such check: it came in 2.1.78 (CHANGELOG).
const CLAUDE_INTERRUPT_MIN: (u32, u32, u32) = (2, 1, 335);

/// A Claude Code version, `X.Y.Z`, from the start of `s`: `claude --version` prints
/// `2.1.347 (Claude Code)`, and its installer names each version's binary `2.1.347`.
fn parse_claude_version(s: &str) -> Option<(u32, u32, u32)> {
    let token = s.split_whitespace().next()?;
    let mut parts = token.split('.').map(|p| if !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()) { p.parse::<u32>().ok() } else { None });
    let v = (parts.next()??, parts.next()??, parts.next()??);
    parts.next().is_none().then_some(v)
}

/// This machine's Claude Code version, or None when it can't be found. `$CLOTHOD_CLAUDE_VERSION`
/// overrides finding it (tests): a value that isn't `X.Y.Z` means unknown.
#[cfg(not(test))]
fn claude_code_version() -> Option<(u32, u32, u32)> {
    claude_code_version_with(std::env::var_os("CLOTHOD_CLAUDE_VERSION"), find_claude_version)
}

#[cfg(test)]
thread_local! {
    /// The Claude Code version unit tests run with, on their own thread (`with_claude_version`).
    static TEST_CLAUDE_VERSION: std::cell::Cell<Option<Option<(u32, u32, u32)>>> = const { std::cell::Cell::new(None) };
}

/// In unit tests the version is only ever the one the test gave (`with_claude_version`): never
/// the host's own `claude` under the real HOME (which finding it may run), and never through a
/// process-wide variable that tests running at once would race on. A test that reaches here
/// without giving one fails.
#[cfg(test)]
fn claude_code_version() -> Option<(u32, u32, u32)> {
    TEST_CLAUDE_VERSION.with(std::cell::Cell::get).expect("a unit test reached Claude Code's version detection: run it in `with_claude_version`")
}

/// Runs `f` with Claude Code `v` as this machine's (on this thread), as `claude_code_version`
/// says it in unit tests.
#[cfg(test)]
fn with_claude_version<R>(v: Option<(u32, u32, u32)>, f: impl FnOnce() -> R) -> R {
    struct Restore(Option<Option<(u32, u32, u32)>>);
    impl Drop for Restore {
        fn drop(&mut self) {
            TEST_CLAUDE_VERSION.with(|c| c.set(self.0));
        }
    }
    let _restore = Restore(TEST_CLAUDE_VERSION.with(|c| c.replace(Some(v))));
    f()
}

/// [`claude_code_version`] with the variable's value given: `find` runs only without one.
#[cfg_attr(test, allow(dead_code))]
fn claude_code_version_with(env: Option<std::ffi::OsString>, find: impl FnOnce() -> Option<(u32, u32, u32)>) -> Option<(u32, u32, u32)> {
    match env {
        Some(v) => parse_claude_version(&v.to_string_lossy()),
        None => find(),
    }
}

/// How long `claude --version` may take.
const CLAUDE_VERSION_TIMEOUT: Duration = Duration::from_secs(2);

/// The installed Claude Code's version. The daemon (launchd's bare PATH), the CLI over SSH and
/// the app's own clothod have different PATHs, so the usual install places come first and the
/// PATH after them: the first `claude` found is the one asked. Its symlink's target names the
/// version (the native installer's `versions/X.Y.Z`); otherwise it is run, for at most
/// CLAUDE_VERSION_TIMEOUT. Unit tests never call it (see the tests' `claude_code_version`); the
/// e2e tests run it in homes of their own with a bare PATH.
#[cfg_attr(test, allow(dead_code))]
fn find_claude_version() -> Option<(u32, u32, u32)> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(home) = home() {
        candidates.push(home.join(".local/bin/claude"));
        candidates.push(home.join(".claude/local/claude"));
    }
    candidates.push("/opt/homebrew/bin/claude".into());
    candidates.push("/usr/local/bin/claude".into());
    if let Some(path) = std::env::var_os("PATH") {
        candidates.extend(std::env::split_paths(&path).filter(|d| d.is_absolute()).map(|d| d.join("claude")));
    }
    let bin = candidates.into_iter().find(|p| p.is_file())?;
    if let Some(v) = std::fs::read_link(&bin).ok().and_then(|t| t.file_name().and_then(|n| n.to_str()).and_then(parse_claude_version)) {
        return Some(v);
    }
    // An npm install's `claude` is a `#!/usr/bin/env node` script, and the daemon's bare PATH
    // has no node: the program's own directory (Homebrew's or npm's bin, where node is too) and
    // Homebrew's go after the PATH for this run.
    let mut path: Vec<PathBuf> = std::env::var_os("PATH").map(|p| std::env::split_paths(&p).collect()).unwrap_or_default();
    for dir in [bin.parent().map(Path::to_path_buf), Some("/opt/homebrew/bin".into()), Some("/usr/local/bin".into())].into_iter().flatten() {
        if !path.contains(&dir) {
            path.push(dir);
        }
    }
    let mut child = std::process::Command::new(&bin)
        .arg("--version")
        .env("PATH", std::env::join_paths(path).ok()?)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .ok()?;
    // The first line is the version. It is read on a thread, so a child that leaves something
    // holding its stdout open (a background process it started) can't hold us.
    let stdout = child.stdout.take()?;
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut out = String::new();
        let _ = std::io::BufRead::read_line(&mut std::io::BufReader::new(stdout.take(4096)), &mut out);
        let _ = tx.send(out);
    });
    let deadline = std::time::Instant::now() + CLAUDE_VERSION_TIMEOUT;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if std::time::Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
    let out = rx.recv_timeout(deadline.saturating_duration_since(std::time::Instant::now()).max(Duration::from_millis(100))).ok()?;
    parse_claude_version(&out)
}

/// Why `Interrupt` was left out of the hooks for Claude Code `v`, or kept without a version
/// (`had`: ours already had it); None when it is in because `v` knows it.
fn claude_interrupt_note(v: Option<(u32, u32, u32)>, had: bool) -> Option<String> {
    match v {
        Some(v) if v >= CLAUDE_INTERRUPT_MIN => None,
        Some((a, b, c)) => {
            let (x, y, z) = CLAUDE_INTERRUPT_MIN;
            Some(format!("Interrupt left out: Claude Code {a}.{b}.{c} is older than {x}.{y}.{z}; run this again after updating it"))
        }
        None if had => Some("Interrupt kept as it was: Claude Code's version was not found".into()),
        None => Some("Interrupt left out: Claude Code's version was not found".into()),
    }
}

/// How long Claude lets the PermissionRequest hook wait for an answer from a phone or the app.
/// Its own dialog shows all the while, so a long wait costs nothing: at the end Claude stops
/// the hook and the dialog stays.
const PERMISSION_TIMEOUT_S: u64 = 3600;

/// What `hooks install claude` leaves in `settings` (Claude Code's, as they are now) for this
/// machine's Claude Code, and the note on `Interrupt` (see [`claude_install_for`]). Print,
/// install, status and the `hooks.*` RPC all take it from here.
fn claude_install(settings: &Value) -> (Value, Option<String>) {
    claude_install_for(settings, claude_code_version())
}

/// The hooks for Claude Code `v` over `settings`, and why `Interrupt` isn't among them or was
/// kept. A known version decides: `Interrupt` is in from CLAUDE_INTERRUPT_MIN on. An unknown
/// one (None) decides nothing: ours keeps `Interrupt` exactly when it has it now, so whichever
/// process can't find the version (the daemon's PATH has no node for an npm `claude`) neither
/// takes it out nor reads the install as outdated.
fn claude_install_for(settings: &Value, v: Option<(u32, u32, u32)>) -> (Value, Option<String>) {
    let had = claude_ours(settings).contains_key("Interrupt");
    let with = match v {
        Some(v) => v >= CLAUDE_INTERRUPT_MIN,
        None => had,
    };
    (claude_snippet_with(with), claude_interrupt_note(v, had))
}

#[cfg(test)]
/// The hooks for Claude Code `v`: every event but `Interrupt` for one older than
/// CLAUDE_INTERRUPT_MIN, or of unknown version, with nothing installed yet.
fn claude_snippet_for(v: Option<(u32, u32, u32)>) -> Value {
    claude_snippet_with(v.is_some_and(|v| v >= CLAUDE_INTERRUPT_MIN))
}

/// Our hooks, with `Interrupt` or without.
fn claude_snippet_with(interrupt: bool) -> Value {
    let mut hooks = Map::new();
    for (event, matcher) in CLAUDE_EVENTS {
        if event == "Interrupt" && !interrupt {
            continue;
        }
        let mut group = Map::new();
        if let Some(m) = matcher {
            group.insert("matcher".into(), json!(m));
        }
        let hook = if event == "PermissionRequest" {
            json!({"type": "command", "command": report_command("--claude-permission"), "timeout": PERMISSION_TIMEOUT_S})
        } else {
            json!({"type": "command", "command": report_command("--claude-hook")})
        };
        group.insert("hooks".into(), json!([hook]));
        hooks.insert(event.into(), json!([Value::Object(group)]));
    }
    json!({"hooks": hooks})
}

/// Our name among the hooks in Antigravity's hooks file: the top-level key we own.
const ANTIGRAVITY_HOOK_NAME: &str = "clotho";

/// How long Antigravity lets one of our hooks run, in seconds. Its hooks block the agent's
/// loop, and its default is 30.
const ANTIGRAVITY_TIMEOUT_S: u64 = 5;

/// What `clotho` holds in Antigravity's hooks file. Tool events take groups with a matcher;
/// the others take the handlers directly. The command prints nothing: these hooks fail open
/// on empty output (seen on agy 1.5.27, and in its bundled docs).
fn antigravity_snippet() -> Value {
    let handler = json!({"type": "command", "command": report_command("--antigravity-hook"), "timeout": ANTIGRAVITY_TIMEOUT_S});
    let mut hook = Map::new();
    for (event, grouped) in [("SessionStart", false), ("PreInvocation", false), ("PreToolUse", true), ("PostToolUse", true), ("Stop", false)] {
        let handlers = if grouped { json!([{"matcher": "*", "hooks": [handler]}]) } else { json!([handler]) };
        hook.insert(event.into(), handlers);
    }
    Value::Object(hook)
}

/// Copilot CLI events, the state each reports, and a matcher (on a notification's type: only
/// the two that wait for the user). The state is an argument, so nothing is read from stdin.
/// `errorOccurred` is left out: nothing says the error ended the turn.
const COPILOT_EVENTS: [(&str, &str, Option<&str>); 7] = [
    ("sessionStart", "starting", None),
    ("userPromptSubmitted", "running", None),
    ("preToolUse", "running", None),
    ("postToolUse", "running", None),
    ("notification", "waiting", Some("permission_prompt|elicitation_dialog")),
    ("agentStop", "done", None),
    ("sessionEnd", "clear", None),
];

/// How long Copilot lets one of our hooks run, in seconds (a report takes milliseconds).
const COPILOT_TIMEOUT_S: u64 = 5;

/// The whole of our Copilot hooks file. Every command ends in `true`: Copilot denies a tool
/// call whose `preToolUse` hook fails.
fn copilot_snippet() -> Value {
    let mut hooks = Map::new();
    for (event, state, matcher) in COPILOT_EVENTS {
        let mut hook = json!({"type": "command", "bash": report_command(&format!("{state} --agent copilot")), "timeoutSec": COPILOT_TIMEOUT_S});
        if let Some(m) = matcher {
            hook["matcher"] = json!(m);
        }
        hooks.insert(event.into(), json!([hook]));
    }
    json!({"version": 1, "hooks": hooks})
}

fn codex_script() -> String {
    // Codex appends its JSON payload as the last argument. Any earlier arguments are the
    // user's own notify program, which runs after us with the payload.
    let bin = platform::install_base().join("current").join("clothod");
    format!(
        r#"for a; do j=$a; done; c=${{CLOTHOD_REPORT:-}}; [ -n "$c" ] || c={}; [ -n "$CLOTHO_PANE" ] && [ -x "$c" ] && "$c" report --codex-notify "$j"; [ $# -gt 1 ] && exec "$@"; exit 0"#,
        sh_quote(&bin.to_string_lossy())
    )
}

fn is_ours(hook: &Value) -> bool {
    hook["command"].as_str().is_some_and(|c| c.contains(MARKER))
}

fn backup(path: &Path) -> Result<Option<PathBuf>> {
    if !path.exists() {
        return Ok(None);
    }
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
    let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_secs();
    let name = path.file_name().unwrap().to_string_lossy();
    let mut bak = path.with_file_name(format!("{name}.clotho-backup-{t}.bak"));
    let mut n = 1u32;
    while bak.exists() {
        bak = path.with_file_name(format!("{name}.clotho-backup-{t}-{n}.bak"));
        n += 1;
    }
    let mode = std::fs::metadata(path)?.mode() & 0o7777;
    let data = std::fs::read(path)?;
    let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&bak)?;
    f.write_all(&data)?;
    f.sync_all()?;
    f.set_permissions(std::fs::Permissions::from_mode(mode))?;
    Ok(Some(bak))
}

fn write_atomic(path: &Path, data: &[u8]) -> Result<()> {
    Ok(crate::write_atomic(path, data)?)
}

fn read_json(path: &Path) -> Result<Value> {
    match std::fs::read(path) {
        Ok(b) if b.iter().all(u8::is_ascii_whitespace) => Ok(json!({})),
        Ok(b) => serde_json::from_slice(&b).with_context(|| format!("{} is not valid JSON; not touching it", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(json!({})),
        Err(e) => Err(e.into()),
    }
}

/// Remove our entries from a settings object (Claude Code's, or the retired Gemini CLI's: the
/// same shape);
/// returns whether anything changed. A group, an event or the `hooks` object goes only when
/// removing ours emptied it: what the user left empty stays as it was.
fn claude_remove(settings: &mut Value) -> bool {
    let Some(hooks) = settings.get_mut("hooks").and_then(Value::as_object_mut) else { return false };
    let mut changed = false;
    let mut emptied: Vec<String> = Vec::new();
    for (event, groups) in hooks.iter_mut() {
        let Some(groups) = groups.as_array_mut() else { continue };
        let mut event_changed = false;
        groups.retain_mut(|g| {
            let Some(list) = g.get_mut("hooks").and_then(Value::as_array_mut) else { return true };
            let before = list.len();
            list.retain(|h| !is_ours(h));
            event_changed |= list.len() != before;
            list.len() == before || !list.is_empty()
        });
        if event_changed && groups.is_empty() {
            emptied.push(event.clone());
        }
        changed |= event_changed;
    }
    for event in emptied {
        hooks.shift_remove(&event);
    }
    if changed && hooks.is_empty() {
        settings.as_object_mut().unwrap().shift_remove("hooks");
    }
    changed
}

fn claude_installed(settings: &Value) -> bool {
    settings["hooks"].as_object().is_some_and(|h| {
        h.values().flat_map(|g| g.as_array().into_iter().flatten()).any(|g| g["hooks"].as_array().is_some_and(|l| l.iter().any(is_ours)))
    })
}

/// Our hook commands in `settings`, by event (and matcher): what install would put there now
/// is `claude_ours(&claude_install(settings).0)`.
fn claude_ours(settings: &Value) -> std::collections::BTreeMap<String, Vec<(Option<String>, String)>> {
    let mut out = std::collections::BTreeMap::new();
    for (event, groups) in settings["hooks"].as_object().into_iter().flatten() {
        for g in groups.as_array().into_iter().flatten() {
            for h in g["hooks"].as_array().into_iter().flatten().filter(|h| is_ours(h)) {
                out.entry(event.clone()).or_insert_with(Vec::new).push((g["matcher"].as_str().map(String::from), h["command"].as_str().unwrap_or("").to_string()));
            }
        }
    }
    out
}

/// "installed", "outdated" (ours, but not what this build would install: an older command)
/// or "not installed".
fn claude_status(settings: &Value) -> &'static str {
    hooks_status(settings, &claude_install(settings).0)
}

/// The same for any settings file of that shape: `snippet` is what install would add now.
fn hooks_status(settings: &Value, snippet: &Value) -> &'static str {
    if !claude_installed(settings) {
        "not installed"
    } else if claude_ours(settings) == claude_ours(snippet) {
        "installed"
    } else {
        "outdated"
    }
}

/// `installed`, `outdated` or `not installed`; ` (chained)` when ours runs inside another
/// program's notify (Codex Computer Use wraps the notify it finds as `--previous-notify <JSON>`).
fn codex_status(notify: Option<&[String]>) -> String {
    let current = |n: &[String]| n[..4] == ["/bin/sh".to_string(), "-c".into(), codex_script(), CODEX_ARG0.into()];
    match notify {
        Some(n) if codex_is_ours(n) => (if current(n) { "installed" } else { "outdated" }).into(),
        Some(n) => match codex_chained(n) {
            Some((_, inner)) => format!("{} (chained)", if current(&inner) { "installed" } else { "outdated" }),
            None => "not installed".into(),
        },
        None => "not installed".into(),
    }
}

/// Ours inside another program's notify: `… --previous-notify <JSON array of ours>`. Returns
/// where the JSON is and what it holds.
fn codex_chained(notify: &[String]) -> Option<(usize, Vec<String>)> {
    let i = notify.iter().position(|a| a == "--previous-notify")? + 1;
    let inner: Vec<String> = serde_json::from_str(notify.get(i)?).ok()?;
    codex_is_ours(&inner).then_some((i, inner))
}

fn install_claude() -> Result<String> {
    Ok(install_claude_at(&claude_settings()?)?.0)
}

/// Install this machine's Claude hooks at `path`; the message says when `Interrupt` was left
/// out or kept without a version, and why.
fn install_claude_at(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    install_hooks_detail(path, claude_install)
}

fn uninstall_claude() -> Result<String> {
    uninstall_hooks(&claude_settings()?)
}

/// Merge the hooks `plan` gives for the settings file at `path` (Claude Code's) into it,
/// keeping everything else in it, after a backup. `plan` also gives a note, which goes in
/// brackets after what was done.
fn install_hooks_detail(path: &Path, plan: impl FnOnce(&Value) -> (Value, Option<String>)) -> Result<(String, bool, Option<PathBuf>)> {
    let mut settings = read_json(path)?;
    if !settings.is_object() {
        bail!("{} is not a JSON object; not touching it", path.display());
    }
    let (snippet, note) = plan(&settings);
    let done = |what: &str| match &note {
        Some(n) => format!("{}: {what} ({n})", path.display()),
        None => format!("{}: {what}", path.display()),
    };
    let before = settings.clone();
    // Re-adding replaces our old entries (a changed command after an upgrade), keeps the rest.
    claude_remove(&mut settings);
    let hooks = settings.as_object_mut().unwrap().entry("hooks").or_insert_with(|| json!({}));
    let hooks = hooks.as_object_mut().with_context(|| format!("\"hooks\" in {} is not an object; not touching it", path.display()))?;
    for (event, groups) in snippet["hooks"].as_object().unwrap() {
        let list = hooks.entry(event.clone()).or_insert_with(|| json!([]));
        let list = list.as_array_mut().with_context(|| format!("hooks.{event} is not an array; not touching it"))?;
        list.extend(groups.as_array().unwrap().iter().cloned());
    }
    if settings == before {
        return Ok((done("already installed"), false, None));
    }
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let bak = backup(path)?;
    write_atomic(path, format!("{}\n", serde_json::to_string_pretty(&settings)?).as_bytes())?;
    Ok((done("installed"), true, bak))
}

fn uninstall_hooks(path: &Path) -> Result<String> {
    Ok(uninstall_hooks_detail(path)?.0)
}

fn uninstall_hooks_detail(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    if !path.exists() {
        return Ok((format!("{}: not installed", path.display()), false, None));
    }
    let mut settings = read_json(path)?;
    if !claude_remove(&mut settings) {
        return Ok((format!("{}: not installed", path.display()), false, None));
    }
    let bak = backup(path)?;
    write_atomic(path, format!("{}\n", serde_json::to_string_pretty(&settings)?).as_bytes())?;
    Ok((format!("{}: uninstalled", path.display()), true, bak))
}

/// Whether a named hook in Antigravity's hooks file is one we wrote: one of its handlers,
/// directly under an event or in a matcher's group, runs our command.
fn antigravity_is_ours(hook: &Value) -> bool {
    let events = hook.as_object().into_iter().flat_map(|h| h.values());
    events.flat_map(|l| l.as_array().into_iter().flatten()).any(|h| is_ours(h) || h["hooks"].as_array().is_some_and(|g| g.iter().any(is_ours)))
}

/// "installed", "outdated", "conflict" (a `clotho` hook that isn't ours) or "not installed"
/// for the contents of Antigravity's hooks file.
fn antigravity_status(file: &Value) -> &'static str {
    match file.get(ANTIGRAVITY_HOOK_NAME) {
        None => "not installed",
        Some(h) if *h == antigravity_snippet() => "installed",
        Some(h) if antigravity_is_ours(h) => "outdated",
        Some(_) => "conflict",
    }
}

/// Set our one key in Antigravity's hooks file, after a backup. Every other named hook stays
/// as it was and where it was; a `clotho` hook that isn't ours is left alone.
fn install_antigravity(path: &Path) -> Result<String> {
    Ok(install_antigravity_detail(path)?.0)
}

fn install_antigravity_detail(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    let mut file = read_json(path)?;
    let status = antigravity_status(&file);
    let Some(hooks) = file.as_object_mut() else { bail!("{} is not a JSON object; not touching it", path.display()) };
    match status {
        "installed" => return Ok((format!("{}: already installed", path.display()), false, None)),
        "conflict" => bail!("\"{ANTIGRAVITY_HOOK_NAME}\" in {} is not clotho's; not touching it", path.display()),
        _ => {}
    }
    hooks.insert(ANTIGRAVITY_HOOK_NAME.into(), antigravity_snippet());
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let bak = backup(path)?;
    write_atomic(path, format!("{}\n", serde_json::to_string_pretty(&file)?).as_bytes())?;
    Ok((format!("{}: installed", path.display()), true, bak))
}

fn uninstall_antigravity(path: &Path) -> Result<String> {
    Ok(uninstall_antigravity_detail(path)?.0)
}

/// Take our key out, after a backup. A file that held nothing else goes with it.
fn uninstall_antigravity_detail(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    if !path.exists() {
        return Ok((format!("{}: not installed", path.display()), false, None));
    }
    let mut file = read_json(path)?;
    if !matches!(antigravity_status(&file), "installed" | "outdated") {
        return Ok((format!("{}: not installed", path.display()), false, None));
    }
    let hooks = file.as_object_mut().expect("a status other than not installed means an object");
    hooks.shift_remove(ANTIGRAVITY_HOOK_NAME);
    let empty = hooks.is_empty();
    let bak = backup(path)?;
    if empty {
        std::fs::remove_file(path)?;
    } else {
        write_atomic(path, format!("{}\n", serde_json::to_string_pretty(&file)?).as_bytes())?;
    }
    Ok((format!("{}: uninstalled", path.display()), true, bak))
}

/// Whether a Copilot hooks file is the one we wrote: all its commands are ours.
fn copilot_is_ours(file: &Value) -> bool {
    let mut commands = file["hooks"].as_object().into_iter().flat_map(|h| h.values()).flat_map(|l| l.as_array().into_iter().flatten()).peekable();
    commands.peek().is_some() && commands.all(|h| h["bash"].as_str().is_some_and(|c| c.contains(MARKER)))
}

/// "installed", "outdated" or "not installed" for the Copilot hooks file at `path`.
fn copilot_status(path: &Path) -> &'static str {
    match read_json(path) {
        Ok(f) if f == copilot_snippet() => "installed",
        Ok(f) if copilot_is_ours(&f) => "outdated",
        _ => "not installed",
    }
}

/// Write our Copilot hooks file. It is ours alone, so the user's other hook files are never
/// read or changed; a file of that name that isn't ours is left alone.
fn install_copilot(path: &Path) -> Result<String> {
    Ok(install_copilot_detail(path)?.0)
}

fn install_copilot_detail(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    let ours = copilot_snippet();
    let mut bak = None;
    if path.exists() {
        let current = read_json(path)?;
        if current == ours {
            return Ok((format!("{}: already installed", path.display()), false, None));
        }
        if !copilot_is_ours(&current) {
            bail!("{} is not clotho's; not touching it", path.display());
        }
        bak = backup(path)?;
    }
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    write_atomic(path, format!("{}\n", serde_json::to_string_pretty(&ours)?).as_bytes())?;
    Ok((format!("{}: installed", path.display()), true, bak))
}

fn uninstall_copilot(path: &Path) -> Result<String> {
    Ok(uninstall_copilot_detail(path)?.0)
}

fn uninstall_copilot_detail(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    if !path.exists() || !read_json(path).is_ok_and(|f| copilot_is_ours(&f)) {
        return Ok((format!("{}: not installed", path.display()), false, None));
    }
    std::fs::remove_file(path)?;
    Ok((format!("{}: uninstalled", path.display()), true, None))
}

fn read_toml(path: &Path) -> Result<toml_edit::DocumentMut> {
    match std::fs::read_to_string(path) {
        Ok(s) => s.parse().with_context(|| format!("{} is not valid TOML; not touching it", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(toml_edit::DocumentMut::new()),
        Err(e) => Err(e.into()),
    }
}

/// `notify` as a list of strings, if set.
fn codex_notify(doc: &toml_edit::DocumentMut) -> Option<Vec<String>> {
    let arr = doc.get("notify")?.as_array()?;
    Some(arr.iter().filter_map(|v| v.as_str().map(String::from)).collect())
}

fn codex_is_ours(notify: &[String]) -> bool {
    notify.get(3).map(String::as_str) == Some(CODEX_ARG0)
}

fn set_notify(doc: &mut toml_edit::DocumentMut, notify: Option<Vec<String>>) {
    match notify {
        Some(n) => {
            let mut arr = toml_edit::Array::new();
            for s in n {
                arr.push(s);
            }
            doc["notify"] = toml_edit::value(arr);
        }
        None => {
            doc.remove("notify");
        }
    }
}

fn install_codex() -> Result<String> {
    Ok(install_codex_at(&codex_config()?)?.0)
}

fn install_codex_at(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    let mut doc = read_toml(path)?;
    let current = codex_notify(&doc);
    // Ours inside another program's notify: bring it up to date where it is, rather than wrap
    // that program (which would then call ours twice).
    if let Some((i, inner)) = current.as_deref().and_then(codex_chained) {
        let mut ours = vec!["/bin/sh".to_string(), "-c".into(), codex_script(), CODEX_ARG0.into()];
        ours.extend(inner[4..].iter().cloned());
        if inner == ours {
            return Ok((format!("{}: already installed (chained)", path.display()), false, None));
        }
        let mut n = current.unwrap();
        n[i] = serde_json::to_string(&ours)?;
        set_notify(&mut doc, Some(n));
        let bak = backup(path)?;
        write_atomic(path, doc.to_string().as_bytes())?;
        return Ok((format!("{}: installed (chained)", path.display()), true, bak));
    }
    // Chain to the user's own program (unwrapping our old wrapper first, after an upgrade).
    let user = match &current {
        Some(n) if codex_is_ours(n) => n[4..].to_vec(),
        Some(n) => n.clone(),
        None => Vec::new(),
    };
    let mut ours = vec!["/bin/sh".to_string(), "-c".into(), codex_script(), CODEX_ARG0.into()];
    ours.extend(user);
    if current.as_ref() == Some(&ours) {
        return Ok((format!("{}: already installed", path.display()), false, None));
    }
    set_notify(&mut doc, Some(ours));
    let bak = backup(path)?;
    write_atomic(path, doc.to_string().as_bytes())?;
    Ok((format!("{}: installed", path.display()), true, bak))
}

fn uninstall_codex() -> Result<String> {
    Ok(uninstall_codex_at(&codex_config()?)?.0)
}

fn uninstall_codex_at(path: &Path) -> Result<(String, bool, Option<PathBuf>)> {
    let mut doc = read_toml(path)?;
    match codex_notify(&doc) {
        Some(n) if codex_is_ours(&n) => {
            let user = n[4..].to_vec();
            set_notify(&mut doc, (!user.is_empty()).then_some(user));
            let bak = backup(path)?;
            write_atomic(path, doc.to_string().as_bytes())?;
            Ok((format!("{}: uninstalled", path.display()), true, bak))
        }
        // Chained: what ours chained to takes its place, or the option goes.
        Some(mut n) if codex_chained(&n).is_some() => {
            let (i, inner) = codex_chained(&n).unwrap();
            if inner.len() > 4 {
                n[i] = serde_json::to_string(&inner[4..])?;
            } else {
                n.drain(i - 1..=i);
            }
            set_notify(&mut doc, Some(n));
            let bak = backup(path)?;
            write_atomic(path, doc.to_string().as_bytes())?;
            Ok((format!("{}: uninstalled", path.display()), true, bak))
        }
        _ => Ok((format!("{}: not installed", path.display()), false, None)),
    }
}

/// Errors from `hooks.*` RPCs (mirroring `service::Error`).
#[derive(Debug)]
pub struct HooksError {
    pub code: &'static str,
    pub message: String,
}

fn hooks_err(code: &'static str, message: impl Into<String>) -> HooksError {
    HooksError { code, message: message.into() }
}

const HOOK_AGENT_LIST: [&str; 4] = ["claude", "codex", "antigravity", "copilot"];

/// Why `gemini` is no longer installed or printed. Uninstall still takes the name.
const GEMINI_RETIRED: &str = "Gemini CLI hooks are retired (Antigravity replaced it): use \"clothod hooks install antigravity\"; \"clothod hooks uninstall gemini\" still removes Clotho's old entries from ~/.gemini/settings.json";

fn hooks_base(write: bool) -> std::result::Result<(PathBuf, bool), HooksError> {
    if let Some(d) = std::env::var_os("CLOTHOD_HOOKS_HOME").filter(|d| !d.is_empty()) {
        return Ok((PathBuf::from(d), false));
    }
    if write && platform::ephemeral().is_some() {
        return Err(hooks_err("bad_request", "ephemeral instance refuses to modify real user hook configs; set CLOTHOD_HOOKS_HOME"));
    }
    let h = home().map_err(|e| hooks_err("unsupported", e.to_string()))?;
    Ok((h, true))
}

fn agent_hook_path(agent: &str, base: &Path, honor_copilot_home: bool) -> PathBuf {
    match agent {
        "claude" => claude_settings_in(base),
        "codex" => codex_config_in(base),
        "antigravity" => antigravity_hooks_in(base),
        "copilot" => copilot_hooks_file_in(base, honor_copilot_home),
        // Retired: only `hooks.uninstall` still reaches it.
        "gemini" => gemini_settings_in(base),
        _ => unreachable!(),
    }
}

fn agent_hook_status_json(agent: &str, base: &Path, honor_copilot_home: bool) -> Value {
    let path = agent_hook_path(agent, base, honor_copilot_home);
    let exists = path.is_file();
    let dir_exists = path.parent().is_some_and(Path::is_dir);
    let (status, chained, error): (&str, bool, Option<String>) = match agent {
        "claude" => match read_json(&path) {
            Ok(s) => (match claude_status(&s) { "installed" => "installed", "outdated" => "outdated", _ => "not_installed" }, false, None),
            Err(e) => ("invalid", false, Some(e.to_string())),
        },
        "antigravity" => match read_json(&path) {
            Ok(f) => match antigravity_status(&f) {
                "installed" => ("installed", false, None),
                "outdated" => ("outdated", false, None),
                "conflict" => ("conflict", false, Some(format!("\"{ANTIGRAVITY_HOOK_NAME}\" in {} is not clotho's", path.display()))),
                _ => ("not_installed", false, None),
            },
            Err(e) => ("invalid", false, Some(e.to_string())),
        },
        "codex" => match read_toml(&path) {
            Ok(d) => {
                let raw = codex_status(codex_notify(&d).as_deref());
                let chained = raw.ends_with(" (chained)");
                let s = if raw.starts_with("installed") { "installed" } else if raw.starts_with("outdated") { "outdated" } else { "not_installed" };
                (s, chained, None)
            }
            Err(e) => ("invalid", false, Some(e.to_string())),
        },
        "copilot" => {
            if !exists {
                ("not_installed", false, None)
            } else {
                match read_json(&path) {
                    Ok(f) if f == copilot_snippet() => ("installed", false, None),
                    Ok(f) if copilot_is_ours(&f) => ("outdated", false, None),
                    Ok(_) => ("conflict", false, Some(format!("{} is not clotho's", path.display()))),
                    Err(e) => ("invalid", false, Some(e.to_string())),
                }
            }
        }
        _ => unreachable!(),
    };
    let installed = matches!(status, "installed" | "outdated");
    let up_to_date = status == "installed";
    let mut obj = json!({
        "agent": agent,
        "status": status,
        "chained": chained,
        "installed": installed,
        "up_to_date": up_to_date,
        "file": path.to_string_lossy(),
        "exists": exists,
        "dir_exists": dir_exists,
    });
    if let Some(err) = error {
        obj["error"] = json!(err);
    }
    obj
}

fn hooks_status_list(base: &Path, honor_copilot_home: bool) -> Vec<Value> {
    HOOK_AGENT_LIST.iter().map(|a| agent_hook_status_json(a, base, honor_copilot_home)).collect()
}

/// The agents a `hooks.install` or `hooks.uninstall` names. `gemini` is retired: uninstall
/// still takes it (to remove what an older clothod installed), install says where to go.
fn parse_hook_agents(params: &Value, op: &str) -> std::result::Result<Vec<&'static str>, HooksError> {
    let mut requested: Vec<&'static str> = Vec::new();
    let resolve = |s: &str| -> std::result::Result<&'static str, HooksError> {
        match s {
            "gemini" if op == "uninstall" => Ok("gemini"),
            "gemini" => Err(hooks_err("bad_request", GEMINI_RETIRED)),
            _ => HOOK_AGENT_LIST
                .iter()
                .copied()
                .find(|a| *a == s)
                .ok_or_else(|| hooks_err("bad_request", format!("unknown hook agent `{s}` (expected one of {HOOK_AGENTS})"))),
        }
    };
    if let Some(arr) = params.get("agents") {
        let arr = arr.as_array().ok_or_else(|| hooks_err("bad_request", "agents must be an array of agent names"))?;
        if arr.is_empty() {
            return Err(hooks_err("bad_request", "agents must not be empty"));
        }
        for item in arr {
            let s = item.as_str().ok_or_else(|| hooks_err("bad_request", "agents entries must be strings"))?;
            let a = resolve(s)?;
            if !requested.contains(&a) {
                requested.push(a);
            }
        }
    } else if let Some(one) = params.get("agent") {
        let s = one.as_str().ok_or_else(|| hooks_err("bad_request", "agent must be a string"))?;
        requested.push(resolve(s)?);
    } else {
        return Err(hooks_err("bad_request", format!("missing agent or agents ({HOOK_AGENTS})")));
    }
    Ok(requested)
}

/// `hooks.status`, `hooks.install`, `hooks.uninstall` RPC handler (feature `hooks`).
/// Strictly only invoked on explicit user-confirmed client RPC. Returns `(result, any_changed)`.
pub fn hooks_request(op: &str, params: &Value) -> std::result::Result<(Value, bool), HooksError> {
    let write = matches!(op, "install" | "uninstall");
    if !matches!(op, "status" | "install" | "uninstall") {
        return Err(hooks_err("unknown_method", format!("unknown hooks operation `{op}`")));
    }
    let (base, honor_copilot) = hooks_base(write)?;
    hooks_request_in(&base, honor_copilot, op, params)
}

fn hooks_request_in(base: &Path, honor_copilot: bool, op: &str, params: &Value) -> std::result::Result<(Value, bool), HooksError> {
    match op {
        "status" => Ok((json!({"agents": hooks_status_list(base, honor_copilot)}), false)),
        "install" | "uninstall" => {
            let agents = parse_hook_agents(params, op)?;
            let mut results = Vec::new();
            let mut any_changed = false;
            for agent in agents {
                let path = agent_hook_path(agent, base, honor_copilot);
                let res = if op == "install" {
                    match agent {
                        "claude" => install_claude_at(&path),
                        "codex" => install_codex_at(&path),
                        "antigravity" => install_antigravity_detail(&path),
                        "copilot" => install_copilot_detail(&path),
                        _ => unreachable!(),
                    }
                } else {
                    match agent {
                        "claude" => uninstall_hooks_detail(&path),
                        "codex" => uninstall_codex_at(&path),
                        "antigravity" => uninstall_antigravity_detail(&path),
                        "copilot" => uninstall_copilot_detail(&path),
                        "gemini" => uninstall_hooks_detail(&path),
                        _ => unreachable!(),
                    }
                };
                let (message, changed, backup) = res.map_err(|e| {
                    let msg = e.to_string();
                    let code = if msg.contains("not clotho's") { "conflict" } else { "hooks_failed" };
                    hooks_err(code, msg)
                })?;
                any_changed |= changed;
                // The retired name has no status of its own: once its uninstall went through,
                // nothing of ours is left there.
                let status = if agent == "gemini" { json!("not_installed") } else { agent_hook_status_json(agent, base, honor_copilot)["status"].take() };
                results.push(json!({
                    "agent": agent,
                    "file": path.to_string_lossy(),
                    "changed": changed,
                    "status": status,
                    "backup": backup.map(|b| b.to_string_lossy().into_owned()),
                    "message": message,
                }));
            }
            Ok((json!({"results": results, "agents": hooks_status_list(base, honor_copilot)}), any_changed))
        }
        _ => Err(hooks_err("unknown_method", format!("unknown hooks operation `{op}`"))),
    }
}

/// The agents `clothod hooks` knows: those whose own documentation confirms where hooks are
/// configured, which events there are, and how the command is run.
const HOOK_AGENTS: &str = "claude|codex|antigravity|copilot";

/// `clothod hooks <print|install|uninstall|status> [claude|codex|antigravity|copilot]`.
/// `gemini` is retired: only `uninstall gemini` still works.
/// `install_self` makes sure `<base>/current` exists (the hooks call it).
pub fn hooks(args: &[String], install_self: impl Fn() -> Result<()>) -> Result<()> {
    let action = args.first().map(String::as_str).unwrap_or("status");
    let agent = args.get(1).map(String::as_str);
    match (action, agent) {
        ("print", Some("claude")) => {
            // Stdout is only the JSON (the Mac app shows it as the preview); the note goes to stderr.
            // What install would leave: with an unknown version, that depends on what is there.
            let settings = claude_settings().and_then(|p| read_json(&p)).unwrap_or_else(|_| json!({}));
            let (snippet, note) = claude_install(&settings);
            if let Some(n) = note {
                eprintln!("{n}");
            }
            println!("{}", serde_json::to_string_pretty(&snippet)?);
        }
        ("print" | "install", Some("gemini")) => bail!(GEMINI_RETIRED),
        ("print", Some("antigravity")) => println!("{}", serde_json::to_string_pretty(&json!({ANTIGRAVITY_HOOK_NAME: antigravity_snippet()}))?),
        ("print", Some("copilot")) => println!("{}", serde_json::to_string_pretty(&copilot_snippet())?),
        ("print", Some("codex")) => {
            let mut doc = toml_edit::DocumentMut::new();
            set_notify(&mut doc, Some(vec!["/bin/sh".into(), "-c".into(), codex_script(), CODEX_ARG0.into()]));
            print!("{doc}");
        }
        ("install", Some(a @ ("claude" | "codex" | "antigravity" | "copilot"))) => {
            install_self()?;
            let done = match a {
                "claude" => install_claude()?,
                "codex" => install_codex()?,
                "antigravity" => install_antigravity(&antigravity_hooks()?)?,
                _ => install_copilot(&copilot_hooks_file()?)?,
            };
            println!("{done}");
        }
        ("uninstall", Some("claude")) => println!("{}", uninstall_claude()?),
        ("uninstall", Some("codex")) => println!("{}", uninstall_codex()?),
        ("uninstall", Some("antigravity")) => println!("{}", uninstall_antigravity(&antigravity_hooks()?)?),
        // Retired, but what an older clothod installed can still be taken out.
        ("uninstall", Some("gemini")) => println!("{}", uninstall_hooks(&gemini_settings()?)?),
        ("uninstall", Some("copilot")) => println!("{}", uninstall_copilot(&copilot_hooks_file()?)?),
        ("status", _) => {
            // `outdated`: installed by an older clothod; `hooks install` brings it up to date.
            let claude = read_json(&claude_settings()?).map(|s| claude_status(&s)).unwrap_or("not installed");
            let codex = codex_status(read_toml(&codex_config()?).ok().and_then(|d| codex_notify(&d)).as_deref());
            // A `clotho` hook there that isn't ours is not an install of ours.
            let antigravity = read_json(&antigravity_hooks()?).map_or("not installed", |f| match antigravity_status(&f) {
                "conflict" => "not installed",
                s => s,
            });
            println!("claude: {claude}");
            println!("codex: {codex}");
            println!("antigravity: {antigravity}");
            println!("copilot: {}", copilot_status(&copilot_hooks_file()?));
        }
        _ => bail!("usage: clothod hooks <print|install|uninstall> <{HOOK_AGENTS}>, or clothod hooks status"),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn claude_session_records_must_match_the_process() {
        let dir = std::env::temp_dir().join(format!("clothod-unit-sessions-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let cwd = std::env::temp_dir();
        let write = |pid: u32, v: Value| std::fs::write(dir.join(format!("{pid}.json")), v.to_string()).unwrap();
        let c = cwd.to_string_lossy();
        write(10, json!({"pid": 10, "sessionId": "d151d209-1192-4acc-8667-80be46e13a93", "cwd": c}));
        assert_eq!(claude_session_in(&dir, 10, &cwd).as_deref(), Some("d151d209-1192-4acc-8667-80be46e13a93"));
        // Another pid's record (a reused file name), another cwd, or an id clothod won't type.
        write(11, json!({"pid": 12, "sessionId": "abc", "cwd": c}));
        write(13, json!({"pid": 13, "sessionId": "abc", "cwd": "/nonexistent-elsewhere"}));
        write(14, json!({"pid": 14, "sessionId": "-rf", "cwd": c}));
        write(15, json!({"pid": 15, "cwd": c}));
        std::fs::write(dir.join("16.json"), "not json").unwrap();
        for pid in [11, 13, 14, 15, 16, 17] {
            assert_eq!(claude_session_in(&dir, pid, &cwd), None, "pid {pid}");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    use super::*;

    #[test]
    fn hook_payloads_give_the_turns_context() {
        let ctx = |j: &str| claude_hook_context(&serde_json::from_str(j).unwrap());
        // The prompt's first non-empty line, bounded; injected prompts give "" (no prompt).
        assert_eq!(ctx(r#"{"hook_event_name":"UserPromptSubmit","prompt":"\n  fix the build\nand test"}"#).1, vec![("prompt", "fix the build".to_string()), ("retire", "all".to_string())]);
        // A call that ran retires its permission request (same name and input as the request);
        // the turn's end retires them all.
        let post = ctx(r#"{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"npm test"}}"#).1;
        assert_eq!(
            post,
            vec![
                ("retire", tool_key("Bash", &json!({"command": "npm test"}))),
                ("tool", "Bash".to_string()),
                ("tool_input", "npm test".to_string()),
                ("tool_event", "post".to_string()),
            ]
        );
        let fail = ctx(r#"{"hook_event_name":"PostToolUseFailure","tool_name":"Bash","tool_input":{"command":"false"},"error":"exit 1"}"#).1;
        assert_eq!(
            fail,
            vec![
                ("retire", tool_key("Bash", &json!({"command": "false"}))),
                ("tool", "Bash".to_string()),
                ("tool_input", "false".to_string()),
                ("tool_error", "exit 1".to_string()),
                ("tool_event", "fail".to_string()),
            ]
        );
        assert_ne!(tool_key("Bash", &json!({"command": "npm test"})), tool_key("Bash", &json!({"command": "npm test "})));
        assert_eq!(ctx(r#"{"hook_event_name":"Stop","last_assistant_message":"ok"}"#).1, vec![("retire", "all".to_string()), ("full_reply", "ok".to_string())]);
        assert_eq!(user_prompt(&"é".repeat(500)).chars().count(), PROMPT_MAX);
        for injected in ["Another Claude session sent a message:\n<cross-session-message from=\"x\">hi</cross-session-message>", "<task-notification>\n<task-id>b1</task-id>", "<command-name>/compact</command-name>"] {
            assert_eq!(user_prompt(injected), "", "{injected}");
        }
        assert_eq!(user_prompt("/compact"), "/compact");
        // A tool's key input.
        let tool = |name: &str, input: &str| tool_input(name, &serde_json::from_str(input).unwrap());
        assert_eq!(tool("Bash", r#"{"command":"npm  test\n&& ls","description":"Run"}"#).as_deref(), Some("npm test && ls"));
        assert_eq!(tool("Edit", r#"{"file_path":"/a/b.rs","old_string":"x"}"#).as_deref(), Some("/a/b.rs"));
        assert_eq!(tool("mcp__ember__send", r#"{"text":"hello"}"#).as_deref(), Some("hello"));
        assert_eq!(tool("Bash", "{}"), None);
        assert_eq!(
            ctx(r#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"npm test"}}"#).1,
            vec![("tool", "Bash".to_string()), ("tool_input", "npm test".to_string()), ("tool_event", "pre".to_string())]
        );
        // The reply a turn ended with, on one line, at most RESULT_MAX chars.
        let (m, _) = ctx(r#"{"hook_event_name":"Stop","last_assistant_message":"Done.\n\n- one\n- two"}"#);
        assert_eq!(m.as_deref(), Some("Done. - one - two"));
        let long = format!(r#"{{"hook_event_name":"Stop","last_assistant_message":"{}"}}"#, "word ".repeat(200));
        assert_eq!(ctx(&long).0.unwrap().chars().count(), RESULT_MAX);
        // A reply longer than that also sends its end (where the question usually is), on one
        // line, at most TAIL_MAX chars; the message is still the start.
        let tail_of = |e: &[(&'static str, String)]| e.iter().find(|(k, _)| *k == "tail").map(|(_, t)| t.clone());
        let asks = json!({"hook_event_name": "Stop", "last_assistant_message": format!("Started.\n{}\n\nShould I push\nthe branch?", "word ".repeat(200))});
        let (m, e) = claude_hook_context(&asks);
        assert!(m.unwrap().starts_with("Started. word"));
        assert_eq!(e[0], ("retire", "all".to_string()));
        let tail = tail_of(&e).unwrap();
        assert!(tail.ends_with("word Should I push the branch?"), "{tail}");
        assert_eq!(tail.chars().count(), TAIL_MAX);
        // Between RESULT_MAX and TAIL_MAX the tail is the whole reply; at RESULT_MAX or under
        // there is none (whitespace doesn't count: the reply is measured collapsed).
        assert_eq!(reply_tail(&"a".repeat(RESULT_MAX + 1)).unwrap().chars().count(), RESULT_MAX + 1);
        assert_eq!(reply_tail(&"a".repeat(RESULT_MAX)), None);
        assert_eq!(reply_tail(&format!("{}\n\n   {}", "a".repeat(100), " \n".repeat(400))), None);
        assert_eq!(tail_of(&ctx(r#"{"hook_event_name":"Stop","last_assistant_message":"Done.\n\n- one\n- two"}"#).1), None);
        assert_eq!(tail_of(&ctx(r#"{"hook_event_name":"Stop"}"#).1), None);
        // Multi-byte text is cut between chars, never inside one.
        let wide = reply_tail(&format!("{}né?", "é".repeat(1000))).unwrap();
        assert_eq!(wide.chars().count(), TAIL_MAX);
        assert!(wide.starts_with('é') && wide.ends_with("éné?"));
        assert_eq!(reply_tail(&"日本 ".repeat(400)).unwrap().chars().count(), TAIL_MAX);
        // A permission prompt keeps the turn's tool; any other wait clears it.
        assert!(ctx(r#"{"hook_event_name":"Notification","message":"Claude needs your permission to use Bash","notification_type":"permission_prompt"}"#).1.is_empty());
        assert!(ctx(r#"{"hook_event_name":"Notification","message":"Claude needs your permission to use Bash"}"#).1.is_empty());
        assert_eq!(ctx(r#"{"hook_event_name":"Notification","message":"Claude needs your input","notification_type":"elicitation_dialog"}"#).1, vec![("tool", String::new())]);
    }

    /// Payloads as Claude Code 2.1.312 sends them (logged from a real session; paths and ids
    /// shortened): which events move the agent's state and which leave it alone.
    #[test]
    fn claude_hook_events_that_need_the_user() {
        let state = |j: &str| claude_hook_state(&serde_json::from_str(j).unwrap());
        let base = r#""session_id":"24e0052b","transcript_path":"/t.jsonl","cwd":"/tmp/p""#;
        let ev = |rest: &str| format!("{{{base},{rest}}}");
        assert_eq!(state(&ev(r#""hook_event_name":"SessionStart","source":"startup","model":"claude-haiku-5-5""#)), Some("starting"));
        assert_eq!(state(&ev(r#""hook_event_name":"SessionStart","source":"resume""#)), Some("starting"));
        assert_eq!(state(&ev(r#""hook_event_name":"SessionStart","source":"clear""#)), Some("starting"));
        assert_eq!(state(&ev(r#""hook_event_name":"UserPromptSubmit","prompt_id":"2816","permission_mode":"auto","prompt":"Reply with just: ok""#)), Some("running"));
        assert_eq!(state(&ev(r#""hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"touch x"}"#)), Some("running"));
        assert_eq!(state(&ev(r#""hook_event_name":"PostToolUseFailure","tool_name":"Bash","error":"failed""#)), Some("running"));
        assert_eq!(state(&ev(r#""hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"ok","background_tasks":[]"#)), Some("done"));
        assert_eq!(state(&ev(r#""hook_event_name":"SessionEnd","reason":"prompt_input_exit""#)), Some("clear"));
        // Needs the user: a permission or elicitation prompt, and a type this build doesn't know.
        assert_eq!(state(&ev(r#""hook_event_name":"Notification","message":"Claude needs your permission to use Bash","notification_type":"permission_prompt""#)), Some("waiting"));
        assert_eq!(state(&ev(r#""hook_event_name":"Notification","message":"Claude needs your input","notification_type":"elicitation_dialog""#)), Some("waiting"));
        assert_eq!(state(&ev(r#""hook_event_name":"Notification","message":"Something new","notification_type":"some_future_type""#)), Some("waiting"));
        assert_eq!(state(&ev(r#""hook_event_name":"Notification","message":"Claude needs your permission to use Bash""#)), Some("waiting"));
        // Doesn't: the idle reminder a minute after a turn ends (with or without its type), a
        // login notice, compaction (manual or auto: PreCompact, then SessionStart "compact"),
        // and subagents finishing.
        assert_eq!(state(&ev(r#""hook_event_name":"Notification","message":"Claude is waiting for your input","notification_type":"idle_prompt""#)), None);
        assert_eq!(state(&ev(r#""hook_event_name":"Notification","message":"Claude is waiting for your input""#)), None);
        assert_eq!(state(&ev(r#""hook_event_name":"Notification","message":"Logged in","notification_type":"auth_success""#)), None);
        assert_eq!(state(&ev(r#""hook_event_name":"PreCompact","trigger":"auto","custom_instructions":null"#)), None);
        assert_eq!(state(&ev(r#""hook_event_name":"SessionStart","source":"compact","model":"claude-haiku-5-5""#)), None);
        assert_eq!(state(&ev(r#""hook_event_name":"SubagentStop","agent_id":"a237","agent_type":"","stop_hook_active":false"#)), None);
    }

    /// The install path is one shell word whatever it contains: a home directory with quotes,
    /// `$(...)` or backquotes must neither break the hook nor run anything.
    #[test]
    fn hook_command_quotes_the_install_path() {
        let dir = tempfile::tempdir().unwrap();
        let weird = dir.path().join("it's \"$(touch pwned)\" `touch pwned2` ${HOME}");
        std::fs::create_dir_all(&weird).unwrap();
        let bin = weird.join("clothod");
        let out = dir.path().join("ran");
        std::fs::write(&bin, format!("#!/bin/sh\necho \"$@\" > '{}'\n", out.display())).unwrap();
        std::fs::set_permissions(&bin, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        let cmd = report_command_for(&bin, "--claude-hook");
        let st = std::process::Command::new("sh")
            .arg("-c")
            .arg(&cmd)
            .current_dir(dir.path())
            .env("CLOTHO_PANE", "1")
            .env_remove("CLOTHOD_REPORT")
            .status()
            .unwrap();
        assert!(st.success());
        assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), "report --claude-hook");
        assert!(!dir.path().join("pwned").exists() && !dir.path().join("pwned2").exists());
        // $CLOTHOD_REPORT still overrides it.
        let other = dir.path().join("other");
        std::fs::write(&other, format!("#!/bin/sh\necho other > '{}'\n", out.display())).unwrap();
        std::fs::set_permissions(&other, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        std::process::Command::new("sh").arg("-c").arg(&cmd).env("CLOTHO_PANE", "1").env("CLOTHOD_REPORT", &other).status().unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), "other");
    }

    fn strings(args: &[&str]) -> Vec<String> {
        args.iter().map(|a| a.to_string()).collect()
    }

    #[test]
    fn report_arguments_in_any_order() {
        let parse = |args: &[&str]| parse_report(&strings(args));
        // By hand: `--state`, with the kind before or after it. `mytool` is never the state.
        let want = ReportArgs { state: Some("waiting".into()), kind: Some("mytool".into()), by_hand: true, ..Default::default() };
        assert_eq!(parse(&["--kind", "mytool", "--state", "waiting"]), Ok(want));
        let r = parse(&["--state", "waiting", "--kind", "mytool", "--message", "Deploy?", "--needs-user", "yes", "--tail", "the end"]).unwrap();
        assert_eq!((r.state.as_deref(), r.kind.as_deref(), r.by_hand), (Some("waiting"), Some("mytool"), true));
        assert_eq!((r.message.as_deref(), r.tail.as_deref(), r.needs_user), (Some("Deploy?"), Some("the end"), Some(true)));
        assert_eq!(parse(&["--needs-user", "no", "--state", "done"]).unwrap().needs_user, Some(false));
        assert_eq!(parse(&["--state", "clear"]).unwrap().state.as_deref(), Some("clear"));
        // The hooks' form: a bare state word, before or after the flags; `--agent` is `--kind`.
        for args in [["running", "--agent", "copilot"], ["--agent", "copilot", "running"], ["--kind", "copilot", "running"]] {
            let r = parse(&args).unwrap();
            assert_eq!((r.state.as_deref(), r.kind.as_deref(), r.by_hand), (Some("running"), Some("copilot"), false), "{args:?}");
        }
        assert_eq!(parse(&["done", "--needs-user", "no"]).unwrap().needs_user, Some(false));
        // A bare word that isn't a state is not one, and the first state word wins.
        assert_eq!(parse(&["mytool", "waiting", "done"]).unwrap().state.as_deref(), Some("waiting"));
        assert_eq!(parse(&["--session", "24e0052b-aa", "done"]).unwrap().session.as_deref(), Some("24e0052b-aa"));
        assert_eq!(parse(&["--session", "--resume", "done"]).unwrap().session, None);
        // The agents' own payloads.
        assert_eq!(parse(&["--claude-hook"]).unwrap().hook, Some(HookInput::Claude));
        assert_eq!(parse(&["--gemini-hook"]).unwrap().hook, Some(HookInput::Gemini));
        assert_eq!(parse(&["--antigravity-hook"]).unwrap().hook, Some(HookInput::Antigravity));
        assert_eq!(parse(&["--codex-notify", "{\"type\":\"x\"}"]).unwrap().hook, Some(HookInput::Codex("{\"type\":\"x\"}".into())));
    }

    #[test]
    fn report_usage_errors_only_in_the_state_form() {
        let parse = |args: &[&str]| parse_report(&strings(args));
        // With `--state`: exit 2 and the usage.
        for args in [
            &["--state", "bogus"][..],
            &["--state"],
            &["--state", "waiting", "--needs-user", "maybe"],
            &["--state", "waiting", "--needs-user"],
            &["--state", "waiting", "--frobnicate"],
            &["--state", "waiting", "mytool"],
            &["--kind", "--state", "waiting"],
        ] {
            let e = parse(args).unwrap_err();
            assert_eq!(e.code, 2, "{args:?}");
            assert!(e.message.contains("usage: clothod report --state"), "{args:?}: {}", e.message);
        }
        assert!(parse(&["--state", "bogus"]).unwrap_err().message.starts_with("unknown state `bogus`"));
        // Without it (a hook's call): never an error. A bad state is no state, so nothing is sent.
        assert_eq!(parse(&["bogus"]), Ok(ReportArgs::default()));
        assert_eq!(parse(&["bogus", "--agent", "x", "--frobnicate", "--needs-user", "maybe"]).unwrap().state, None);
        assert_eq!(parse(&["running", "--future-flag", "--message"]).unwrap().state.as_deref(), Some("running"));
        let r = parse(&["--message", "--agent", "copilot", "done"]).unwrap();
        assert_eq!((r.message, r.kind.as_deref(), r.state.as_deref()), (None, Some("copilot"), Some("done")));
    }

    #[test]
    fn report_by_hand_says_why_it_failed_and_hooks_stay_silent() {
        let none = Vec::new;
        let run = |args: &[&str], pane: Option<&str>| try_report(&strings(args), pane.map(String::from), 1.0, none);
        assert_eq!(run(&["--state", "waiting"], None), Err(failed("not in a Clotho pane (CLOTHO_PANE is not set)")));
        assert_eq!(run(&["--state", "waiting"], Some("7")), Err(failed("no clothod reachable")));
        assert_eq!(run(&["--state", "waiting"], Some("x")).unwrap_err().code, 1);
        // Usage comes first: it is wrong wherever it is typed.
        assert_eq!(run(&["--state", "bogus"], None).unwrap_err().code, 2);
        // A socket nobody listens on is no daemon.
        let dir = tempfile::tempdir().unwrap();
        let dead = dir.path().join("clothod.sock");
        assert_eq!(try_report(&strings(&["--state", "done"]), Some("7".into()), 1.0, || vec![dead]), Err(failed("no clothod reachable")));
        // The hooks' forms fail the same way inside, and `report` turns that into exit 0 without
        // a word: only `--state` asks to be told.
        assert!(run(&["waiting"], None).is_err());
        assert_eq!(run(&["bogus"], Some("7")), Ok(()));
    }

    /// A daemon for `try_report` to talk to: it answers each agent.report with what `reply`
    /// makes of how many came before it (`Err` is the error's code), and counts them.
    fn fake_daemon(dir: &Path, name: &str, reply: impl Fn(usize) -> std::result::Result<(), &'static str> + Send + 'static) -> (PathBuf, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let path = dir.join(name);
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let seen = std::sync::Arc::new(AtomicUsize::new(0));
        let count = seen.clone();
        std::thread::spawn(move || {
            for mut conn in listener.incoming().flatten() {
                while let Ok(Some(frame)) = clotho_proto::frame::read_frame_sync(&mut conn) {
                    let Frame::Json(v) = frame else { continue };
                    if v["method"] != "agent.report" {
                        continue;
                    }
                    let answer = match reply(count.fetch_add(1, Ordering::SeqCst)) {
                        Ok(()) => json!({"id": v["id"], "result": {}}),
                        Err(code) => json!({"id": v["id"], "error": {"code": code, "message": format!("refused: {code}")}}),
                    };
                    let _ = conn.write_all(&Frame::Json(answer).encode());
                    break;
                }
            }
        });
        (path, seen)
    }

    /// A program that reports as it starts can be ahead of the daemon registering its pane:
    /// while no daemon takes the report and one says `not_found`, it is asked again, a few times.
    #[test]
    fn report_goes_round_again_while_the_pane_is_unknown() {
        use std::sync::atomic::Ordering;
        let dir = tempfile::tempdir().unwrap();
        let report = |args: &[&str], socks: Vec<PathBuf>| try_report(&strings(args), Some("7".into()), 1.0, || socks);
        // Unknown twice, then there.
        let (sock, seen) = fake_daemon(dir.path(), "late.sock", |n| if n < 2 { Err("not_found") } else { Ok(()) });
        assert_eq!(report(&["--state", "running"], vec![sock]), Ok(()));
        assert_eq!(seen.load(Ordering::SeqCst), 3);
        // Never there: four rounds, and the daemon's own words.
        let (never, seen) = fake_daemon(dir.path(), "never.sock", |_| Err("not_found"));
        assert_eq!(report(&["--state", "running"], vec![never.clone()]), Err(failed("refused: not_found")));
        assert_eq!(seen.load(Ordering::SeqCst), REPORT_ROUNDS);
        // A hook's form waits the same way.
        assert_eq!(report(&["running"], vec![never.clone()]), Err(failed("refused: not_found")));
        assert_eq!(seen.load(Ordering::SeqCst), 2 * REPORT_ROUNDS);
        // A daemon that has the pane, with another process in it: asked once.
        let (wrong, wrong_seen) = fake_daemon(dir.path(), "wrong.sock", |_| Err("wrong_pane"));
        assert_eq!(report(&["--state", "running"], vec![wrong.clone()]), Err(failed("refused: wrong_pane")));
        assert_eq!(wrong_seen.load(Ordering::SeqCst), 1);
        // Beside a daemon that doesn't know the pane, it does not end the rounds: two daemons
        // can each have a pane 7, and the right one may not have registered its own yet.
        assert_eq!(report(&["--state", "running"], vec![never.clone(), wrong.clone()]), Err(failed("refused: wrong_pane")));
        assert_eq!((seen.load(Ordering::SeqCst), wrong_seen.load(Ordering::SeqCst)), (3 * REPORT_ROUNDS, 1 + REPORT_ROUNDS));
        // The right daemon registers the pane on the third round, and takes the report, in
        // either order of the two.
        for (n, right_first) in [true, false].into_iter().enumerate() {
            let (right, right_seen) = fake_daemon(dir.path(), &format!("right{n}.sock"), |n| if n < 2 { Err("not_found") } else { Ok(()) });
            let (other, other_seen) = fake_daemon(dir.path(), &format!("other{n}.sock"), |_| Err("wrong_pane"));
            let socks = if right_first { vec![right, other] } else { vec![other, right] };
            assert_eq!(report(&["running"], socks), Ok(()), "right first: {right_first}");
            assert_eq!((right_seen.load(Ordering::SeqCst), other_seen.load(Ordering::SeqCst)), (3, if right_first { 2 } else { 3 }));
        }
        // Any other refusal is that daemon's answer at once (by hand).
        let (bad, bad_seen) = fake_daemon(dir.path(), "bad.sock", |_| Err("invalid_params"));
        assert_eq!(report(&["--state", "running"], vec![bad]), Err(failed("refused: invalid_params")));
        assert_eq!(bad_seen.load(Ordering::SeqCst), 1);
        // A socket nobody listens on is no daemon, and nothing to wait for.
        let dead = dir.path().join("dead.sock");
        let started = std::time::Instant::now();
        assert_eq!(report(&["--state", "running"], vec![dead.clone()]), Err(failed("no clothod reachable")));
        assert!(started.elapsed() < REPORT_ROUND_GAP, "{:?}", started.elapsed());
        // Beside one that doesn't know the pane, it changes nothing: that one is asked again.
        let (late, seen) = fake_daemon(dir.path(), "late2.sock", |n| if n < 1 { Err("not_found") } else { Ok(()) });
        assert_eq!(report(&["--state", "running"], vec![dead, late]), Ok(()));
        assert_eq!(seen.load(Ordering::SeqCst), 2);
    }

    /// Payloads as Gemini CLI's docs/hooks/reference.md gives them.
    #[test]
    fn gemini_hook_events() {
        let hook = |j: &str| gemini_hook(&serde_json::from_str(j).unwrap());
        let base = r#""session_id":"s1","transcript_path":"/t.json","cwd":"/tmp/p","timestamp":"2026-01-01T00:00:00Z""#;
        let ev = |rest: &str| format!("{{{base},{rest}}}");
        assert_eq!(hook(&ev(r#""hook_event_name":"SessionStart","source":"startup""#)), Some(("starting", None, vec![])));
        assert_eq!(hook(&ev(r#""hook_event_name":"BeforeAgent","prompt":"\n fix the build\nand test""#)), Some(("running", None, vec![("prompt", "fix the build".to_string())])));
        assert_eq!(
            hook(&ev(r#""hook_event_name":"BeforeTool","tool_name":"run_shell_command","tool_input":{"description":"Run","command":"npm  test"}"#)),
            Some(("running", None, vec![("tool", "run_shell_command".to_string()), ("tool_input", "npm test".to_string()), ("tool_event", "pre".to_string())]))
        );
        assert_eq!(
            hook(&ev(r#""hook_event_name":"AfterTool","tool_name":"read_file","tool_input":{},"tool_response":{}"#)),
            Some(("running", None, vec![("tool", "read_file".to_string()), ("tool_event", "post".to_string())]))
        );
        assert_eq!(
            hook(&ev(r#""hook_event_name":"AfterAgent","prompt":"hi","prompt_response":"Done.\n\n- one","stop_hook_active":false"#)),
            Some(("done", Some("Done. - one".to_string()), vec![("full_reply", "Done.\n\n- one".to_string())]))
        );
        let long = hook(&ev(&format!(r#""hook_event_name":"AfterAgent","prompt_response":"{}Push it?""#, "word ".repeat(200)))).unwrap();
        assert_eq!(long.1.unwrap().chars().count(), RESULT_MAX);
        assert!(long.2[0].0 == "tail" && long.2[0].1.ends_with("Push it?"));
        assert_eq!(
            hook(&ev(r#""hook_event_name":"Notification","notification_type":"ToolPermission","message":"Allow run_shell_command?","details":{}"#)),
            Some(("waiting", Some("Allow run_shell_command?".to_string()), vec![]))
        );
        assert_eq!(hook(&ev(r#""hook_event_name":"SessionEnd","reason":"exit""#)), Some(("clear", None, vec![])));
        // Events that say nothing about the agent's state.
        for quiet in ["BeforeModel", "AfterModel", "BeforeToolSelection", "PreCompress", ""] {
            assert_eq!(hook(&ev(&format!(r#""hook_event_name":"{quiet}""#))), None, "{quiet}");
        }
    }

    fn backups(dir: &Path, name: &str) -> usize {
        std::fs::read_dir(dir).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().starts_with(&format!("{name}.clotho-backup-"))).count()
    }

    /// Payloads as Antigravity's bundled hooks.md gives them (camelCase).
    #[test]
    fn antigravity_hook_events() {
        let hook = |j: &str| antigravity_hook(&serde_json::from_str(j).unwrap());
        let id = "ec33ebf9-0cba-4100-8142-c61503f6c587";
        let base = format!(r#""conversationId":"{id}","workspacePaths":["/tmp/p"],"transcriptPath":"/nonexistent/transcript.jsonl","modelName":"auto","lastUserInput":"\n fix the build\nand test","cwd":"/tmp/p""#);
        let ev = |rest: &str| format!("{{{base},{rest}}}");
        let report = |state: &'static str, message: Option<&str>, extra: Vec<(&'static str, &str)>| {
            Some(AntigravityReport { state, message: message.map(String::from), session: Some(id.to_string()), extra: extra.into_iter().map(|(k, v)| (k, v.to_string())).collect(), questions: vec![], question: None })
        };
        assert_eq!(hook(&ev(r#""hookEventName":"SessionStart""#)), report("starting", None, vec![]));
        // The prompt goes with the turn's first model call only (0, which protojson may leave out).
        assert_eq!(hook(&ev(r#""hookEventName":"PreInvocation","invocationNum":0,"initialNumSteps":2"#)), report("running", None, vec![("prompt", "fix the build")]));
        assert_eq!(hook(&ev(r#""hookEventName":"PreInvocation","initialNumSteps":2"#)), report("running", None, vec![("prompt", "fix the build")]));
        assert_eq!(hook(&ev(r#""hookEventName":"PreInvocation","invocationNum":3,"initialNumSteps":10"#)), report("running", None, vec![]));
        assert_eq!(
            hook(&ev(r#""hookEventName":"PreToolUse","stepIdx":19,"toolCall":{"id":"toolu_01","name":"run_command","args":{"Cwd":"/tmp/p","CommandLine":"npm  test"}}"#)),
            report("running", None, vec![("tool", "run_command"), ("tool_input", "npm test"), ("tool_event", "pre")])
        );
        // A tool we don't know: the first text among its arguments.
        assert_eq!(
            hook(&ev(r#""hookEventName":"PreToolUse","toolCall":{"id":"t2","name":"view_file","args":{"StartLine":1,"AbsolutePath":"/tmp/p/a.rs"}}"#)),
            report("running", None, vec![("tool", "view_file"), ("tool_input", "/tmp/p/a.rs"), ("tool_event", "pre")])
        );
        assert_eq!(hook(&ev(r#""hookEventName":"PreToolUse","toolCall":{"id":"t3","name":"list_things"}"#)), report("running", None, vec![("tool", "list_things"), ("tool_event", "pre")]));
        assert_eq!(
            hook(&ev(r#""hookEventName":"PostToolUse","stepIdx":5,"toolCall":{"id":"toolu_01","name":"run_command","args":{"CommandLine":"npm test"}}"#)),
            report("running", None, vec![("tool", "run_command"), ("tool_input", "npm test"), ("tool_event", "post")])
        );
        assert_eq!(
            hook(&ev(r#""hookEventName":"PostToolUse","toolCall":{"id":"toolu_01","name":"run_command","args":{"CommandLine":"npm test"}},"error":"exit\nstatus 1""#)),
            report("running", None, vec![("tool", "run_command"), ("tool_input", "npm test"), ("tool_error", "exit status 1"), ("tool_event", "fail")])
        );
        assert_eq!(hook(&ev(r#""hookEventName":"PostToolUse","toolCall":{"name":"run_command","args":{}},"error":"""#)), report("running", None, vec![("tool", "run_command"), ("tool_event", "post")]));
        // Stop, by why the loop ended. No transcript here, so a finished turn has no message.
        assert_eq!(hook(&ev(r#""hookEventName":"Stop","terminationReason":"NO_TOOL_CALL","error":"","fullyIdle":true"#)), report("done", None, vec![]));
        assert_eq!(hook(&ev(r#""hookEventName":"Stop","terminationReason":"MAX_INVOCATIONS""#)), report("done", None, vec![]));
        assert_eq!(hook(&ev(r#""hookEventName":"Stop","terminationReason":"ERROR","error":"model\nunavailable","fullyIdle":true"#)), report("error", Some("model unavailable"), vec![]));
        assert_eq!(hook(&ev(r#""hookEventName":"Stop","terminationReason":"ERROR","fullyIdle":false"#)), report("error", None, vec![]));
        assert_eq!(hook(&ev(r#""hookEventName":"Stop","terminationReason":"USER_CANCELED","fullyIdle":true"#)), report("done", None, vec![]));
        // Background tasks still going: not done yet.
        assert_eq!(hook(&ev(r#""hookEventName":"Stop","terminationReason":"NO_TOOL_CALL","fullyIdle":false"#)), report("running", None, vec![]));
        assert_eq!(hook(&ev(r#""hookEventName":"Stop","terminationReason":"USER_CANCELED","fullyIdle":false"#)), report("running", None, vec![]));

        // A finished turn's reply comes from the transcript: message, tail and full reply.
        let dir = tempfile::tempdir().unwrap();
        let transcript = dir.path().join("transcript.jsonl");
        let stop = |reply: &str| {
            let lines = [json!({"type": "USER_INPUT", "content": "hi"}), json!({"type": "PLANNER_RESPONSE", "content": reply})];
            std::fs::write(&transcript, lines.iter().map(|l| format!("{l}\n")).collect::<String>()).unwrap();
            let payload = json!({"hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL", "fullyIdle": true, "conversationId": id, "transcriptPath": transcript});
            antigravity_hook(&payload).unwrap()
        };
        let short = stop("Done.\n\n- one");
        assert_eq!((short.state, short.message.as_deref()), ("done", Some("Done. - one")));
        assert_eq!(short.extra, vec![("full_reply", "Done.\n\n- one".to_string())]);
        let long = stop(&format!("{}Push it?", "word ".repeat(200)));
        assert_eq!(long.message.unwrap().chars().count(), RESULT_MAX);
        assert!(long.extra[0].0 == "tail" && long.extra[0].1.ends_with("Push it?"));
        assert_eq!(long.extra[1].0, "full_reply");
        // An error or a cancel never reads it.
        let canceled = antigravity_hook(&json!({"hookEventName": "Stop", "terminationReason": "USER_CANCELED", "conversationId": id, "transcriptPath": transcript})).unwrap();
        assert_eq!((canceled.state, canceled.message, canceled.extra), ("done", None, vec![]));

        // The session is the root conversation; a subagent (another root) reports nothing.
        assert_eq!(hook(&format!(r#"{{"hookEventName":"SessionStart","conversationId":"{id}","rootConversationId":"{id}"}}"#)), report("starting", None, vec![]));
        for event in ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"] {
            assert_eq!(hook(&format!(r#"{{"hookEventName":"{event}","conversationId":"sub-1","rootConversationId":"{id}","terminationReason":"NO_TOOL_CALL"}}"#)), None, "{event}");
        }
        // An id clothod won't type is no session, but the state still reports.
        let unsafe_id = hook(r#"{"hookEventName":"SessionStart","conversationId":"--resume x"}"#).unwrap();
        assert_eq!((unsafe_id.state, unsafe_id.session), ("starting", None));
        assert_eq!(hook(r#"{"hookEventName":"SessionStart"}"#).unwrap().session, None);
        // Events that say nothing about the agent's state.
        for quiet in ["PostInvocation", "SessionEnd", "Notification", ""] {
            assert_eq!(hook(&ev(&format!(r#""hookEventName":"{quiet}""#))), None, "{quiet}");
        }
        assert_eq!(hook("{}"), None);
    }

    /// `ask_question`: its PreToolUse carries the questions and the call's id; nothing else does.
    #[test]
    fn antigravity_hook_questions() {
        let hook = |j: &str| antigravity_hook(&serde_json::from_str(j).unwrap()).unwrap();
        let labels = |q: &AgentQuestion| q.options.iter().map(|o| o.label.clone()).collect::<Vec<_>>();

        let single = hook(include_str!("../tests/fixtures/antigravity/pre_ask_single.json"));
        assert_eq!(single.state, "running");
        assert_eq!(single.extra, vec![("tool", "ask_question".to_string()), ("tool_input", "Which database should the notes app use?".to_string()), ("tool_event", "pre".to_string())]);
        assert_eq!(single.questions.len(), 1);
        assert_eq!(single.questions[0].question, "Which database should the notes app use?");
        assert!(!single.questions[0].multi_select);
        // "(Recommended) " stays in the label, in Antigravity's order.
        assert_eq!(labels(&single.questions[0]), ["(Recommended) SQLite", "PostgreSQL", "Plain JSON files"]);
        assert_eq!(single.question, Some(json!({"id": "4502bbef-09dc-4edf-b808-60d790733f0c", "count": 1, "options": 3, "steps": [{"options": 3, "multi": false}]})));

        let multi = hook(include_str!("../tests/fixtures/antigravity/pre_ask_multi.json"));
        assert_eq!(multi.questions.len(), 1);
        assert!(multi.questions[0].multi_select);
        assert_eq!(multi.question, Some(json!({"id": "eb197ee7-8110-4097-9467-d54758c87653", "count": 1, "options": 4, "steps": [{"options": 4, "multi": true}]})));

        let three = hook(include_str!("../tests/fixtures/antigravity/pre_ask_three.json"));
        assert_eq!(three.questions.len(), 3);
        let step = |options: usize, multi: bool| json!({"options": options, "multi": multi});
        assert_eq!(three.question, Some(json!({"id": "c81004e8-39e7-41a5-b7bf-a81300eb7a13", "count": 3, "options": 3, "steps": [step(3, false), step(2, false), step(2, false)]})));

        // Several questions: `steps` has each one's own option count and kind, in order.
        let two = hook(include_str!("../tests/fixtures/antigravity/pre_ask_two.json"));
        assert_eq!(two.questions.len(), 2);
        assert_eq!(two.question, Some(json!({"id": "b8b43c6e-af81-44f4-8a47-651693cb3ebe", "count": 2, "options": 3, "steps": [step(3, false), step(2, false)]})));
        // One to pick from, then one to tick several of.
        let user = hook(include_str!("../tests/fixtures/antigravity/pre_ask_user.json"));
        assert_eq!(user.extra[1], ("tool_input", "What editor theme do you prefer?".to_string()));
        assert_eq!(user.questions.iter().map(|q| q.multi_select).collect::<Vec<_>>(), [false, true]);
        assert_eq!(labels(&user.questions[0]), ["(Recommended) Dark", "Light", "High contrast"]);
        assert_eq!(labels(&user.questions[1]), ["Rust", "Swift", "Go", "Python"]);
        assert_eq!(user.question, Some(json!({"id": "cd497527-e640-477f-904b-3d0e9842ba33", "count": 2, "options": 3, "steps": [step(3, false), step(4, true)]})));
        let four = hook(include_str!("../tests/fixtures/antigravity/pre_ask_four.json"));
        assert_eq!(four.questions.len(), 4);
        assert_eq!(four.question, Some(json!({"id": "3cb9cab5-12f6-4044-90b0-24e18cfd1f51", "count": 4, "options": 3, "steps": [step(3, false), step(3, true), step(2, false), step(4, true)]})));

        // The answer's event sends neither, picked or skipped: that clears them in the daemon.
        for post in [
            include_str!("../tests/fixtures/antigravity/post_ask_picked.json"),
            include_str!("../tests/fixtures/antigravity/post_ask_skipped.json"),
            include_str!("../tests/fixtures/antigravity/post_ask_user.json"),
        ] {
            let r = hook(post);
            assert_eq!((r.state, r.questions, r.question), ("running", vec![], None));
            assert_eq!(r.extra.last(), Some(&("tool_event", "post".to_string())));
        }

        let pre = |call: Value| antigravity_hook(&json!({"hookEventName": "PreToolUse", "conversationId": "c1", "toolCall": call})).unwrap();
        let ask = |id: Value, questions: Value| pre(json!({"id": id, "name": "ask_question", "args": {"questions": questions}}));
        let one = |n: usize| json!([{"question": "Which?", "options": (1..=n).map(|i| format!("Option {i}")).collect::<Vec<_>>()}]);
        // The lists are cut to agent.report's caps; `question` says what the picker really holds.
        let eleven = ask(json!("t1"), one(11));
        assert_eq!(eleven.questions[0].options.len(), MAX_QUESTION_OPTIONS);
        assert_eq!(eleven.question, Some(json!({"id": "t1", "count": 1, "options": 11, "steps": [step(11, false)]})));
        let many = ask(json!("t1"), json!((1..=6).map(|i| json!({"question": format!("Q{i}?"), "options": ["a", "b"]})).collect::<Vec<_>>()));
        assert_eq!(many.questions.len(), MAX_QUESTIONS);
        assert_eq!(many.question, Some(json!({"id": "t1", "count": 6, "options": 2, "steps": vec![step(2, false); 6]})));
        let no_options = ask(json!("t1"), json!([{"question": "Why?"}]));
        assert_eq!((no_options.questions.len(), no_options.question), (1, Some(json!({"id": "t1", "count": 1, "options": 0, "steps": [step(0, false)]}))));
        // `multi` is read under the names the listed question's is, and `options` under both of its.
        let kinds = ask(json!("t1"), json!([{"question": "A?", "choices": ["a", "b"], "multiSelect": true}, {"question": "B?", "options": ["a"], "multi_select": true}, {"question": "C?", "options": ["a"], "is_multi_select": "yes"}]));
        assert_eq!(kinds.question, Some(json!({"id": "t1", "count": 3, "options": 2, "steps": [step(2, true), step(1, true), step(1, false)]})));
        // Up to 16 questions have their steps; a longer call has none (its first question only).
        let long = |n: usize| ask(json!("t1"), json!((1..=n).map(|i| json!({"question": format!("Q{i}?"), "options": ["a", "b", "c"]})).collect::<Vec<_>>())).question;
        assert_eq!(long(16), Some(json!({"id": "t1", "count": 16, "options": 3, "steps": vec![step(3, false); 16]})));
        assert_eq!(long(17), Some(json!({"id": "t1", "count": 17, "options": 3})));
        // A bad or missing id: the questions go out for viewing, with no `question`.
        for bad in [json!(""), json!("a b"), json!("id;rm"), json!("x".repeat(65)), json!("caf\u{e9}"), json!(7), Value::Null] {
            let r = ask(bad.clone(), one(3));
            assert_eq!((r.questions.len(), r.question), (1, None), "{bad}");
        }
        assert!(ask(json!("x".repeat(64)), one(3)).question.is_some());
        assert!(ask(json!("A-z_09"), one(3)).question.is_some());
        // A dropped question or option would shift the picker's numbers: view-only.
        assert_eq!(ask(json!("t1"), json!([{"question": "Which?", "options": ["a", "", "c"]}])).question, None);
        // Past the cap too: of 8 options the 2nd is empty, and 6 usable ones are still listed.
        // Button 2 would be the picker's line 3.
        let shifted = ask(json!("t1"), json!([{"question": "Which?", "options": ["a", "", "c", "d", "e", "f", "g", "h"]}]));
        assert_eq!(labels(&shifted.questions[0]), ["a", "c", "d", "e", "f", "g"]);
        assert_eq!(shifted.question, None);
        // So is one unusable past the 6 that are listed, and an option that is no label at all.
        assert_eq!(ask(json!("t1"), json!([{"question": "Which?", "options": ["a", "b", "c", "d", "e", "f", "g", " "]}])).question, None);
        assert_eq!(ask(json!("t1"), json!([{"question": "Which?", "options": ["a", {"description": "no label"}, 3]}])).question, None);
        assert_eq!(ask(json!("t1"), json!([{"question": "Which?", "options": ["a", "b", "c", "d", "e", "f", "g", "h"]}])).question, Some(json!({"id": "t1", "count": 1, "options": 8, "steps": [step(8, false)]})));
        // An unusable option in a later question shifts that question's numbers: view-only too.
        let second = |options: Value| ask(json!("t1"), json!([{"question": "First?", "options": ["a", "b"]}, {"question": "Second?", "options": options}]));
        assert_eq!(second(json!(["a", "", "c"])).question, None);
        assert_eq!(second(json!(["a", {"description": "no label"}])).question, None);
        assert_eq!(second(json!(["a", "b", "c", "d", "e", "f", "g", " "])).question, None);
        assert_eq!(second(json!(["a", "b", "c"])).question, Some(json!({"id": "t1", "count": 2, "options": 2, "steps": [step(2, false), step(3, false)]})));
        // A question past the 4 listed that is unusable: view-only as well.
        let mut five: Vec<Value> = (1..=5).map(|i| json!({"question": format!("Q{i}?"), "options": ["a"]})).collect();
        five[4] = json!({"options": ["a"]});
        assert_eq!(ask(json!("t1"), json!(five)).question, None);
        let dropped = ask(json!("t1"), json!([{"options": ["a"]}, {"question": "Second?", "options": ["b"]}]));
        assert_eq!((dropped.questions.len(), dropped.question), (1, None));
        // Nothing to ask is nothing sent.
        let empty = ask(json!("t1"), json!([]));
        assert_eq!((empty.questions, empty.question), (vec![], None));
        // Only `ask_question` is read for questions.
        let other = pre(json!({"id": "t1", "name": "run_command", "args": {"CommandLine": "ls", "questions": [{"question": "Which?", "options": ["a"]}]}}));
        assert_eq!((other.questions, other.question), (vec![], None));
    }

    /// The report for an Antigravity question: `questions` and `question`, never `choices` (the
    /// apps would type a choice's label and Enter, which picks the highlighted option).
    #[test]
    fn antigravity_report_params_never_hold_choices() {
        let params = |j: &str| {
            let v: Value = serde_json::from_str(j).unwrap();
            report_params(&strings(&["--antigravity-hook"]), Some("7".into()), 1.0, || Some(v)).unwrap().unwrap()
        };
        for fixture in [
            include_str!("../tests/fixtures/antigravity/pre_ask_single.json"),
            include_str!("../tests/fixtures/antigravity/pre_ask_multi.json"),
            include_str!("../tests/fixtures/antigravity/pre_ask_three.json"),
            include_str!("../tests/fixtures/antigravity/pre_ask_two.json"),
            include_str!("../tests/fixtures/antigravity/pre_ask_user.json"),
            include_str!("../tests/fixtures/antigravity/pre_ask_four.json"),
        ] {
            let (p, by_hand) = params(fixture);
            assert!(!by_hand);
            assert_eq!((&p["kind"], &p["state"], &p["pane"]), (&json!("antigravity"), &json!("running"), &json!(7)));
            assert!(p.get("choices").is_none(), "{p}");
            assert!(p["questions"].as_array().is_some_and(|q| !q.is_empty()), "{p}");
            assert!(p["question"]["id"].is_string(), "{p}");
        }
        let (single, _) = params(include_str!("../tests/fixtures/antigravity/pre_ask_single.json"));
        assert_eq!(single["question"], json!({"id": "4502bbef-09dc-4edf-b808-60d790733f0c", "count": 1, "options": 3, "steps": [{"options": 3, "multi": false}]}));
        let (user, _) = params(include_str!("../tests/fixtures/antigravity/pre_ask_user.json"));
        assert_eq!(user["question"], json!({"id": "cd497527-e640-477f-904b-3d0e9842ba33", "count": 2, "options": 3, "steps": [{"options": 3, "multi": false}, {"options": 4, "multi": true}]}));
        assert_eq!(user["questions"][1]["multi_select"], json!(true));
        assert_eq!(single["questions"][0]["options"][0], json!({"label": "(Recommended) SQLite"}));
        let (multi, _) = params(include_str!("../tests/fixtures/antigravity/pre_ask_multi.json"));
        assert_eq!(multi["questions"][0]["multi_select"], json!(true));
        for fixture in [
            include_str!("../tests/fixtures/antigravity/post_ask_picked.json"),
            include_str!("../tests/fixtures/antigravity/post_ask_skipped.json"),
            include_str!("../tests/fixtures/antigravity/post_ask_user.json"),
        ] {
            let (p, _) = params(fixture);
            assert!(p.get("choices").is_none() && p.get("questions").is_none() && p.get("question").is_none(), "{p}");
        }
        // No hook input, or an event that reports nothing: nothing to send.
        assert_eq!(report_params(&strings(&["--antigravity-hook"]), Some("7".into()), 1.0, || None), Ok(None));
        assert_eq!(report_params(&strings(&["--antigravity-hook"]), Some("7".into()), 1.0, || Some(json!({"hookEventName": "PostInvocation"}))), Ok(None));
    }

    /// A hook's `starting` is marked as the agent's session start (`session_start`), in every
    /// hook form; a `--state starting` (a script's, a person's) is not, and nor is any other
    /// state.
    #[test]
    fn a_hooks_starting_is_marked_as_a_session_start() {
        let sent = |args: &[&str], stdin: Option<Value>| report_params(&strings(args), Some("7".into()), 1.0, || stdin).unwrap();
        let marked = |args: &[&str], stdin: Option<Value>| {
            let (p, by_hand) = sent(args, stdin).unwrap();
            assert_eq!(p["state"], "starting", "{args:?}: {p}");
            (p.get("session_start").cloned(), by_hand)
        };
        // Claude Code: every session start it reports (compaction is not one).
        for source in ["startup", "resume", "clear", "fork"] {
            let v = json!({"hook_event_name": "SessionStart", "source": source, "session_id": "s1"});
            assert_eq!(marked(&["--claude-hook"], Some(v)), (Some(json!(true)), false), "{source}");
        }
        assert_eq!(sent(&["--claude-hook"], Some(json!({"hook_event_name": "SessionStart", "source": "compact"}))), None);
        // Antigravity, the retired Gemini hook, and Copilot's bare word.
        assert_eq!(marked(&["--antigravity-hook"], Some(json!({"hookEventName": "SessionStart", "conversationId": "c1"}))), (Some(json!(true)), false));
        assert_eq!(marked(&["--gemini-hook"], Some(json!({"hook_event_name": "SessionStart", "source": "startup"}))), (Some(json!(true)), false));
        assert_eq!(marked(&["starting", "--agent", "copilot"], None), (Some(json!(true)), false));
        // By hand: never, whatever kind it names.
        assert_eq!(marked(&["--state", "starting"], None), (None, true));
        assert_eq!(marked(&["--state", "starting", "--kind", "claude"], None), (None, true));
        assert_eq!(marked(&["--kind", "copilot", "--state", "starting"], None), (None, true));
        // No other state is one.
        for (args, stdin) in [
            (&["running", "--agent", "copilot"][..], None),
            (&["done", "--agent", "copilot"], None),
            (&["--claude-hook"], Some(json!({"hook_event_name": "UserPromptSubmit", "prompt": "hi"}))),
            (&["--claude-hook"], Some(json!({"hook_event_name": "Stop"}))),
            (&["--antigravity-hook"], Some(json!({"hookEventName": "PreInvocation", "conversationId": "c1"}))),
            (&["--codex-notify", r#"{"type":"agent-turn-complete"}"#], None),
        ] {
            let (p, _) = sent(args, stdin).unwrap();
            assert!(p.get("session_start").is_none(), "{args:?}: {p}");
        }
    }

    #[test]
    fn antigravity_last_reply_is_this_turns_last_response() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("transcript.jsonl");
        let write = |lines: &[Value]| std::fs::write(&path, lines.iter().map(|l| format!("{l}\n")).collect::<String>()).unwrap();
        let turn_one = vec![
            json!({"type": "SYSTEM_MESSAGE", "source": "SYSTEM", "content": "rules"}),
            json!({"type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "fix it"}),
            json!({"type": "PLANNER_RESPONSE", "source": "MODEL", "tool_calls": [{"name": "run_command"}]}),
            json!({"type": "GENERIC", "source": "MODEL", "content": "ran"}),
            json!({"type": "PLANNER_RESPONSE", "source": "MODEL", "content": "Fixed the build."}),
        ];
        write(&turn_one);
        assert_eq!(antigravity_last_reply(&path).as_deref(), Some("Fixed the build."));
        // Two turns: the last turn's reply, whatever follows it in the file.
        let mut two = turn_one.clone();
        two.extend([
            json!({"type": "USER_INPUT", "content": "and the tests?"}),
            json!({"type": "PLANNER_RESPONSE", "content": "Narration before a tool.", "tool_calls": [{"name": "run_command"}]}),
            json!({"type": "GENERIC", "content": "ran"}),
            json!({"type": "PLANNER_RESPONSE", "content": "All 12 pass.\n\nShip it?"}),
            json!({"type": "CHECKPOINT", "source": "SYSTEM", "content": "saved"}),
        ]);
        write(&two);
        assert_eq!(antigravity_last_reply(&path).as_deref(), Some("All 12 pass.\n\nShip it?"));
        // A turn with no response yet never takes the turn before's.
        let mut none = two.clone();
        none.extend([json!({"type": "USER_INPUT", "content": "again"}), json!({"type": "GENERIC", "content": "working"})]);
        write(&none);
        assert_eq!(antigravity_last_reply(&path), None);
        // A last response that only called tools is no reply.
        let mut tools = two.clone();
        tools.push(json!({"type": "PLANNER_RESPONSE", "tool_calls": [{"name": "view_file"}]}));
        write(&tools);
        assert_eq!(antigravity_last_reply(&path), None);
        // What can't be read is no reply: a tail that isn't JSON, nothing, no file, a directory.
        let good = std::fs::read_to_string(&path).unwrap();
        std::fs::write(&path, format!("{good}{{ not json\n")).unwrap();
        assert_eq!(antigravity_last_reply(&path), None);
        std::fs::write(&path, "").unwrap();
        assert_eq!(antigravity_last_reply(&path), None);
        assert_eq!(antigravity_last_reply(&dir.path().join("missing.jsonl")), None);
        assert_eq!(antigravity_last_reply(dir.path()), None);
        // Only the end of a long transcript is read: the reply there is found, and the line the
        // read began inside (not JSON from where it starts) is dropped, not an error.
        let filler = json!({"type": "GENERIC", "content": "x".repeat(4096)});
        let mut big: Vec<Value> = vec![json!({"type": "USER_INPUT", "content": "go"})];
        big.extend(std::iter::repeat_n(filler, 400));
        big.push(json!({"type": "PLANNER_RESPONSE", "content": "At the end."}));
        write(&big);
        assert!(std::fs::metadata(&path).unwrap().len() > ANTIGRAVITY_TRANSCRIPT_MAX);
        assert_eq!(antigravity_last_reply(&path).as_deref(), Some("At the end."));
    }

    /// Antigravity's hooks.json: installed into a temp home, never the real one.
    #[test]
    fn antigravity_hooks_install_is_idempotent_and_keeps_other_keys() {
        let snippet = antigravity_snippet();
        // What `hooks print antigravity` shows under "clotho": flat handlers, and tool events
        // grouped under a matcher for any tool.
        assert_eq!(snippet.as_object().unwrap().keys().collect::<Vec<_>>(), ["SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"]);
        for event in ["SessionStart", "PreInvocation", "Stop"] {
            let h = &snippet[event][0];
            assert_eq!((&h["type"], &h["timeout"]), (&json!("command"), &json!(5)), "{event}");
            let command = h["command"].as_str().unwrap();
            assert!(command.contains("report --antigravity-hook; true") && command.ends_with(MARKER), "{event}: {command}");
            assert_eq!(snippet[event].as_array().unwrap().len(), 1, "{event}");
        }
        for event in ["PreToolUse", "PostToolUse"] {
            assert_eq!(snippet[event], json!([{"matcher": "*", "hooks": [snippet["Stop"][0]]}]), "{event}");
        }
        assert!(antigravity_is_ours(&snippet));

        let home = tempfile::tempdir().unwrap();
        let path = antigravity_hooks_in(home.path());
        assert_eq!(path, home.path().join(".gemini").join("config").join("hooks.json"));
        let dir = path.parent().unwrap().to_path_buf();
        let status = |p: &Path| antigravity_status(&read_json(p).unwrap());
        // A fresh home: nothing to uninstall, and install makes `.gemini/config` and the file.
        assert_eq!(status(&path), "not installed");
        assert!(uninstall_antigravity(&path).unwrap().ends_with(": not installed"));
        assert!(!dir.exists());
        assert!(install_antigravity(&path).unwrap().ends_with(": installed"));
        assert_eq!(read_json(&path).unwrap(), json!({"clotho": snippet}));
        assert_eq!(backups(&dir, "hooks.json"), 0, "there was no file to back up");
        // Ours was the only key: uninstall deletes the file (after a backup).
        assert!(uninstall_antigravity(&path).unwrap().ends_with(": uninstalled"));
        assert!(!path.exists());
        assert_eq!(backups(&dir, "hooks.json"), 1);
        for bak in std::fs::read_dir(&dir).unwrap().flatten() {
            std::fs::remove_file(bak.path()).unwrap();
        }

        // The user's own named hooks, before and after where ours goes.
        let original = r#"{
  "orca-status": {
    "enabled": true,
    "Stop": [
      {
        "type": "command",
        "command": "~/.orca/status.sh stop",
        "timeout": 2.5
      }
    ],
    "PreToolUse": [
      {
        "matcher": "run_command|view_file",
        "hooks": [
          {
            "command": "~/.orca/status.sh tool"
          }
        ]
      }
    ]
  },
  "a-disabled-one": {
    "enabled": false,
    "PreInvocation": []
  }
}
"#;
        std::fs::write(&path, original).unwrap();
        assert_eq!(status(&path), "not installed");
        assert!(install_antigravity(&path).unwrap().ends_with(": installed"));
        assert_eq!(backups(&dir, "hooks.json"), 1, "a backup of the user's file");
        let once = std::fs::read_to_string(&path).unwrap();
        assert!(once.starts_with(original.trim_end().trim_end_matches('}').trim_end()), "the user's hooks as they were, and first: {once}");
        let f = read_json(&path).unwrap();
        assert_eq!(f.as_object().unwrap().keys().collect::<Vec<_>>(), ["orca-status", "a-disabled-one", "clotho"]);
        assert_eq!(f["clotho"], snippet);
        assert_eq!(status(&path), "installed");
        assert!(install_antigravity(&path).unwrap().ends_with(": already installed"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), once, "idempotent");
        assert_eq!(backups(&dir, "hooks.json"), 1);
        // An older clothod's command is outdated; install repairs it where it is.
        std::fs::write(&path, once.replace("report --antigravity-hook", "report --antigravity-hook --old")).unwrap();
        assert_eq!(status(&path), "outdated");
        assert!(install_antigravity(&path).unwrap().ends_with(": installed"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), once);
        assert_eq!(backups(&dir, "hooks.json"), 2);
        // Uninstall takes only our key, and the file is the user's again.
        assert!(uninstall_antigravity(&path).unwrap().ends_with(": uninstalled"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), original, "uninstall restores the file");
        assert_eq!(backups(&dir, "hooks.json"), 3);
        assert!(uninstall_antigravity(&path).unwrap().ends_with(": not installed"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), original);

        // A `clotho` hook that isn't ours is refused and untouched, by install and uninstall.
        for foreign in [json!({"Stop": [{"type": "command", "command": "echo theirs"}]}), json!({}), json!("x")] {
            let theirs = format!("{}\n", serde_json::to_string_pretty(&json!({"orca-status": {}, "clotho": foreign})).unwrap());
            std::fs::write(&path, &theirs).unwrap();
            assert_eq!(status(&path), "conflict", "{foreign}");
            let err = install_antigravity(&path).unwrap_err().to_string();
            assert!(err.ends_with("is not clotho's; not touching it"), "{err}");
            assert!(uninstall_antigravity(&path).unwrap().ends_with(": not installed"));
            assert_eq!(std::fs::read_to_string(&path).unwrap(), theirs);
            // Over the RPC it is a conflict, in the error and in the status.
            assert_eq!(hooks_request_in(home.path(), false, "install", &json!({"agent": "antigravity"})).unwrap_err().code, "conflict");
            let st = agent_hook_status_json("antigravity", home.path(), false);
            assert_eq!((&st["status"], &st["installed"]), (&json!("conflict"), &json!(false)), "{st}");
            assert_eq!(std::fs::read_to_string(&path).unwrap(), theirs);
        }
        // A file that isn't what we expect is left as it is.
        std::fs::write(&path, "[1, 2]").unwrap();
        assert!(install_antigravity(&path).is_err());
        assert!(uninstall_antigravity(&path).unwrap().ends_with(": not installed"));
        std::fs::write(&path, "{ not json").unwrap();
        assert!(install_antigravity(&path).is_err() && uninstall_antigravity(&path).is_err());
        assert_eq!(agent_hook_status_json("antigravity", home.path(), false)["status"], "invalid");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{ not json");
        assert_eq!(backups(&dir, "hooks.json"), 3, "nothing refused was backed up");
    }

    /// Gemini CLI is retired, but what an older clothod installed into its settings.json (the
    /// seven entries below, as 0.1.x wrote them) can still be removed. A temp home, never the
    /// real one.
    #[test]
    fn gemini_uninstall_still_removes_clothos_entries() {
        let ours = report_command("--gemini-hook");
        let entry = |matcher: Option<&str>| {
            let mut group = Map::new();
            if let Some(m) = matcher {
                group.insert("matcher".into(), json!(m));
            }
            group.insert("hooks".into(), json!([{"name": "clotho", "type": "command", "command": ours}]));
            Value::Object(group)
        };
        let mine = json!({"hooks": [{"name": "mine", "type": "command", "command": "echo mine"}]});
        let installed = json!({
            "theme": "GitHub",
            "hooks": {
                "AfterAgent": [mine, entry(None)],
                "SessionStart": [entry(None)],
                "BeforeAgent": [entry(None)],
                "BeforeTool": [entry(Some("*"))],
                "AfterTool": [entry(Some("*"))],
                "Notification": [entry(None)],
                "SessionEnd": [entry(None)],
            },
            "model": {"name": "gemini-pro"},
        });
        assert_eq!(claude_ours(&installed).len(), 7);
        let home = tempfile::tempdir().unwrap();
        let path = gemini_settings_in(home.path());
        let dir = path.parent().unwrap();
        std::fs::create_dir_all(dir).unwrap();
        std::fs::write(&path, format!("{}\n", serde_json::to_string_pretty(&installed).unwrap())).unwrap();
        assert!(uninstall_hooks(&path).unwrap().ends_with(": uninstalled"));
        assert_eq!(backups(dir, "settings.json"), 1);
        // Only ours went: the user's hook and their other settings are as they were.
        assert_eq!(read_json(&path).unwrap(), json!({"theme": "GitHub", "hooks": {"AfterAgent": [mine]}, "model": {"name": "gemini-pro"}}));
        assert!(uninstall_hooks(&path).unwrap().ends_with(": not installed"));
        assert_eq!(backups(dir, "settings.json"), 1);

        // Print and install are refused, with where to go instead, before anything is touched.
        for action in ["print", "install"] {
            let installs = std::cell::Cell::new(0);
            let err = hooks(&strings(&[action, "gemini"]), || {
                installs.set(installs.get() + 1);
                Ok(())
            })
            .unwrap_err()
            .to_string();
            assert_eq!(err, GEMINI_RETIRED, "{action}");
            assert_eq!(installs.get(), 0, "{action}");
        }
        assert!(GEMINI_RETIRED.contains("clothod hooks install antigravity") && GEMINI_RETIRED.contains("clothod hooks uninstall gemini"));
        assert!(!HOOK_AGENT_LIST.contains(&"gemini") && !HOOK_AGENTS.contains("gemini"));
    }

    /// Copilot CLI's user-level hooks directory: our own file there, in a temp home.
    #[test]
    fn copilot_hooks_install_is_idempotent_and_uninstall_removes_only_ours() {
        let snippet = copilot_snippet();
        // What `hooks print copilot` shows.
        assert_eq!(snippet["version"], 1);
        assert_eq!(snippet["hooks"].as_object().unwrap().len(), COPILOT_EVENTS.len());
        for (event, state, matcher) in COPILOT_EVENTS {
            let hook = &snippet["hooks"][event][0];
            assert_eq!((&hook["type"], &hook["timeoutSec"]), (&json!("command"), &json!(COPILOT_TIMEOUT_S)), "{event}");
            assert_eq!(hook["matcher"].as_str(), matcher, "{event}");
            let command = hook["bash"].as_str().unwrap();
            assert!(command.contains(&format!("report {state} --agent copilot; true")) && command.ends_with(MARKER), "{event}: {command}");
            // What the command passes is the hooks' silent form, with that state and kind.
            let r = parse_report(&strings(&[state, "--agent", "copilot"])).unwrap();
            assert_eq!((r.state.as_deref(), r.kind.as_deref(), r.by_hand), (Some(state), Some("copilot"), false));
        }

        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join(".copilot").join("hooks");
        let path = dir.join("clotho.json");
        assert_eq!(copilot_status(&path), "not installed");
        assert!(uninstall_copilot(&path).unwrap().ends_with(": not installed"));
        // The user's own hook file, next to where ours goes.
        std::fs::create_dir_all(&dir).unwrap();
        let theirs = dir.join("notification-hooks.json");
        let original = "{\n  \"version\": 1,\n  \"hooks\": {\"agentStop\": [{\"type\": \"command\", \"bash\": \"echo mine\"}]}\n}\n";
        std::fs::write(&theirs, original).unwrap();
        assert!(install_copilot(&path).unwrap().ends_with(": installed"));
        let once = std::fs::read_to_string(&path).unwrap();
        assert_eq!(read_json(&path).unwrap(), snippet);
        assert!(install_copilot(&path).unwrap().ends_with(": already installed"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), once, "idempotent");
        assert_eq!(copilot_status(&path), "installed");
        assert_eq!(backups(&dir, "clotho.json"), 0, "nothing of the user's was replaced");
        // An older clothod's file is outdated; install backs it up and replaces it.
        std::fs::write(&path, once.replace("--agent copilot", "--agent copilot --old")).unwrap();
        assert_eq!(copilot_status(&path), "outdated");
        assert!(install_copilot(&path).unwrap().ends_with(": installed"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), once);
        assert_eq!(backups(&dir, "clotho.json"), 1);
        assert!(uninstall_copilot(&path).unwrap().ends_with(": uninstalled"));
        assert!(!path.exists());
        assert_eq!(copilot_status(&path), "not installed");
        assert_eq!(std::fs::read_to_string(&theirs).unwrap(), original, "the user's hook file untouched");
        // A file of our name that isn't ours is never written over or removed.
        std::fs::write(&path, original).unwrap();
        assert_eq!(copilot_status(&path), "not installed");
        assert!(install_copilot(&path).is_err());
        assert!(uninstall_copilot(&path).unwrap().ends_with(": not installed"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
    }

    /// Removing ours leaves what the user had as it was, empty lists included, for a Claude
    /// Code with `Interrupt` and one without.
    #[test]
    fn removing_our_hooks_keeps_what_the_user_left_empty() {
        for v in [NEW_CLAUDE, OLD_CLAUDE] {
            with_claude_version(v, || {
                let mut s = json!({"hooks": {"Stop": [], "PreToolUse": [{"matcher": "*", "hooks": []}], "disabled": ["x"]}, "model": "opus"});
                let before = s.clone();
                assert!(!claude_remove(&mut s));
                assert_eq!(s, before);
                let snippet = claude_install(&json!({})).0;
                assert_eq!(snippet["hooks"].get("Interrupt").is_some(), v == NEW_CLAUDE, "{v:?}: {snippet}");
                for (event, groups) in snippet["hooks"].as_object().unwrap() {
                    let list = s["hooks"].as_object_mut().unwrap().entry(event.clone()).or_insert_with(|| json!([]));
                    list.as_array_mut().unwrap().extend(groups.as_array().unwrap().iter().cloned());
                }
                assert_eq!(claude_status(&s), "installed", "{v:?}");
                assert!(claude_remove(&mut s));
                assert_eq!(s["hooks"]["PreToolUse"], before["hooks"]["PreToolUse"]);
                assert_eq!(s["hooks"]["disabled"], json!(["x"]));
                assert_eq!(s["hooks"].as_object().unwrap().len(), 2, "`Stop` held only ours after install, so it goes: {s}");
            });
        }
    }

    /// Unit tests never look for the host's Claude Code: without a version given, reaching the
    /// detection fails the test instead of reading the real `~/.local/bin/claude` or running it.
    #[test]
    fn unit_tests_never_detect_the_hosts_claude_code() {
        assert!(std::panic::catch_unwind(claude_code_version).is_err());
        assert_eq!(with_claude_version(OLD_CLAUDE, claude_code_version), OLD_CLAUDE);
        assert_eq!(with_claude_version(None, claude_code_version), None);
        // Nested: the outer one is back after the inner.
        with_claude_version(NEW_CLAUDE, || {
            assert_eq!(with_claude_version(OLD_CLAUDE, claude_code_version), OLD_CLAUDE);
            assert_eq!(claude_code_version(), NEW_CLAUDE);
        });
        assert!(std::panic::catch_unwind(claude_code_version).is_err());
    }

    /// The Claude Code versions on the three machines when `Interrupt` came in (2.1.335).
    const OLD_CLAUDE: Option<(u32, u32, u32)> = Some((2, 1, 317));
    const NEW_CLAUDE: Option<(u32, u32, u32)> = Some((2, 1, 347));

    #[test]
    fn claude_versions_parse_from_the_version_line_or_the_binarys_name() {
        assert_eq!(parse_claude_version("2.1.347 (Claude Code)"), Some((2, 1, 347)));
        assert_eq!(parse_claude_version("2.1.317"), Some((2, 1, 317)));
        assert_eq!(parse_claude_version("2.1.317\n"), Some((2, 1, 317)));
        for bad in ["2.1", "abc", "", "2.1.3.4", "2.1.x", "2..1", "v2.1.3", "2.1.347-beta", "-1.2.3", "99999999999.1.1"] {
            assert_eq!(parse_claude_version(bad), None, "{bad:?}");
        }
        // The variable decides when it is set, and nothing is looked for then: an `X.Y.Z` is
        // that version, anything else is unknown.
        let never = || -> Option<(u32, u32, u32)> { panic!("looked for claude with the variable set") };
        assert_eq!(claude_code_version_with(Some("2.1.340".into()), never), Some((2, 1, 340)));
        assert_eq!(claude_code_version_with(Some("2.1.317 (Claude Code)".into()), never), Some((2, 1, 317)));
        assert_eq!(claude_code_version_with(Some("unknown".into()), never), None);
        assert_eq!(claude_code_version_with(Some("".into()), never), None);
        assert_eq!(claude_code_version_with(None, || Some((9, 9, 9))), Some((9, 9, 9)));
        assert_eq!(claude_code_version_with(None, || None), None);
    }

    /// `Interrupt` only for a Claude Code that knows it: an older one shows a Settings Warning
    /// dialog on every start for an event it doesn't know. `StopFailure` (2.1.78) always.
    #[test]
    fn claude_snippet_holds_interrupt_only_for_a_claude_code_that_knows_it() {
        let events = |v| claude_snippet_for(v)["hooks"].as_object().unwrap().keys().cloned().collect::<Vec<_>>();
        for v in [Some((2, 1, 335)), Some((2, 1, 400)), NEW_CLAUDE, Some((3, 0, 0))] {
            let e = events(v);
            assert_eq!(e.len(), 11, "{v:?}: {e:?}");
            assert!(e.contains(&"Interrupt".into()) && e.contains(&"StopFailure".into()), "{v:?}: {e:?}");
            assert_eq!((claude_interrupt_note(v, false), claude_interrupt_note(v, true)), (None, None), "{v:?}");
        }
        for v in [Some((2, 1, 334)), OLD_CLAUDE, Some((1, 9, 999)), None] {
            let e = events(v);
            assert_eq!(e.len(), 10, "{v:?}: {e:?}");
            assert!(!e.contains(&"Interrupt".into()) && e.contains(&"StopFailure".into()), "{v:?}: {e:?}");
        }
        for had in [false, true] {
            assert_eq!(
                claude_interrupt_note(OLD_CLAUDE, had).as_deref(),
                Some("Interrupt left out: Claude Code 2.1.317 is older than 2.1.335; run this again after updating it")
            );
        }
        assert_eq!(claude_interrupt_note(None, false).as_deref(), Some("Interrupt left out: Claude Code's version was not found"));
        assert_eq!(claude_interrupt_note(None, true).as_deref(), Some("Interrupt kept as it was: Claude Code's version was not found"));
        // The new entries are ours like the rest: the report command, marked, no matcher.
        let snippet = claude_snippet_for(NEW_CLAUDE);
        for event in ["StopFailure", "Interrupt"] {
            let groups = snippet["hooks"][event].as_array().unwrap();
            assert_eq!(groups.len(), 1, "{event}");
            assert!(groups[0].get("matcher").is_none(), "{event}");
            let hook = &groups[0]["hooks"][0];
            assert_eq!((&hook["type"], &hook["command"]), (&json!("command"), &json!(report_command("--claude-hook"))), "{event}");
            assert!(is_ours(hook) && hook["command"].as_str().unwrap().contains("report --claude-hook"), "{event}");
        }
    }

    /// Our entries in `snippet` without `drop`'s events: what an older install holds.
    fn without_events(snippet: &Value, drop: &[&str]) -> Value {
        let mut s = snippet.clone();
        for e in drop {
            s["hooks"].as_object_mut().unwrap().shift_remove(*e);
        }
        s
    }

    #[test]
    fn claude_status_reads_a_set_for_another_version_as_outdated() {
        let new = claude_snippet_for(NEW_CLAUDE);
        let old = claude_snippet_for(OLD_CLAUDE);
        // What clothod installed before these two events: 9 of them.
        let nine = without_events(&new, &["StopFailure", "Interrupt"]);
        assert_eq!(nine["hooks"].as_object().unwrap().len(), 9);
        assert_eq!(hooks_status(&nine, &new), "outdated");
        assert_eq!(hooks_status(&nine, &old), "outdated");
        // `Interrupt` on a Claude Code too old for it: install takes it out.
        assert_eq!(hooks_status(&new, &old), "outdated");
        // And the other way: Claude Code updated since.
        assert_eq!(hooks_status(&old, &new), "outdated");
        assert_eq!(hooks_status(&new, &new), "installed");
        assert_eq!(hooks_status(&old, &old), "installed");
        assert_eq!(hooks_status(&json!({}), &new), "not installed");
    }

    /// A version that can't be found decides nothing about `Interrupt`: status reads our set
    /// with it or without it as installed, and install keeps it exactly when ours has it, so a
    /// process that finds the version and one that doesn't never undo each other's install.
    /// A known version adds or removes it.
    #[test]
    fn an_unknown_claude_version_keeps_interrupt_as_it_is() {
        let (new, old) = (claude_snippet_for(NEW_CLAUDE), claude_snippet_for(OLD_CLAUDE));
        let status = |s: &Value, v| hooks_status(s, &claude_install_for(s, v).0);
        assert_eq!((status(&new, None), status(&old, None)), ("installed", "installed"));
        assert_eq!(claude_install_for(&new, None), (new.clone(), Some("Interrupt kept as it was: Claude Code's version was not found".into())));
        assert_eq!(claude_install_for(&old, None), (old.clone(), Some("Interrupt left out: Claude Code's version was not found".into())));
        assert_eq!(claude_install_for(&json!({}), None).0, old, "nothing there: left out");
        // Known versions still decide, whatever is there.
        assert_eq!((status(&new, OLD_CLAUDE), status(&old, NEW_CLAUDE)), ("outdated", "outdated"));
        assert_eq!((claude_install_for(&new, OLD_CLAUDE).0, claude_install_for(&old, NEW_CLAUDE).0), (old.clone(), new.clone()));
        // Ours with an older command is still outdated, and install refreshes its Interrupt.
        let stale = serde_json::from_str::<Value>(&new.to_string().replace("report --claude-hook", "report --claude-hook --old")).unwrap();
        assert_eq!(status(&stale, None), "outdated");
        assert_eq!(claude_install_for(&stale, None).0, new);
        // Only our own Interrupt counts: the user's is not ours to keep or add beside.
        let mut users = without_events(&new, &["Interrupt"]);
        users["hooks"]["Interrupt"] = json!([{"hooks": [{"type": "command", "command": "echo mine"}]}]);
        assert_eq!(claude_install_for(&users, None).0, old);
        assert_eq!(status(&users, None), "installed");
    }

    #[test]
    fn claude_install_adds_and_drops_interrupt_and_keeps_the_users_own() {
        let home = tempfile::tempdir().unwrap();
        let path = claude_settings_in(home.path());
        let dir = path.parent().unwrap();
        std::fs::create_dir_all(dir).unwrap();
        let (new, old) = (claude_snippet_for(NEW_CLAUDE), claude_snippet_for(OLD_CLAUDE));
        let mine = |what: &str| json!({"hooks": [{"type": "command", "command": format!("echo {what}")}]});
        let users = json!({"model": "opus", "hooks": {"Interrupt": [mine("interrupt")], "StopFailure": [mine("failure")]}});
        let write = |v: &Value| std::fs::write(&path, format!("{}\n", serde_json::to_string_pretty(v).unwrap())).unwrap();
        let read = || read_json(&path).unwrap();
        let ours = |s: &Value, event: &str| s["hooks"][event].as_array().map_or(0, |g| g.iter().filter(|g| g["hooks"].as_array().unwrap().iter().any(is_ours)).count());
        let install = |snippet: &Value, note: Option<&str>| install_hooks_detail(&path, |_| (snippet.clone(), note.map(String::from))).unwrap();

        // A fresh install beside the user's own Interrupt and StopFailure hooks.
        write(&users);
        let (msg, changed, bak) = install(&new, None);
        assert!(changed && bak.is_some() && msg == format!("{}: installed", path.display()), "{msg}");
        let s = read();
        for (event, what) in [("Interrupt", "interrupt"), ("StopFailure", "failure")] {
            assert_eq!(s["hooks"][event][0], mine(what), "{event}: the user's stays first");
            assert_eq!(ours(&s, event), 1, "{event}");
        }
        assert_eq!(s["model"], "opus");
        assert_eq!(hooks_status(&s, &new), "installed");
        // Again: nothing to do, and the note (when there is one) says what was left out.
        let (msg, changed, _) = install(&new, None);
        assert!(!changed && msg.ends_with(": already installed"), "{msg}");
        let note = claude_interrupt_note(OLD_CLAUDE, false).unwrap();
        assert_eq!(backups(dir, "settings.json"), 1);

        // An older clothod's 9 events, upgraded: the two new ones come in.
        let mut nine = users.clone();
        for (event, groups) in without_events(&new, &["StopFailure", "Interrupt"])["hooks"].as_object().unwrap() {
            let list = nine["hooks"].as_object_mut().unwrap().entry(event.clone()).or_insert_with(|| json!([]));
            list.as_array_mut().unwrap().extend(groups.as_array().unwrap().iter().cloned());
        }
        write(&nine);
        assert_eq!((ours(&read(), "Interrupt"), ours(&read(), "StopFailure")), (0, 0));
        let (msg, changed, _) = install(&new, None);
        assert!(changed && msg.ends_with(": installed"), "{msg}");
        assert_eq!((ours(&read(), "Interrupt"), ours(&read(), "StopFailure")), (1, 1));
        assert_eq!(claude_ours(&read()), claude_ours(&new));

        // An install for 2.1.347 on a Claude Code that is 2.1.317: ours goes from Interrupt,
        // the user's stays, StopFailure is kept, and the message says why.
        let (msg, changed, _) = install(&old, Some(&note));
        assert_eq!((msg, changed), (format!("{}: installed ({note})", path.display()), true));
        let s = read();
        assert_eq!(s["hooks"]["Interrupt"], json!([mine("interrupt")]));
        assert_eq!(ours(&s, "StopFailure"), 1);
        assert_eq!(hooks_status(&s, &old), "installed");
        let (msg, changed, _) = install(&old, Some(&note));
        assert_eq!((msg, changed), (format!("{}: already installed ({note})", path.display()), false));

        // Uninstall takes every one of ours, the new events' too, and leaves the user's.
        install(&new, None);
        assert!(uninstall_hooks(&path).unwrap().ends_with(": uninstalled"));
        assert_eq!(read(), users);
    }

    /// `Interrupt` (Claude Code 2.1.335+) and `StopFailure` as `clothod report --claude-hook`
    /// sends them.
    #[test]
    fn claude_interrupt_and_stop_failure_reports() {
        let sent = |v: Value| report_params(&strings(&["--claude-hook"]), Some("7".into()), 1765000000.25, || Some(v)).unwrap().unwrap().0;
        assert_eq!(claude_hook_state(&json!({"hook_event_name": "Interrupt", "source": "user"})), Some("done"));
        assert_eq!(claude_hook_state(&json!({"hook_event_name": "StopFailure", "error": "rate_limit"})), Some("error"));
        let silent = |p: &Value| ["message", "tail", "full_reply"].iter().all(|k| p.get(*k).is_none());

        // The user's own stop, another session's, or a source this build doesn't know: a quiet
        // `done`, whatever the reason. A `message` in the payload says nothing either.
        for source in [Some("user"), Some("session"), None, Some("some_future_source")] {
            for reason in [Some("stop"), Some("permission_denied"), Some("rewind"), Some("other"), None] {
                let mut v = json!({"hook_event_name": "Interrupt", "session_id": "s1", "message": "from the payload"});
                if let Some(s) = source {
                    v["source"] = json!(s);
                }
                if let Some(r) = reason {
                    v["reason"] = json!(r);
                }
                let p = sent(v);
                let what = format!("{source:?}/{reason:?}: {p}");
                assert_eq!((&p["state"], &p["kind"], &p["session"]), (&json!("done"), &json!("claude"), &json!("s1")), "{what}");
                assert_eq!((&p["interrupted"], &p["needs_user"], &p["retire"]), (&json!(true), &json!(false), &json!("all")), "{what}");
                assert_eq!(p["at"].as_f64(), Some(1765000000.25), "{what}");
                assert!(silent(&p), "{what}");
            }
        }
        // Stopped by a hook, a plugin, a permission check or a service: the user is told.
        for (reason, message) in [
            (Some("stop"), "Claude Code stopped this turn"),
            (None, "Claude Code stopped this turn"),
            (Some("permission_denied"), "Claude Code stopped this turn (permission denied)"),
            (Some("rewind"), "Claude Code stopped this turn (rewind)"),
            (Some("other"), "Claude Code stopped this turn (other)"),
            (Some("something_new"), "Claude Code stopped this turn (other)"),
        ] {
            let mut v = json!({"hook_event_name": "Interrupt", "source": "system"});
            if let Some(r) = reason {
                v["reason"] = json!(r);
            }
            let p = sent(v);
            assert_eq!((&p["state"], &p["interrupted"], &p["needs_user"], &p["retire"]), (&json!("done"), &json!(true), &json!(true), &json!("all")), "{reason:?}: {p}");
            assert_eq!(p["message"], message, "{reason:?}");
            assert!(p["at"].is_f64() && p.get("tail").is_none() && p.get("full_reply").is_none(), "{reason:?}: {p}");
        }
        // A plain Stop is not an interrupt, and has `at` as every Claude hook report does.
        let p = sent(json!({"hook_event_name": "Stop", "last_assistant_message": "ok"}));
        assert!(p.get("interrupted").is_none() && p.get("needs_user").is_none(), "{p}");
        for event in ["Stop", "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "Notification", "SessionEnd", "StopFailure"] {
            let p = sent(json!({"hook_event_name": event, "tool_name": "Bash", "tool_input": {"command": "ls"}, "is_interrupt": true, "message": "Claude needs your permission to use Bash"}));
            assert_eq!(p["at"].as_f64(), Some(1765000000.25), "{event}: {p}");
            assert!(p.get("interrupted").is_none(), "{event}: {p}");
        }

        // StopFailure: an error, with what Claude last said, else the details, else the type.
        let failed = |v: Value| {
            let p = sent(v);
            assert_eq!((&p["state"], &p["retire"]), (&json!("error"), &json!("all")), "{p}");
            assert!(p.get("interrupted").is_none() && p["at"].is_f64() && p.get("needs_user").is_none(), "{p}");
            p["message"].as_str().unwrap().to_string()
        };
        let base = json!({"hook_event_name": "StopFailure", "error": "rate_limit", "error_details": "429 Too Many Requests", "last_assistant_message": "API Error: Rate limited"});
        assert_eq!(failed(base.clone()), "API Error: Rate limited");
        assert_eq!(failed(json!({"hook_event_name": "StopFailure", "error": "rate_limit", "error_details": "429 Too Many Requests"})), "429 Too Many Requests");
        assert_eq!(failed(json!({"hook_event_name": "StopFailure", "error": "rate_limit", "last_assistant_message": "  "})), "API error: rate_limit");
        assert_eq!(failed(json!({"hook_event_name": "StopFailure"})), "API error");
        let long = format!("{}\n\x1b[31m{}", "a".repeat(500), "b".repeat(500));
        let mut v = base.clone();
        v["last_assistant_message"] = json!(long);
        let m = failed(v);
        assert!(m.chars().count() <= RESULT_MAX && !m.chars().any(char::is_control), "{m:?}");
        let mut v = base;
        v["last_assistant_message"] = json!(format!("{}\n\x1b[31mb", "a".repeat(100)));
        assert_eq!(failed(v), format!("{} [31mb", "a".repeat(100)), "on one line, printable");
    }

    #[test]
    fn rich_tool_input_and_choices_extraction() {
        let ask = json!({
            "questions": [{
                "question": "Which database should we use?",
                "options": [
                    {"label": "Postgres", "description": "Relational"},
                    {"label": "SQLite"},
                    {"label": "DuckDB"},
                ]
            }]
        });
        assert_eq!(tool_input("AskUserQuestion", &ask).as_deref(), Some("Which database should we use?"));
        assert_eq!(tool_choices("AskUserQuestion", &ask), vec!["Postgres", "SQLite", "DuckDB"]);

        // Choices capped at MAX_CHOICES and control chars stripped.
        let many = json!({
            "questions": [{
                "question": "Pick one",
                "options": (0..10).map(|i| json!({"label": format!("Opt\x1b[31m {i}")})).collect::<Vec<_>>()
            }]
        });
        let choices = tool_choices("AskUserQuestion", &many);
        assert_eq!(choices.len(), MAX_CHOICES);
        assert!(choices.iter().all(|c| !c.chars().any(char::is_control)));

        // ExitPlanMode extracts plan first line / fallback.
        assert_eq!(tool_input("ExitPlanMode", &json!({"plan": "# Implement auth\nDetails..."})).as_deref(), Some("Implement auth"));
        assert_eq!(tool_input("ExitPlanMode", &json!({})).as_deref(), Some("Review and approve plan"));

        // Edit with both old_string and new_string includes (+N -M) summary.
        assert_eq!(
            tool_input("Edit", &json!({"file_path": "src/main.rs", "old_string": "a\nb", "new_string": "x\ny\nz"})).as_deref(),
            Some("src/main.rs (+3 -2)")
        );
        // Edit with only old_string stays path-only.
        assert_eq!(tool_input("Edit", &json!({"file_path": "src/main.rs", "old_string": "a"})).as_deref(), Some("src/main.rs"));
        // Write shows line count.
        assert_eq!(tool_input("Write", &json!({"file_path": "src/lib.rs", "content": "a\nb\nc\n"})).as_deref(), Some("src/lib.rs (3 lines)"));
        // MultiEdit shows edit count.
        assert_eq!(
            tool_input("MultiEdit", &json!({"file_path": "src/app.rs", "edits": [{"old_string": "a", "new_string": "b"}, {"old_string": "c", "new_string": "d"}]})).as_deref(),
            Some("src/app.rs (2 edits)")
        );
    }

    #[test]
    fn hooks_rpc_status_install_uninstall_preserves_modes_and_backups() {
        with_claude_version(NEW_CLAUDE, hooks_rpc_status_install_uninstall);
    }

    fn hooks_rpc_status_install_uninstall() {
        use std::os::unix::fs::PermissionsExt;
        let home = tempfile::tempdir().unwrap();
        let claude_path = home.path().join(".claude").join("settings.json");
        std::fs::create_dir_all(claude_path.parent().unwrap()).unwrap();
        std::fs::write(&claude_path, "{\"env\": {\"SECRET\": \"x\"}}\n").unwrap();
        std::fs::set_permissions(&claude_path, std::fs::Permissions::from_mode(0o600)).unwrap();

        let (st, mutated) = hooks_request_in(home.path(), false, "status", &json!({})).unwrap();
        assert!(!mutated);
        let agents = st["agents"].as_array().unwrap();
        assert_eq!(agents.len(), 4);
        assert!(agents.iter().all(|a| a["installed"] == false));

        assert_eq!(agents.iter().map(|a| a["agent"].as_str().unwrap()).collect::<Vec<_>>(), ["claude", "codex", "antigravity", "copilot"]);

        for a in ["claude", "codex", "antigravity", "copilot"] {
            let (r, mutated) = hooks_request_in(home.path(), false, "install", &json!({"agent": a})).unwrap();
            assert!(mutated, "{a}");
            let entry = r["agents"].as_array().unwrap().iter().find(|e| e["agent"] == a).unwrap();
            assert_eq!(entry["installed"], true, "{a}: {entry}");
            if a == "claude" {
                let bak = PathBuf::from(r["results"][0]["backup"].as_str().unwrap());
                assert!(bak.to_string_lossy().ends_with(".bak"), "{bak:?}");
                assert_eq!(std::fs::metadata(&bak).unwrap().permissions().mode() & 0o777, 0o600);
                assert_eq!(std::fs::metadata(&claude_path).unwrap().permissions().mode() & 0o777, 0o600);
            }
        }
        // Idempotent second install makes no change.
        let (_, mutated) = hooks_request_in(home.path(), false, "install", &json!({"agent": "claude"})).unwrap();
        assert!(!mutated);

        // Unknown agent is bad_request.
        assert_eq!(hooks_request_in(home.path(), false, "install", &json!({"agent": "aider"})).unwrap_err().code, "bad_request");

        // Antigravity's file went where it reads it, and other names in it are kept.
        let agy = home.path().join(".gemini").join("config").join("hooks.json");
        assert_eq!(read_json(&agy).unwrap(), json!({"clotho": antigravity_snippet()}));

        // Gemini CLI is retired: install is a bad request that says so, and nothing is written.
        let gemini_path = home.path().join(".gemini").join("settings.json");
        for params in [json!({"agent": "gemini"}), json!({"agents": ["claude", "gemini"]})] {
            let e = hooks_request_in(home.path(), false, "install", &params).unwrap_err();
            assert_eq!((e.code, e.message.as_str()), ("bad_request", GEMINI_RETIRED));
        }
        assert!(!gemini_path.exists());
        // Uninstall still takes the name, and removes what an older clothod installed.
        let old = json!({"theme": "GitHub", "hooks": {"AfterAgent": [{"hooks": [{"name": "clotho", "type": "command", "command": report_command("--gemini-hook")}]}]}});
        std::fs::write(&gemini_path, old.to_string()).unwrap();
        let (r, mutated) = hooks_request_in(home.path(), false, "uninstall", &json!({"agent": "gemini"})).unwrap();
        assert!(mutated);
        let res = &r["results"][0];
        assert_eq!((&res["agent"], &res["changed"], &res["status"]), (&json!("gemini"), &json!(true), &json!("not_installed")), "{res}");
        assert_eq!(res["file"], json!(gemini_path.to_string_lossy()));
        assert!(res["backup"].as_str().is_some_and(|b| b.ends_with(".bak")), "{res}");
        assert_eq!(read_json(&gemini_path).unwrap(), json!({"theme": "GitHub"}));
        let (r, mutated) = hooks_request_in(home.path(), false, "uninstall", &json!({"agents": ["gemini"]})).unwrap();
        assert!(!mutated);
        assert_eq!((&r["results"][0]["changed"], &r["results"][0]["status"]), (&json!(false), &json!("not_installed")));
        // It is never one of the agents, in a result or in the status.
        let (st, _) = hooks_request_in(home.path(), false, "status", &json!({})).unwrap();
        for list in [&r["agents"], &st["agents"]] {
            assert_eq!(list.as_array().unwrap().iter().map(|a| a["agent"].as_str().unwrap()).collect::<Vec<_>>(), ["claude", "codex", "antigravity", "copilot"]);
        }

        for a in ["claude", "codex", "antigravity", "copilot"] {
            let (r, mutated) = hooks_request_in(home.path(), false, "uninstall", &json!({"agent": a})).unwrap();
            assert!(mutated, "{a}");
            let entry = r["agents"].as_array().unwrap().iter().find(|e| e["agent"] == a).unwrap();
            assert_eq!(entry["installed"], false, "{a}: {entry}");
        }
        assert!(!agy.exists(), "ours was the only hook there, so the file goes");
    }

    #[test]
    fn ask_user_question_structured_extraction_and_req_kind_and_updated_input() {
        // req_kind classification
        assert_eq!(req_kind_for_tool("AskUserQuestion"), "question");
        assert_eq!(req_kind_for_tool("ExitPlanMode"), "plan");
        assert_eq!(req_kind_for_tool("EnterPlanMode"), "plan");
        assert_eq!(req_kind_for_tool("Bash"), "permission");
        assert_eq!(req_kind_for_tool("Edit"), "permission");
        assert_eq!(parse_req_kind(&json!({"req_kind": "plan"}), "Other"), "plan");
        assert_eq!(parse_req_kind(&json!({"req_kind": "bogus"}), "AskUserQuestion"), "question");
        assert_eq!(parse_req_kind(&json!({}), "ExitPlanMode"), "plan");

        // Multi-question extraction with multiSelect, header, labels + descriptions, and caps.
        let raw_input = json!({
            "questions": [
                {
                    "question": "Which database\nshould we use?",
                    "header": "Database",
                    "multiSelect": false,
                    "options": [
                        {"label": "PostgreSQL", "description": "Relational DB with JSONB"},
                        {"label": "SQLite", "description": "Embedded file database"}
                    ]
                },
                {
                    "question": "Which modules should we enable?",
                    "header": "Features",
                    "multiSelect": true,
                    "options": [
                        {"label": "Auth", "description": "OAuth2 & sessions"},
                        {"label": "Metrics", "description": "Prometheus export"},
                        {"label": "Tracing"}
                    ]
                },
                {"question": "Q3", "options": [{"label": "A"}]},
                {"question": "Q4", "options": [{"label": "B"}]},
                {"question": "Q5-over-cap", "options": [{"label": "C"}]}
            ]
        });
        let qs = tool_questions("AskUserQuestion", &raw_input);
        assert_eq!(qs.len(), MAX_QUESTIONS);
        assert_eq!(qs[0].question, "Which database should we use?");
        assert_eq!(qs[0].header.as_deref(), Some("Database"));
        assert!(!qs[0].multi_select);
        assert_eq!(qs[0].options.len(), 2);
        assert_eq!(qs[0].options[0].label, "PostgreSQL");
        assert_eq!(qs[0].options[0].description.as_deref(), Some("Relational DB with JSONB"));
        assert_eq!(qs[1].header.as_deref(), Some("Features"));
        assert!(qs[1].multi_select);
        assert_eq!(qs[1].options.len(), 3);
        assert_eq!(qs[1].options[2].description, None);

        // Flat choices remain populated from first question's labels for backwards compat.
        assert_eq!(tool_choices("AskUserQuestion", &raw_input), vec!["PostgreSQL", "SQLite"]);
        assert!(tool_questions("Bash", &raw_input).is_empty());

        // Caps on options (<= 6), header (<= 48), question (<= 300), label (<= 120), desc (<= 200).
        let huge = json!({
            "questions": [{
                "question": "q".repeat(400),
                "header": "h".repeat(80),
                "multi_select": true,
                "options": (0..10).map(|i| json!({
                    "label": format!("{i}-{}", "l".repeat(150)),
                    "description": format!("{i}-{}", "d".repeat(250))
                })).collect::<Vec<_>>()
            }]
        });
        let capped = tool_questions("AskUserQuestion", &huge);
        assert_eq!(capped.len(), 1);
        assert_eq!(capped[0].question.chars().count(), QUESTION_MAX);
        assert_eq!(capped[0].header.as_ref().unwrap().chars().count(), QUESTION_HEADER_MAX);
        assert!(capped[0].multi_select);
        assert_eq!(capped[0].options.len(), MAX_QUESTION_OPTIONS);
        assert_eq!(capped[0].options[0].label.chars().count(), OPTION_LABEL_MAX);
        assert_eq!(capped[0].options[0].description.as_ref().unwrap().chars().count(), OPTION_DESC_MAX);

        // permission_hook_output: allow + answers emits exact updatedInput preserving original questions,
        // and remaps sanitized question key back to exact original key (including original newline).
        let orig_qs = &raw_input["questions"];
        let out = permission_hook_output(
            "AskUserQuestion",
            Some(orig_qs),
            &json!({
                "decision": "allow",
                "answers": {
                    "Which database should we use?": "PostgreSQL",
                    "Which modules should we enable?": "Auth, Metrics"
                }
            }),
        )
        .unwrap();
        assert_eq!(
            out,
            json!({
                "hookSpecificOutput": {
                    "hookEventName": "PermissionRequest",
                    "decision": {
                        "behavior": "allow",
                        "updatedInput": {
                            "questions": orig_qs,
                            "answers": {
                                "Which database\nshould we use?": "PostgreSQL",
                                "Which modules should we enable?": "Auth, Metrics"
                            }
                        }
                    }
                }
            })
        );

        // Without answers (or empty answers), output stays backwards-compatible `{"behavior": "allow"}`.
        let compat = permission_hook_output("AskUserQuestion", Some(orig_qs), &json!({"decision": "allow"})).unwrap();
        assert_eq!(
            compat,
            json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {"behavior": "allow"}}})
        );
        let compat_empty = permission_hook_output("AskUserQuestion", Some(orig_qs), &json!({"decision": "allow", "answers": {}})).unwrap();
        assert_eq!(compat_empty, compat);

        // Non-AskUserQuestion tools never emit updatedInput.
        let bash_out = permission_hook_output("Bash", None, &json!({"decision": "allow", "answers": {"q": "a"}})).unwrap();
        assert_eq!(bash_out, compat);

        // Deny and retired stay unchanged.
        let deny_out = permission_hook_output("AskUserQuestion", Some(orig_qs), &json!({"decision": "deny", "message": "Later"})).unwrap();
        assert_eq!(
            deny_out,
            json!({"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": {"behavior": "deny", "message": "Later"}}})
        );
        assert!(permission_hook_output("AskUserQuestion", Some(orig_qs), &json!({"retired": true})).is_none());
    }

    #[test]
    fn permission_skip_rules_and_ask_user_question_tool_key() {
        // Subagents (in-process Agent tool with agent_id) are skipped so background subagents
        // never block behind a phantom approval bar with no terminal dialog.
        assert!(should_skip_permission(&json!({"agent_id": "a1682207", "permission_mode": "default", "tool_name": "Bash"}), "Bash"));
        assert!(should_skip_permission(&json!({"agent_id": "a1682207", "permission_mode": "bypassPermissions", "tool_name": "Bash"}), "Bash"));
        assert!(should_skip_permission(&json!({"agent_id": "a1682207", "permission_mode": "default", "tool_name": "AskUserQuestion"}), "AskUserQuestion"));

        // bypassPermissions and dontAsk skip regular tool approvals, but keep interactive
        // AskUserQuestion / ExitPlanMode / EnterPlanMode prompts from the main agent.
        assert!(should_skip_permission(&json!({"permission_mode": "bypassPermissions", "tool_name": "Bash"}), "Bash"));
        assert!(should_skip_permission(&json!({"permission_mode": "bypassPermissions", "tool_name": "Edit"}), "Edit"));
        assert!(should_skip_permission(&json!({"permission_mode": "dontAsk", "tool_name": "Bash"}), "Bash"));
        assert!(!should_skip_permission(&json!({"permission_mode": "bypassPermissions", "tool_name": "AskUserQuestion"}), "AskUserQuestion"));
        assert!(!should_skip_permission(&json!({"permission_mode": "bypassPermissions", "tool_name": "ExitPlanMode"}), "ExitPlanMode"));
        assert!(!should_skip_permission(&json!({"permission_mode": "bypassPermissions", "tool_name": "EnterPlanMode"}), "EnterPlanMode"));

        // Normal modes (default, acceptEdits, plan, or absent) without agent_id are kept.
        for mode in [Some("default"), Some("acceptEdits"), Some("plan"), None] {
            let mut v = json!({"tool_name": "Bash"});
            if let Some(m) = mode {
                v["permission_mode"] = json!(m);
            }
            assert!(!should_skip_permission(&v, "Bash"), "mode={mode:?}");
        }
        assert!(!should_skip_permission(&json!({"agent_id": "", "permission_mode": "default", "tool_name": "Bash"}), "Bash"));

        // AskUserQuestion PostToolUse appends `answers` onto `tool_input`; tool_key must match
        // PermissionRequest's key so answering in the terminal retires Clotho's request.
        let qs = json!([{"question": "Ship it?", "options": [{"label": "Yes"}, {"label": "No"}]}]);
        let before = json!({"questions": qs});
        let after = json!({"questions": qs, "answers": {"Ship it?": "Yes"}});
        let other = json!({"questions": [{"question": "Different?", "options": []}]});
        assert_eq!(tool_key("AskUserQuestion", &before), tool_key("AskUserQuestion", &after));
        assert_ne!(tool_key("AskUserQuestion", &before), tool_key("AskUserQuestion", &other));
        assert_ne!(tool_key("Bash", &json!({"command": "ls"})), tool_key("Bash", &json!({"command": "pwd"})));
    }
}
