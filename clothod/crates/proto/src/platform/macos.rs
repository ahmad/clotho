use std::path::PathBuf;

/// The per-user temp dir (`/var/folders/.../T/`). Asked from the system rather than read from
/// `$TMPDIR`, which non-interactive SSH sessions may not set: every way of starting clothod
/// must agree on the socket path.
pub fn runtime_base() -> Option<PathBuf> {
    let mut buf = vec![0u8; 1024];
    let n = unsafe { libc::confstr(libc::_CS_DARWIN_USER_TEMP_DIR, buf.as_mut_ptr().cast(), buf.len()) };
    if n == 0 || n > buf.len() {
        return super::env_dir("TMPDIR");
    }
    buf.truncate(n - 1);
    Some(PathBuf::from(String::from_utf8_lossy(&buf).into_owned()))
}

pub fn state_base() -> PathBuf {
    super::default_home().join("Library/Application Support")
}

pub fn process_cwd(pid: u32) -> Option<PathBuf> {
    use std::ffi::CStr;
    let mut info: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as libc::c_int;
    let n = unsafe {
        libc::proc_pidinfo(
            pid as libc::c_int,
            libc::PROC_PIDVNODEPATHINFO,
            0,
            (&mut info as *mut libc::proc_vnodepathinfo).cast(),
            size,
        )
    };
    if n != size {
        return None;
    }
    let path = unsafe { CStr::from_ptr(info.pvi_cdir.vip_path.as_ptr().cast()) };
    let path = path.to_str().ok()?;
    (!path.is_empty()).then(|| PathBuf::from(path))
}

pub fn peer_uid(fd: std::os::fd::RawFd) -> Option<u32> {
    let mut uid: libc::uid_t = 0;
    let mut gid: libc::gid_t = 0;
    let rc = unsafe { libc::getpeereid(fd, &mut uid, &mut gid) };
    (rc == 0).then_some(uid)
}

pub fn data_base() -> PathBuf {
    state_base()
}

pub fn process_exe(pid: u32) -> Option<PathBuf> {
    let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let n = unsafe { libc::proc_pidpath(pid as libc::c_int, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if n <= 0 {
        return None;
    }
    buf.truncate(n as usize);
    Some(PathBuf::from(String::from_utf8_lossy(&buf).into_owned()))
}

pub fn kill_user_processes() -> Option<bool> {
    Some(false)
}

pub fn have_systemd_run() -> bool {
    false
}

pub fn linger() -> Option<bool> {
    None
}

fn bsdinfo(pid: u32) -> Option<libc::proc_bsdinfo> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    let n = unsafe { libc::proc_pidinfo(pid as libc::c_int, libc::PROC_PIDTBSDINFO, 0, (&mut info as *mut libc::proc_bsdinfo).cast(), size) };
    (n == size).then_some(info)
}

/// Whether `pid` has exited and only waits for its parent to collect it. The kernel gives no
/// record of such a process (`proc_pidinfo` fails with ESRCH) while it can still be signalled;
/// `SZOMB` is checked too, for a kernel that gives one. A process that can't be signalled
/// (another user's, or none) is not taken for one.
pub fn is_zombie(pid: u32) -> bool {
    const SZOMB: u32 = 5;
    match bsdinfo(pid) {
        Some(i) => i.pbi_status == SZOMB,
        None => unsafe { libc::kill(pid as libc::pid_t, 0) == 0 },
    }
}

/// There, and not a zombie: a process without a record has exited (a zombie has none, see
/// `is_zombie`; or it went between the listing and this look).
fn running(pid: u32) -> Option<libc::proc_bsdinfo> {
    const SZOMB: u32 = 5;
    bsdinfo(pid).filter(|i| i.pbi_status != SZOMB)
}

/// Whether a running process other than `except` is in process group `pgrp`
/// (`proc_listpgrppids`: the kernel lists the group's members, zombies included).
pub fn group_has_running(pgrp: u32, except: Option<u32>) -> bool {
    let mut pids = vec![0 as libc::pid_t; 1024];
    let bytes = (pids.len() * std::mem::size_of::<libc::pid_t>()) as libc::c_int;
    let n = unsafe { libc::proc_listpgrppids(pgrp as libc::pid_t, pids.as_mut_ptr().cast(), bytes) };
    pids.truncate(n.max(0) as usize);
    pids.into_iter().filter(|&p| p > 0 && Some(p as u32) != except).any(|p| running(p as u32).is_some_and(|i| i.pbi_pgid == pgrp))
}

/// Whether `pid` has called exec since it was forked (`PROC_FLAG_EXEC`, the kernel's `P_EXEC`).
pub fn process_execed(pid: u32) -> Option<bool> {
    const PROC_FLAG_EXEC: u32 = 0x4000;
    bsdinfo(pid).map(|i| i.pbi_flags & PROC_FLAG_EXEC != 0)
}

/// Whether a running process other than those in `except` is in session `sid`. The kernel has
/// no list by session: every process is asked for its session (one cheap call each).
pub fn session_has_running(sid: u32, except: &[u32]) -> bool {
    let n = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    if n <= 0 {
        return false;
    }
    let mut pids = vec![0 as libc::pid_t; n as usize + 64];
    let bytes = (pids.len() * std::mem::size_of::<libc::pid_t>()) as libc::c_int;
    let n = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), bytes) };
    pids.truncate(n.max(0) as usize);
    pids.into_iter().filter(|&p| p > 0 && !except.contains(&(p as u32))).any(|p| unsafe { libc::getsid(p) } == sid as libc::pid_t && running(p as u32).is_some())
}

