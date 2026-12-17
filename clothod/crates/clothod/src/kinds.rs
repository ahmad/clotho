//! Agent kinds: the one table for which programs are agents, what a reported kind may be
//! called, and which kinds clothod can resume. docs/protocol.md, "Agents".
//!
//! Hooks (`clothod hooks`, see `agents.rs`) exist for claude, codex, antigravity and copilot.
//! Antigravity (`agy`) and Codex also report their own state over `OSC 7501` ([`speaks_psp`]). The
//! name `antigravity` is also the Antigravity desktop app's: started in a pane's foreground it is
//! found as this kind too (on the dev box the `antigravity` binary is that app).
//!
//! The other kinds are found by their process name only, and their state comes from the screen
//! and the terminal (BEL, OSC notifications):
//! - gemini (the Gemini CLI, which Antigravity replaced) had hooks once. `clothod hooks
//!   uninstall gemini` still removes Clotho's old entries, and its old hooks' reports are still
//!   taken;
//! - opencode and amp extend through plugins, which are code, not a config file to merge into;
//! - cursor's docs don't say its terminal agent runs the agent hooks of `hooks.json`;
//! - aider has no hooks. `aider --notifications` runs a desktop notifier where the machine has
//!   one (terminal-notifier or osascript, notify-send or zenity) and rings the terminal bell
//!   only where it has none, so the bell alone is not reliable. Its `--notifications-command`
//!   runs any shell command when aider next waits for input, so
//!   `aider --notifications-command 'clothod report done --agent aider'` reports each turn's end.

/// Kinds found by an exact process name: (name, kind). Cursor's terminal agent is
/// `cursor-agent`; its other name, `agent`, is too generic to match. Antigravity's terminal
/// agent is `agy`; where `agy` is a shell wrapper, the interpreter rule finds it before it execs.
const NAMED: [(&str, &str); 8] = [
    ("opencode", "opencode"),
    ("gemini", "gemini"),
    ("agy", "antigravity"),
    ("antigravity", "antigravity"),
    ("copilot", "copilot"),
    ("aider", "aider"),
    ("amp", "amp"),
    ("cursor-agent", "cursor"),
];

/// A program that runs a script named in its arguments: `node .../gemini`, `python .../aider`,
/// or a shell running a wrapper script that carries the agent's name (`#!/bin/sh` in a file
/// called `gemini`).
fn interpreter(name: &str) -> bool {
    matches!(name, "node" | "bun" | "deno" | "sh" | "bash" | "dash" | "zsh") || name.starts_with("python")
}

/// The agent a process is, from the names that identify it
/// ([`clotho_proto::platform::process_names`]: executable, process name, then argv[0..2]
/// basenames).
///
/// Claude and Codex match on any of the names (`node .../claude`, the native `claude.exe` and
/// `codex-<target>`). The other kinds match the process's own name (the first). A later name
/// (the process name, argv[0] or the first argument) matches only when the process itself is
/// an interpreter, that is when the first name, its executable, is one: `node .../gemini` is
/// Gemini; `vim gemini`, `cat node gemini` and `sudo bash amp` are not. An interpreter's name
/// further along the list unlocks nothing: there it is only an argument. (`env node gemini`
/// needs no rule: `env` execs, so the process is `node`.)
pub fn agent_kind(names: &[String]) -> Option<&'static str> {
    for n in names {
        let n = n.to_ascii_lowercase();
        if n == "claude" || n.starts_with("claude-") || n == "claude.exe" {
            return Some("claude");
        }
        if n == "codex" || n.starts_with("codex-") {
            return Some("codex");
        }
    }
    let interpreted = names.first().is_some_and(|n| interpreter(&n.to_ascii_lowercase()));
    let own = if interpreted { names.len() } else { 1 };
    names.iter().take(own).find_map(|n| {
        let n = n.to_ascii_lowercase();
        NAMED.iter().find(|(name, _)| *name == n).map(|(_, kind)| *kind)
    })
}

/// Whether `kind` is one of the agents clothod knows by name. A report that names one is that
/// agent's (its hooks), whatever the process list shows; any other kind is a script's or a
/// tool's own.
pub fn known(kind: &str) -> bool {
    matches!(kind, "claude" | "codex") || NAMED.iter().any(|(_, k)| *k == kind)
}

