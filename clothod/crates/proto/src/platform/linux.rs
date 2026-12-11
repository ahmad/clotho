use std::path::PathBuf;

/// Not `$XDG_RUNTIME_DIR`: it is unset in non-interactive SSH sessions (so a bridge and a login
/// shell would disagree on the socket path and start two daemons), and logind deletes it when
/// the user's last session ends unless lingering is on, which would orphan a daemon meant to
/// outlive the session. `runtime_dir` falls back to `/tmp/clothod-<uid>` (ownership checked).
pub fn runtime_base() -> Option<PathBuf> {
    None
}

pub fn state_base() -> PathBuf {
    super::env_dir("XDG_STATE_HOME").unwrap_or_else(|| super::default_home().join(".local/state"))
}

pub fn process_cwd(pid: u32) -> Option<PathBuf> {
    std::fs::read_link(format!("/proc/{pid}/cwd")).ok()
}

pub fn peer_uid(fd: std::os::fd::RawFd) -> Option<u32> {
    let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(fd, libc::SOL_SOCKET, libc::SO_PEERCRED, (&mut cred as *mut libc::ucred).cast(), &mut len)
    };
    (rc == 0).then_some(cred.uid)
}

pub fn data_base() -> PathBuf {
    super::env_dir("XDG_DATA_HOME").unwrap_or_else(|| super::default_home().join(".local/share"))
}

pub fn process_exe(pid: u32) -> Option<PathBuf> {
    // A replaced binary shows up as "<path> (deleted)".
    let p = std::fs::read_link(format!("/proc/{pid}/exe")).ok()?;
    let s = p.to_string_lossy();
    Some(PathBuf::from(s.strip_suffix(" (deleted)").unwrap_or(&s)))
}

fn command_output(cmd: &str, args: &[&str]) -> Option<String> {
    let out = std::process::Command::new(cmd).args(args).stderr(std::process::Stdio::null()).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// logind's KillUserProcesses, if logind is there to ask.
pub fn kill_user_processes() -> Option<bool> {
    let v = command_output(
        "busctl",
        &["get-property", "org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "KillUserProcesses"],
    )?;
    Some(v.ends_with("true"))
}

pub fn have_systemd_run() -> bool {
    command_output("systemd-run", &["--version"]).is_some()
}

pub fn linger() -> Option<bool> {
    let user = std::env::var("USER").ok()?;
    let v = command_output("loginctl", &["show-user", &user, "-p", "Linger", "--value"])?;
    Some(v == "yes")
}

/// Whether `pid` has exited and only waits for its parent to collect it (state `Z`).
pub fn is_zombie(pid: u32) -> bool {
    let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { return false };
    stat.rfind(')').and_then(|i| stat.get(i + 2..)).is_some_and(|rest| rest.starts_with('Z'))
}

/// Whether any process matching `pick(pid, process group, session)` is running (there, and not
/// a zombie): one pass over /proc, a small read per process, stopping at the first match.
fn any_running(pick: impl Fn(u32, u32, u32) -> bool) -> bool {
    let Ok(dir) = std::fs::read_dir("/proc") else { return false };
    dir.flatten().any(|e| {
        let Some(pid) = e.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else { return false };
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { return false };
        // Fields after the parenthesized comm: state ppid pgrp session ...
        let Some(rest) = stat.rfind(')').and_then(|i| stat.get(i + 2..)) else { return false };
        let mut f = rest.split_whitespace();
        let zombie = f.next().is_none_or(|s| s.starts_with('Z') || s.starts_with('X'));
        let (Some(pgrp), Some(sid)) = (f.nth(1).and_then(|v| v.parse::<u32>().ok()), f.next().and_then(|v| v.parse::<u32>().ok())) else { return false };
        !zombie && pick(pid, pgrp, sid)
    })
}

/// Whether a running process other than `except` is in process group `pgrp`.
pub fn group_has_running(pgrp: u32, except: Option<u32>) -> bool {
    any_running(|pid, g, _| g == pgrp && Some(pid) != except)
}

/// Whether a running process other than those in `except` is in session `sid`.
pub fn session_has_running(sid: u32, except: &[u32]) -> bool {
    any_running(|pid, _, s| s == sid && !except.contains(&pid))
}

/// Whether `pid` has called exec since it was forked: `PF_FORKNOEXEC` (0x40) is not set in
/// `flags` of /proc/<pid>/stat.
pub fn process_execed(pid: u32) -> Option<bool> {
    const PF_FORKNOEXEC: u64 = 0x40;
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Fields after the parenthesized comm: state ppid pgrp session tty_nr tpgid flags ...
    let flags: u64 = stat[stat.rfind(')')? + 2..].split_whitespace().nth(6)?.parse().ok()?;
    Some(flags & PF_FORKNOEXEC == 0)
}

/// The terminal's foreground process group, from `tpgid` in /proc/<pid>/stat.
pub fn terminal_pgrp(pid: u32) -> Option<u32> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Fields after the parenthesized comm: state ppid pgrp session tty_nr tpgid ...
    let rest = &stat[stat.rfind(')')? + 2..];
    let tpgid: i64 = rest.split_whitespace().nth(5)?.parse().ok()?;
    (tpgid > 0).then_some(tpgid as u32)
}

pub fn process_name(pid: u32) -> Option<String> {
    std::fs::read_to_string(format!("/proc/{pid}/comm")).ok().map(|s| s.trim().to_string())
}

pub fn process_args(pid: u32) -> Vec<String> {
    std::fs::read(format!("/proc/{pid}/cmdline"))
        .map(|b| b.split(|&c| c == 0).filter(|a| !a.is_empty()).map(|a| String::from_utf8_lossy(a).into_owned()).collect())
        .unwrap_or_default()
}

/// The environment `pid` was started with (`NAME=value` strings); `None` if it can't be read.
pub fn process_env(pid: u32) -> Option<Vec<String>> {
    let raw = std::fs::read(format!("/proc/{pid}/environ")).ok()?;
    Some(raw.split(|&b| b == 0).filter(|e| !e.is_empty()).map(|e| String::from_utf8_lossy(e).into_owned()).collect())
}

pub fn parent_pid(pid: u32) -> Option<u32> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    stat[stat.rfind(')')? + 2..].split_whitespace().nth(1)?.parse().ok()
}

