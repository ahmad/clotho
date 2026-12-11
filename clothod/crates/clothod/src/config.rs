//! `~/.config/clothod/config.toml` (or `$XDG_CONFIG_HOME/clothod/config.toml`, or
//! `$CLOTHOD_CONFIG`), read when serve starts. `settings.set` writes it (keeping comments and
//! other keys):
//!
//! ```toml
//! # Lines of history each pane keeps in the daemon: what a reattaching or newly started app
//! # gets back. Each 1000 lines cost cols × 24 bytes × 1000 (2.9 MB at 120 columns) once used:
//! # measured, one full 120-column pane takes 8 MB of serve heap at 2000 lines, 142 MB at 50000.
//! scrollback_lines = 2000
//! # Notification text rewritten by Claude Haiku through this machine's claude login
//! # (crate::summary). Off: the agent's own text, cleaned of Markdown.
//! notification_rewrite = true
//! ```

use std::path::PathBuf;

pub const DEFAULT_SCROLLBACK: usize = clotho_vt::DEFAULT_SCROLLBACK;
/// Per pane. 50000 full lines at 120 columns are 142 MB of serve heap (measured), already a
/// third of the 400 MB the soak allows serve; 100000 were 282 MB.
pub const MAX_SCROLLBACK: usize = 50_000;
/// Minimum turn duration (seconds) for a plain `done` with 0 diff delta to classify as `review`
/// rather than `passive` (feature `alerts.v2`).
pub const DEFAULT_MIN_TURN_SECS: u64 = 30;
pub const MAX_MIN_TURN_SECS: u64 = 3600;
/// Seconds a hooked agent may stay `running` with no tool event and no PTY output before raising
/// a stalled `action` alert (`0` disables; feature `agent.rich`).
pub const DEFAULT_STALL_TIMEOUT_SECS: u64 = 600;
pub const MAX_STALL_TIMEOUT_SECS: u64 = 86_400;
/// Largest gap a reconnecting client gets as replayed output instead of a snapshot
/// (`limits.replay_limit_bytes` in `config.toml`, default 2 MiB, capped at the 4 MiB holder ring).
pub const DEFAULT_REPLAY_LIMIT_BYTES: usize = 2 << 20;
pub const MAX_REPLAY_LIMIT_BYTES: usize = clotho_holder::RING_CAPACITY;

pub fn path() -> Option<PathBuf> {
    if let Some(p) = std::env::var_os("CLOTHOD_CONFIG").filter(|p| !p.is_empty()) {
        return Some(p.into());
    }
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|p| !p.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))?;
    Some(base.join("clothod").join("config.toml"))
}

pub fn scrollback_lines() -> usize {
    let Some(path) = path() else { return DEFAULT_SCROLLBACK };
    let Ok(text) = std::fs::read_to_string(&path) else { return DEFAULT_SCROLLBACK };
    let doc = match text.parse::<toml_edit::DocumentMut>() {
        Ok(d) => d,
        Err(e) => {
            eprintln!("clothod: ignoring {}: {e}", path.display());
            return DEFAULT_SCROLLBACK;
        }
    };
    match doc.get("scrollback_lines").map(|v| v.as_integer()) {
        None => DEFAULT_SCROLLBACK,
        Some(Some(n)) if (0..=MAX_SCROLLBACK as i64).contains(&n) => n as usize,
        Some(Some(n)) if n > MAX_SCROLLBACK as i64 => {
            eprintln!("clothod: {}: scrollback_lines {n} is over the limit; using {MAX_SCROLLBACK}", path.display());
            MAX_SCROLLBACK
        }
        Some(_) => {
            eprintln!("clothod: {}: scrollback_lines must be an integer 0..={MAX_SCROLLBACK}; using {DEFAULT_SCROLLBACK}", path.display());
            DEFAULT_SCROLLBACK
        }
    }
}

/// `notification_rewrite` (default on). Anything but a boolean is ignored, with a log line.
pub fn notification_rewrite() -> bool {
    let Some(path) = path() else { return true };
    let Ok(text) = std::fs::read_to_string(&path) else { return true };
    let Ok(doc) = text.parse::<toml_edit::DocumentMut>() else { return true };
    match doc.get("notification_rewrite").map(|v| v.as_bool()) {
        None => true,
        Some(Some(b)) => b,
        Some(None) => {
            eprintln!("clothod: {}: notification_rewrite must be true or false; using true", path.display());
            true
        }
    }
}

pub fn set_notification_rewrite(on: bool) -> Result<PathBuf, String> {
    set_value("notification_rewrite", toml_edit::value(on))
}

/// Store `scrollback_lines` in the config file (created if missing), keeping everything else in
/// it. Refuses to touch a file it can't parse rather than lose what is in it.
pub fn set_scrollback_lines(n: usize) -> Result<PathBuf, String> {
    if n > MAX_SCROLLBACK {
        return Err(format!("scrollback_lines must be 0..={MAX_SCROLLBACK}"));
    }
    set_value("scrollback_lines", toml_edit::value(n as i64))
}