/// The kinds whose own hooks, as clothod installs or once installed them, report the start of
/// a session (`clothod report`'s `session_start`). Codex is not one: its notify program only
/// says a turn ended.
pub fn hooks_report_session_start(kind: &str) -> bool {
    matches!(kind, "claude" | "copilot" | "antigravity" | "gemini")
}

/// The kinds that speak the terminal's agent-state protocol: clothod answers their
/// `OSC 7501;?` query, and trusts the state their own `OSC 7501` reports alongside their hooks.
pub fn speaks_psp(kind: &str) -> bool {
    matches!(kind, "antigravity" | "codex")
}

/// Longest kind name, in bytes.
const KIND_MAX: usize = 32;

/// A reported kind as clothod stores, shows and logs it: lowercased, and `other` unless it is
/// 1 to 32 of `[a-z0-9._-]`. A kind is printed in the decision log, so it must not hold spaces
/// or anything else that could read as another field.
pub fn normalise(kind: &str) -> String {
    let k = kind.to_ascii_lowercase();
    let ok = (1..=KIND_MAX).contains(&k.len()) && k.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-'));
    if ok {
        k
    } else {
        "other".into()
    }
}

/// Whether clothod can type a line that resumes an agent of this kind
/// ([`crate::layout::resume_line`], [`crate::layout::continue_line`]). No other kind has a
/// resume command that is both verified and backed by a session id clothod learns.
/// Antigravity resumes by session id only: it has no continue line.
pub fn resumable(kind: &str) -> bool {
    matches!(kind, "claude" | "codex" | "antigravity")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kind(names: &[&str]) -> Option<&'static str> {
        agent_kind(&names.iter().map(|n| n.to_string()).collect::<Vec<_>>())
    }

    #[test]
    fn claude_and_codex_match_as_before() {
        assert_eq!(kind(&["claude"]), Some("claude"));
        assert_eq!(kind(&["node", "claude"]), Some("claude"));
        assert_eq!(kind(&["claude.exe"]), Some("claude"));
        assert_eq!(kind(&["Claude"]), Some("claude"));
        assert_eq!(kind(&["claude-code"]), Some("claude"));
        assert_eq!(kind(&["codex"]), Some("codex"));
        assert_eq!(kind(&["codex-x86_64-unknown-linux-musl"]), Some("codex"));
        assert_eq!(kind(&["node", "MainThread", "node", "codex"]), Some("codex"));
        // Any position, as before: these two are not held to the interpreter rule.
        assert_eq!(kind(&["vim", "claude"]), Some("claude"));
        assert_eq!(kind(&["claudette"]), None);
        assert_eq!(kind(&["zsh", "-zsh"]), None);
        assert_eq!(kind(&[]), None);
        // Claude and Codex win over another kind's name in the same process.
        assert_eq!(kind(&["gemini", "codex"]), Some("codex"));
    }

    #[test]
    fn each_new_kind_matches_its_own_process_name() {
        for (name, k) in [
            ("opencode", "opencode"),
            ("gemini", "gemini"),
            ("agy", "antigravity"),
            ("antigravity", "antigravity"),
            ("copilot", "copilot"),
            ("aider", "aider"),
            ("amp", "amp"),
            ("cursor-agent", "cursor"),
        ] {
            assert_eq!(kind(&[name]), Some(k), "{name}");
            assert_eq!(kind(&[name, "--model", "x"]), Some(k), "{name} with arguments");
            assert_eq!(kind(&[&name.to_uppercase()]), Some(k), "{name} in capitals");
        }
        // Cursor's other name is too generic, and a kind's name is matched whole.
        assert_eq!(kind(&["agent"]), None);
        assert_eq!(kind(&["cursor"]), None);
        assert_eq!(kind(&["amplify"]), None);
        assert_eq!(kind(&["gemini.py"]), None);
        assert_eq!(kind(&["agy.sh"]), None);
        assert_eq!(kind(&["agyx"]), None);
    }

    #[test]
    fn antigravity_and_gemini_are_both_known() {
        assert!(known("antigravity") && known("gemini"));
        // `agy` is a process name, not a kind.
        assert!(!known("agy"));
    }

    #[test]
    fn antigravity_and_codex_speak_psp() {
        assert!(speaks_psp("antigravity"));
        assert!(speaks_psp("codex"));
        for k in ["claude", "gemini", "agy", "opencode", "copilot", "aider", "amp", "cursor", "other", ""] {
            assert!(!speaks_psp(k), "{k}");
        }
    }

    #[test]
    fn new_kinds_match_an_argument_only_after_an_interpreter() {
        assert_eq!(kind(&["node", "gemini"]), Some("gemini"));
        assert_eq!(kind(&["node", "MainThread", "node", "copilot"]), Some("copilot"));
        assert_eq!(kind(&["bun", "amp"]), Some("amp"));
        assert_eq!(kind(&["deno", "opencode"]), Some("opencode"));
        assert_eq!(kind(&["python", "aider"]), Some("aider"));
        // A script started by its `#!`: the executable is the interpreter, the process name the
        // script's.
        assert_eq!(kind(&["python3.12", "aider", "python3", "aider"]), Some("aider"));
        // A wrapper script: the shell is the executable.
        assert_eq!(kind(&["dash", "gemini", "sh"]), Some("gemini"));
        assert_eq!(kind(&["sh", "cursor-agent"]), Some("cursor"));
        // `agy` as a bash wrapper, before it execs.
        assert_eq!(kind(&["bash", "agy"]), Some("antigravity"));
        assert_eq!(kind(&["vim", "agy"]), None);
        assert_eq!(kind(&["zsh", "-zsh"]), None);
        assert_eq!(kind(&["bash", "-c"]), None);
        assert_eq!(kind(&["vim", "gemini"]), None);
        assert_eq!(kind(&["less", "aider"]), None);
        assert_eq!(kind(&["git", "amp"]), None);
        // An interpreter's name among the arguments of another program unlocks nothing.
        assert_eq!(kind(&["cat", "node", "gemini"]), None);
        assert_eq!(kind(&["sudo", "bash", "amp"]), None);
        assert_eq!(kind(&["less", "sh", "aider"]), None);
        assert_eq!(kind(&["vim", "python3", "gemini"]), None);
        assert_eq!(kind(&["node", "server.js"]), None);
    }

    #[test]
    fn normalise_keeps_a_plain_name_and_nothing_else() {
        assert_eq!(normalise("claude"), "claude");
        assert_eq!(normalise("my-tool_2.1"), "my-tool_2.1");
        assert_eq!(normalise("MyTool"), "mytool");
        assert_eq!(normalise(&"a".repeat(32)), "a".repeat(32));
        assert_eq!(normalise(&"a".repeat(33)), "other");
        for bad in ["", " ", "my tool", "x state=waiting", "a\nb", "é", "a/b", "a=b", "tool\u{1b}[31m"] {
            assert_eq!(normalise(bad), "other", "{bad:?}");
        }
    }

    #[test]
    fn only_claude_codex_and_antigravity_resume() {
        assert!(resumable("claude") && resumable("codex") && resumable("antigravity"));
        for k in ["opencode", "gemini", "agy", "copilot", "aider", "amp", "cursor", "other", "mytool", ""] {
            assert!(!resumable(k), "{k}");
            assert_eq!(crate::layout::continue_line(k), None, "{k}");
            let saved = crate::layout::SavedAgent { kind: k.into(), session: Some("24e0052b-aa".into()) };
            assert_eq!(crate::layout::resume_line(&saved), None, "{k}");
        }
        // Antigravity: by session id only.
        let agy = |s: &str| crate::layout::SavedAgent { kind: "antigravity".into(), session: Some(s.into()) };
        let id = "0b6f1c1e-4d5a-4a0e-9f61-2c3d4e5f6a7b";
        assert_eq!(crate::layout::resume_line(&agy(id)), Some(format!("agy --conversation={id}\r")));
        assert_eq!(crate::layout::continue_line("antigravity"), None);
        assert_eq!(crate::layout::resume_line(&crate::layout::SavedAgent { kind: "antigravity".into(), session: None }), None);
        for bad in ["x;rm -rf ~", "$(id)", "--continue", "a b", ""] {
            assert_eq!(crate::layout::resume_line(&agy(bad)), None, "{bad:?}");
        }
    }
}