/// Resident set size (bytes) for `pid`, read directly from `/proc/<pid>/statm` (falling back to
/// `VmRSS` in `/proc/<pid>/status`).
pub fn process_rss_bytes(pid: u32) -> Option<u64> {
    if pid == 0 {
        return None;
    }
    if let Ok(statm) = std::fs::read_to_string(format!("/proc/{pid}/statm")) {
        if let Some(pages) = statm.split_whitespace().nth(1).and_then(|s| s.parse::<u64>().ok()) {
            let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
            if page > 0 {
                return pages.checked_mul(page as u64);
            }
        }
    }
    let status = std::fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
    for line in status.lines() {
        if let Some(rest) = line.strip_prefix("VmRSS:") {
            let kib: u64 = rest.split_whitespace().next()?.parse().ok()?;
            return kib.checked_mul(1024);
        }
    }
    None
}

pub fn own_processes(uid: u32) -> Vec<super::ProcInfo> {
    use std::os::unix::fs::MetadataExt;
    let btime: Option<u64> = std::fs::read_to_string("/proc/stat")
        .ok()
        .and_then(|s| s.lines().find_map(|l| l.strip_prefix("btime ").and_then(|v| v.trim().parse().ok())));
    let ticks = unsafe { libc::sysconf(libc::_SC_CLK_TCK) }.max(1) as u64;
    let Ok(dir) = std::fs::read_dir("/proc") else { return Vec::new() };
    dir.flatten()
        .filter_map(|e| {
            let pid: u32 = e.file_name().to_str()?.parse().ok()?;
            if e.metadata().ok()?.uid() != uid {
                return None;
            }
            let started = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok().and_then(|s| {
                let rest = &s[s.rfind(')')? + 2..];
                let start: u64 = rest.split_whitespace().nth(19)?.parse().ok()?;
                Some(btime? + start / ticks)
            });
            Some(super::ProcInfo { pid, exe: process_exe(pid), args: process_args(pid), started })
        })
        .collect()
}