/// The terminal's foreground process group (`e_tpgid`).
pub fn terminal_pgrp(pid: u32) -> Option<u32> {
    let info = bsdinfo(pid)?;
    (info.e_tpgid > 0).then_some(info.e_tpgid)
}

pub fn process_name(pid: u32) -> Option<String> {
    let info = bsdinfo(pid)?;
    let name = unsafe { std::ffi::CStr::from_ptr(info.pbi_name.as_ptr()) }.to_string_lossy().into_owned();
    let name = if name.is_empty() { unsafe { std::ffi::CStr::from_ptr(info.pbi_comm.as_ptr()) }.to_string_lossy().into_owned() } else { name };
    (!name.is_empty()).then_some(name)
}

/// argv and the environment via sysctl KERN_PROCARGS2: int argc, exec path, NUL padding, the
/// argv strings, then the environment strings (as at exec). `None` when it can't be read.
fn procargs2(pid: u32) -> Option<(Vec<String>, Vec<String>)> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as libc::c_int];
    let mut size: libc::size_t = 0;
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 3, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 || size < 4 {
            return None;
        }
    }
    let mut buf = vec![0u8; size];
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 3, buf.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) != 0 {
            return None;
        }
    }
    buf.truncate(size);
    let argc = i32::from_ne_bytes(buf[..4].try_into().unwrap()).max(0) as usize;
    let mut rest = &buf[4..];
    // Skip the exec path and the padding after it.
    let end = rest.iter().position(|&b| b == 0)?;
    rest = &rest[end..];
    let start = rest.iter().position(|&b| b != 0).unwrap_or(rest.len());
    rest = &rest[start..];
    let mut parts = rest.split(|&b| b == 0).map(|a| String::from_utf8_lossy(a).into_owned());
    let args: Vec<String> = parts.by_ref().take(argc).collect();
    let env = parts.take_while(|e| !e.is_empty()).collect();
    Some((args, env))
}

pub fn process_args(pid: u32) -> Vec<String> {
    procargs2(pid).map(|p| p.0).unwrap_or_default()
}

/// The environment `pid` was started with (`NAME=value` strings); `None` if it can't be read.
pub fn process_env(pid: u32) -> Option<Vec<String>> {
    procargs2(pid).map(|p| p.1)
}

pub fn parent_pid(pid: u32) -> Option<u32> {
    bsdinfo(pid).map(|i| i.pbi_ppid)
}

/// Resident set size (bytes) for `pid` via `proc_pidinfo(PROC_PIDTASKINFO)`.
pub fn process_rss_bytes(pid: u32) -> Option<u64> {
    if pid == 0 || pid > i32::MAX as u32 {
        return None;
    }
    let mut info: libc::proc_taskinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_taskinfo>() as libc::c_int;
    let n = unsafe {
        libc::proc_pidinfo(
            pid as libc::c_int,
            libc::PROC_PIDTASKINFO,
            0,
            (&mut info as *mut libc::proc_taskinfo).cast(),
            size,
        )
    };
    (n == size).then_some(info.pti_resident_size)
}

pub fn own_processes(uid: u32) -> Vec<super::ProcInfo> {
    let n = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    if n <= 0 {
        return Vec::new();
    }
    let mut pids = vec![0 as libc::pid_t; n as usize + 64];
    let bytes = (pids.len() * std::mem::size_of::<libc::pid_t>()) as libc::c_int;
    let n = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), bytes) };
    pids.truncate(n.max(0) as usize);
    pids.into_iter()
        .filter(|&p| p > 0)
        .filter_map(|p| {
            let pid = p as u32;
            let info = bsdinfo(pid)?;
            if info.pbi_uid != uid {
                return None;
            }
            Some(super::ProcInfo { pid, exe: process_exe(pid), args: process_args(pid), started: Some(info.pbi_start_tvsec) })
        })
        .collect()
}