/// `min_turn_secs` (default 30): turns shorter than this with 0 git diff delta and
/// `needs_user == false` classify as `passive`.
pub fn min_turn_secs() -> u64 {
    let Some(path) = path() else { return DEFAULT_MIN_TURN_SECS };
    let Ok(text) = std::fs::read_to_string(&path) else { return DEFAULT_MIN_TURN_SECS };
    let Ok(doc) = text.parse::<toml_edit::DocumentMut>() else { return DEFAULT_MIN_TURN_SECS };
    match doc.get("min_turn_secs").map(|v| v.as_integer()) {
        None => DEFAULT_MIN_TURN_SECS,
        Some(Some(n)) if (0..=MAX_MIN_TURN_SECS as i64).contains(&n) => n as u64,
        Some(Some(n)) if n > MAX_MIN_TURN_SECS as i64 => {
            eprintln!("clothod: {}: min_turn_secs {n} is over the limit; using {MAX_MIN_TURN_SECS}", path.display());
            MAX_MIN_TURN_SECS
        }
        Some(_) => {
            eprintln!("clothod: {}: min_turn_secs must be an integer 0..={MAX_MIN_TURN_SECS}; using {DEFAULT_MIN_TURN_SECS}", path.display());
            DEFAULT_MIN_TURN_SECS
        }
    }
}

pub fn set_min_turn_secs(n: u64) -> Result<PathBuf, String> {
    if n > MAX_MIN_TURN_SECS {
        return Err(format!("min_turn_secs must be 0..={MAX_MIN_TURN_SECS}"));
    }
    set_value("min_turn_secs", toml_edit::value(n as i64))
}

/// `stall_timeout_secs` (default 600; 0 disables): seconds a hooked agent may stay `running`
/// with neither tool events nor PTY output before raising a stalled `action` alert.
pub fn stall_timeout_secs() -> u64 {
    let Some(path) = path() else { return DEFAULT_STALL_TIMEOUT_SECS };
    let Ok(text) = std::fs::read_to_string(&path) else { return DEFAULT_STALL_TIMEOUT_SECS };
    let Ok(doc) = text.parse::<toml_edit::DocumentMut>() else { return DEFAULT_STALL_TIMEOUT_SECS };
    match doc.get("stall_timeout_secs").map(|v| v.as_integer()) {
        None => DEFAULT_STALL_TIMEOUT_SECS,
        Some(Some(n)) if (0..=MAX_STALL_TIMEOUT_SECS as i64).contains(&n) => n as u64,
        Some(Some(n)) if n > MAX_STALL_TIMEOUT_SECS as i64 => {
            eprintln!("clothod: {}: stall_timeout_secs {n} is over the limit; using {MAX_STALL_TIMEOUT_SECS}", path.display());
            MAX_STALL_TIMEOUT_SECS
        }
        Some(_) => {
            eprintln!("clothod: {}: stall_timeout_secs must be an integer 0..={MAX_STALL_TIMEOUT_SECS}; using {DEFAULT_STALL_TIMEOUT_SECS}", path.display());
            DEFAULT_STALL_TIMEOUT_SECS
        }
    }
}

pub fn set_stall_timeout_secs(n: u64) -> Result<PathBuf, String> {
    if n > MAX_STALL_TIMEOUT_SECS {
        return Err(format!("stall_timeout_secs must be 0..={MAX_STALL_TIMEOUT_SECS}"));
    }
    set_value("stall_timeout_secs", toml_edit::value(n as i64))
}

/// `limits.replay_limit_bytes` (default 2 MiB, capped at `MAX_REPLAY_LIMIT_BYTES` = 4 MiB):
/// largest output gap a reconnecting client receives as `replay` instead of `snapshot`.
pub fn replay_limit_bytes() -> usize {
    let Some(path) = path() else { return DEFAULT_REPLAY_LIMIT_BYTES };
    let Ok(text) = std::fs::read_to_string(&path) else { return DEFAULT_REPLAY_LIMIT_BYTES };
    replay_limit_bytes_from_toml(&text, &path)
}

fn replay_limit_bytes_from_toml(text: &str, path: &std::path::Path) -> usize {
    let Ok(doc) = text.parse::<toml_edit::DocumentMut>() else { return DEFAULT_REPLAY_LIMIT_BYTES };
    let Some(val) = doc
        .get("limits")
        .and_then(|v| v.as_table_like())
        .and_then(|t| t.get("replay_limit_bytes"))
    else {
        return DEFAULT_REPLAY_LIMIT_BYTES;
    };
    match val.as_integer() {
        Some(n) if (0..=MAX_REPLAY_LIMIT_BYTES as i64).contains(&n) => n as usize,
        Some(n) if n > MAX_REPLAY_LIMIT_BYTES as i64 => {
            eprintln!(
                "clothod: {}: limits.replay_limit_bytes {n} is over the limit; using {MAX_REPLAY_LIMIT_BYTES}",
                path.display()
            );
            MAX_REPLAY_LIMIT_BYTES
        }
        _ => {
            eprintln!(
                "clothod: {}: limits.replay_limit_bytes must be an integer 0..={MAX_REPLAY_LIMIT_BYTES}; using {DEFAULT_REPLAY_LIMIT_BYTES}",
                path.display()
            );
            DEFAULT_REPLAY_LIMIT_BYTES
        }
    }
}

/// Machine-level `notify_mode` (default `Smart`).
pub fn notify_mode() -> crate::model::NotifyMode {
    let Some(path) = path() else { return crate::model::NotifyMode::Smart };
    let Ok(text) = std::fs::read_to_string(&path) else { return crate::model::NotifyMode::Smart };
    let Ok(doc) = text.parse::<toml_edit::DocumentMut>() else { return crate::model::NotifyMode::Smart };
    match doc.get("notify_mode").and_then(|v| v.as_str()) {
        None => crate::model::NotifyMode::Smart,
        Some(s) => match crate::model::NotifyMode::parse(s) {
            Some(m) => m,
            None => {
                eprintln!("clothod: {}: unknown notify_mode `{s}`; using smart", path.display());
                crate::model::NotifyMode::Smart
            }
        },
    }
}

pub fn set_notify_mode(mode: crate::model::NotifyMode) -> Result<PathBuf, String> {
    set_value("notify_mode", toml_edit::value(mode.as_str()))
}

/// Machine-level `snooze_until` (unix seconds).
pub fn snooze_until() -> Option<f64> {
    let path = path()?;
    let text = std::fs::read_to_string(&path).ok()?;
    let doc = text.parse::<toml_edit::DocumentMut>().ok()?;
    let v = doc.get("snooze_until")?;
    v.as_float().or_else(|| v.as_integer().map(|i| i as f64)).filter(|t| t.is_finite() && *t >= 0.0)
}

pub fn set_snooze_until(until: Option<f64>) -> Result<PathBuf, String> {
    match until {
        Some(t) => set_value("snooze_until", toml_edit::value(t)),
        None => remove_value("snooze_until"),
    }
}

fn remove_value(key: &str) -> Result<PathBuf, String> {
    let path = path().ok_or("no config path (HOME is not set)")?;
    let path = std::fs::canonicalize(&path).unwrap_or(path);
    let text = match std::fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(path),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let mut doc = text.parse::<toml_edit::DocumentMut>().map_err(|e| format!("{} is not valid TOML, not changing it: {e}", path.display()))?;
    if doc.remove(key).is_some() {
        crate::write_atomic(&path, doc.to_string().as_bytes()).map_err(|e| format!("{}: {e}", path.display()))?;
    }
    Ok(path)
}

/// Store one key in the config file (created if missing), keeping everything else in it.
fn set_value(key: &str, value: toml_edit::Item) -> Result<PathBuf, String> {
    let path = path().ok_or("no config path (HOME is not set)")?;
    // A symlinked config (dotfiles) stays a symlink: write where it points.
    let path = std::fs::canonicalize(&path).unwrap_or(path);
    let text = match std::fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let mut doc = text.parse::<toml_edit::DocumentMut>().map_err(|e| format!("{} is not valid TOML, not changing it: {e}", path.display()))?;
    doc[key] = value;
    // Atomic, keeping the file's permissions.
    crate::write_atomic(&path, doc.to_string().as_bytes()).map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn replay_limit_bytes_parses_clamps_and_defaults() {
        let p = Path::new("config.toml");
        assert_eq!(replay_limit_bytes_from_toml("", p), DEFAULT_REPLAY_LIMIT_BYTES);
        assert_eq!(replay_limit_bytes_from_toml("[limits]\nreplay_limit_bytes = 524288\n", p), 524_288);
        assert_eq!(replay_limit_bytes_from_toml("limits.replay_limit_bytes = 3145728\n", p), 3_145_728);
        assert_eq!(replay_limit_bytes_from_toml("[limits]\nreplay_limit_bytes = 0\n", p), 0);
        assert_eq!(
            replay_limit_bytes_from_toml("[limits]\nreplay_limit_bytes = 999999999\n", p),
            MAX_REPLAY_LIMIT_BYTES,
            "clamped to 4 MiB holder ring"
        );
        assert_eq!(
            replay_limit_bytes_from_toml("[limits]\nreplay_limit_bytes = -1\n", p),
            DEFAULT_REPLAY_LIMIT_BYTES
        );
        assert_eq!(
            replay_limit_bytes_from_toml("[limits]\nreplay_limit_bytes = \"bad\"\n", p),
            DEFAULT_REPLAY_LIMIT_BYTES
        );
    }
}
