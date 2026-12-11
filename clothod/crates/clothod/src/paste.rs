//! Chunked terminal paste (`pane.paste`) and one-shot paste-to-file (`pane.paste_file`,
//! feature `pane.paste`, docs/protocol.md).

use std::ffi::{CStr, CString};
use std::io::Write;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine;

/// Maximum UTF-8 byte length accepted by `pane.paste` (2 MiB).
pub const PASTE_TEXT_MAX: usize = 2 << 20;
/// Chunk size for asynchronous paced PTY streaming (4 KiB).
pub const PASTE_CHUNK_SIZE: usize = 4 << 10;
/// Maximum queued multi-chunk paste payloads per pane (bounds memory per pane).
pub const PASTE_QUEUE_CAP: usize = 16;
/// Holder queue byte watermark above which chunk streaming yields briefly for backpressure.
pub const PASTE_HOLDER_HIGH_WATER: usize = 64 << 10;
/// Short pacing pause between chunks of a multi-chunk paste so interactive keystrokes on
/// other panes (and Ctrl-C) never starve and kernel PTY buffers drain cleanly.
pub const PASTE_CHUNK_PACE: Duration = Duration::from_millis(1);

/// Maximum decoded file size accepted by `pane.paste_file` (4 MiB).
pub const PASTE_FILE_MAX: usize = 4 << 20;
/// Maximum file name length accepted by `pane.paste_file`.
pub const PASTE_NAME_MAX: usize = 128;
/// Expiration window for cached paste files in `~/.cache/clotho/paste/` (7 days).
pub const PASTE_TTL: Duration = Duration::from_secs(7 * 24 * 3600);
/// Minimum interval between automatic background prune sweeps (seconds).
const PRUNE_INTERVAL_SECS: u64 = 300;

/// Strict allowlist of file extensions accepted by `pane.paste_file` (lowercase).
pub const ALLOWED_EXTENSIONS: &[&str] = &["png", "jpg", "jpeg", "webp", "gif", "txt", "md", "json", "log"];

static LAST_PRUNE_SECS: AtomicU64 = AtomicU64::new(0);
static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Strip embedded bracketed-paste start/end markers (`ESC[201~`, `ESC[200~`, and 8-bit C1 CSI
/// equivalents) in a single linear O(N) pass to a fixed point.
pub fn strip_bracketed_paste_markers(text: &str) -> String {
    clotho_vt::strip_bracketed_paste_markers(text)
}

/// Normalize CRLF and LF line endings to CR (`\r`), matching standard terminal paste behavior.
pub fn normalize_paste_newlines(text: &str) -> String {
    text.replace("\r\n", "\r").replace('\n', "\r")
}

/// Encode UTF-8 text for pasting into a PTY.
/// - Empty text returns an empty byte vector.
/// - Normalizes `\r\n` and `\n` to `\r`.
/// - When `bracketed` is true, strips any embedded bracketed-paste breakout markers in O(N)
///   time to a fixed point and wraps in `ESC[200~ ... ESC[201~`.
pub fn encode_paste(text: &str, bracketed: bool) -> Vec<u8> {
    if text.is_empty() {
        return Vec::new();
    }
    let normalized = normalize_paste_newlines(text);
    if bracketed {
        let clean = strip_bracketed_paste_markers(&normalized);
        let mut out = Vec::with_capacity(clean.len() + 12);
        out.extend_from_slice(b"\x1b[200~");
        out.extend_from_slice(clean.as_bytes());
        out.extend_from_slice(b"\x1b[201~");
        out
    } else {
        normalized.into_bytes()
    }
}

/// Validate a paste file name: non-empty, <= 128 bytes, no path separators (`/`, `\`), no `..`,
/// no leading `.` or `-`, no control/line-separator chars, non-empty stem, and extension in
/// [`ALLOWED_EXTENSIONS`]. Returns `(stem, ext)`.
pub fn validate_paste_name(name: &str) -> Result<(&str, &str), String> {
    if name.is_empty() || name.len() > PASTE_NAME_MAX {
        return Err(format!("name must be 1..={PASTE_NAME_MAX} bytes"));
    }
    if name.contains('/') || name.contains('\\') || name.contains("..") {
        return Err("name must not contain path separators or '..'".into());
    }
    if name.starts_with('.') || name.starts_with('-') {
        return Err("name must not start with '.' or '-'".into());
    }
    if name.chars().any(|c| c.is_control() || c == '\u{2028}' || c == '\u{2029}') {
        return Err("name must not contain control characters".into());
    }
    let Some((stem, ext)) = name.rsplit_once('.') else {
        return Err("name must include an allowed file extension".into());
    };
    if stem.is_empty() {
        return Err("name must have a non-empty stem before the extension".into());
    }
    let lower = ext.to_ascii_lowercase();
    if !ALLOWED_EXTENSIONS.contains(&lower.as_str()) {
        return Err(format!("extension `.{ext}` is not allowed"));
    }
    Ok((stem, ext))
}

/// Decode standard base64 with pre-decode and post-decode caps against [`PASTE_FILE_MAX`].
pub fn decode_paste_base64(data_base64: &str) -> Result<Vec<u8>, String> {
    let max_b64 = (PASTE_FILE_MAX / 3 + 2) * 4;
    if data_base64.len() > max_b64 {
        return Err(format!("file exceeds {PASTE_FILE_MAX} bytes"));
    }
    let decoded = base64::engine::general_purpose::STANDARD
        .decode(data_base64)
        .map_err(|_| "data_base64 is not valid standard base64".to_string())?;
    if decoded.len() > PASTE_FILE_MAX {
        return Err(format!("file exceeds {PASTE_FILE_MAX} bytes"));
    }
    Ok(decoded)
}

/// Format a path for pasting into a shell or agent prompt: strips control characters and
/// backslash-escapes shell metacharacters, matching Clotho's Mac/iOS `ImagePaste.typed`.
pub fn shell_escape_path(path: &str) -> String {
    const SPECIAL: &str = " \t'\"\\()[]{}&;|<>*?$`!#~";
    let mut out = String::with_capacity(path.len());
    for c in path.chars() {
        if c.is_control() || c == '\u{2028}' || c == '\u{2029}' {
            continue;
        }
        if SPECIAL.contains(c) {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

/// Resolve safe `$HOME` for `~/.cache/clotho/paste`.
pub fn paste_home() -> Result<PathBuf, (&'static str, String)> {
    let home = std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .map(PathBuf::from)
        .ok_or(("io_error", "HOME is not set".to_string()))?;
    if !home.is_absolute() {
        return Err(("io_error", "HOME must be an absolute path".to_string()));
    }
    if home.as_os_str().as_bytes().contains(&0) {
        return Err(("io_error", "HOME contains NUL byte".to_string()));
    }
    if let Some(s) = home.to_str() {
        if s.chars().any(|c| c.is_control() || c == '\u{2028}' || c == '\u{2029}') {
            return Err(("io_error", "HOME contains control characters".to_string()));
        }
    }
    Ok(home)
}

/// Open (and optionally create) a single directory component beneath `parent_fd` with
/// `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, verifying via `fstat` on the open fd that it is a
/// real directory owned by `current_uid()`, and tightening mode to `0700` via `fchmod` when
/// `require_private_0700` is true (zero path TOCTOU).
fn open_dir_nofollow_at(
    parent_fd: RawFd,
    name: &CStr,
    create_mode: Option<libc::mode_t>,
    require_private_0700: bool,
) -> Result<OwnedFd, (&'static str, String)> {
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let label = name.to_string_lossy();
    let mut fd = unsafe { libc::openat(parent_fd, name.as_ptr(), flags) };
    if fd < 0 {
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::ENOENT) {
            if let Some(mode) = create_mode {
                let rc = unsafe { libc::mkdirat(parent_fd, name.as_ptr(), mode) };
                if rc != 0 {
                    let me = std::io::Error::last_os_error();
                    if me.raw_os_error() != Some(libc::EEXIST) {
                        return Err(("io_error", format!("mkdir {label}: {me}")));
                    }
                }
                fd = unsafe { libc::openat(parent_fd, name.as_ptr(), flags) };
            }
        }
    }
    if fd < 0 {
        let err = std::io::Error::last_os_error();
        let code = match err.raw_os_error() {
            Some(libc::ELOOP | libc::ENOTDIR | libc::EACCES | libc::EPERM) => "permission_denied",
            Some(libc::ENOENT) => "not_found",
            _ => "io_error",
        };
        return Err((code, format!("{label}: {err}")));
    }
    // SAFETY: `fd` is a freshly opened valid descriptor owned exclusively here.
    let owned = unsafe { OwnedFd::from_raw_fd(fd) };
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(owned.as_raw_fd(), &mut st) } != 0 {
        let err = std::io::Error::last_os_error();
        return Err(("io_error", format!("fstat {label}: {err}")));
    }
    if (st.st_mode & libc::S_IFMT) != libc::S_IFDIR {
        return Err(("permission_denied", format!("{label} must be a directory")));
    }
    let me_uid = clotho_proto::platform::current_uid();
    if st.st_uid != me_uid {
        return Err(("permission_denied", format!("{label} is owned by uid {}, expected {me_uid}", st.st_uid)));
    }
    if require_private_0700 && (st.st_mode & 0o077) != 0 {
        if unsafe { libc::fchmod(owned.as_raw_fd(), 0o700) } != 0 {
            let err = std::io::Error::last_os_error();
            return Err(("io_error", format!("fchmod {label}: {err}")));
        }
    }
    Ok(owned)
}

/// Open `<home>/.cache/clotho/paste` by walking each of the three Clotho-managed segments
/// (`.cache`, `clotho`, `paste`) with `O_DIRECTORY | O_NOFOLLOW` + `fstat` uid verification
/// (never rejecting OS symlinks above `$HOME` such as macOS `/var -> /private/var`, never
/// chmodding `~/.cache`, and enforcing `0700` via `fchmod` on `clotho` and `paste`).
fn open_verified_paste_dir(home: &Path, create: bool) -> Result<OwnedFd, (&'static str, String)> {
    let c_home = CString::new(home.as_os_str().as_bytes())
        .map_err(|_| ("io_error", "HOME contains NUL byte".to_string()))?;
    let home_raw = unsafe { libc::open(c_home.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC) };
    if home_raw < 0 {
        let err = std::io::Error::last_os_error();
        let code = if err.raw_os_error() == Some(libc::ENOENT) { "not_found" } else { "io_error" };
        return Err((code, format!("{}: {err}", home.display())));
    }
    // SAFETY: `home_raw` is a freshly opened valid descriptor owned exclusively here.
    let home_fd = unsafe { OwnedFd::from_raw_fd(home_raw) };

    let c_cache = CString::new(".cache").unwrap();
    let c_clotho = CString::new("clotho").unwrap();
    let c_paste = CString::new("paste").unwrap();

    let cache_fd = open_dir_nofollow_at(home_fd.as_raw_fd(), &c_cache, create.then_some(0o755), false)?;
    let clotho_fd = open_dir_nofollow_at(cache_fd.as_raw_fd(), &c_clotho, create.then_some(0o700), true)?;
    let paste_fd = open_dir_nofollow_at(clotho_fd.as_raw_fd(), &c_paste, create.then_some(0o700), true)?;
    Ok(paste_fd)
}

fn rand_hex8() -> String {
    use std::hash::{BuildHasher, Hasher};
    let n = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u64(n);
    h.write_u32(std::process::id());
    h.write_u128(SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos());
    format!("{:08x}", (h.finish() & 0xffff_ffff) as u32)
}

struct UnlinkAtOnDrop {
    dir_fd: RawFd,
    name: Option<CString>,
}

impl Drop for UnlinkAtOnDrop {
    fn drop(&mut self) {
        if let Some(name) = self.name.take() {
            unsafe {
                libc::unlinkat(self.dir_fd, name.as_ptr(), 0);
            }
        }
    }
}

/// Atomically write `data` into `<home>/.cache/clotho/paste/` under `name` (or
/// `<stem>-<hex8>.<ext>` if `name` already exists) with `0600` permissions via verified dirfd
/// `openat(O_CREAT|O_EXCL|O_NOFOLLOW)` + `fchmod` + `linkat`/`unlinkat` (zero path TOCTOU,
/// refusing symlinks on `.cache`, `clotho`, and `paste`, and never clobbering existing files).
pub fn write_paste_file_under_home(home: &Path, name: &str, data: &[u8]) -> Result<PathBuf, (&'static str, String)> {
    let (stem, ext) = validate_paste_name(name).map_err(|m| ("bad_request", m))?;
    let paste_fd = open_verified_paste_dir(home, true)?;
    let dir_path = home.join(".cache").join("clotho").join("paste");

    let tmp_name = format!(".tmp-{}-{}", std::process::id(), rand_hex8());
    let c_tmp = CString::new(tmp_name.as_bytes()).map_err(|_| ("io_error", "invalid temp name".to_string()))?;

    let raw_file = unsafe {
        libc::openat(
            paste_fd.as_raw_fd(),
            c_tmp.as_ptr(),
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            0o600 as libc::c_uint,
        )
    };
    if raw_file < 0 {
        let err = std::io::Error::last_os_error();
        return Err(("io_error", format!("create temp file: {err}")));
    }
    let mut guard = UnlinkAtOnDrop { dir_fd: paste_fd.as_raw_fd(), name: Some(c_tmp.clone()) };
    {
        // SAFETY: `raw_file` is a freshly opened exclusive file descriptor.
        let mut f = unsafe { std::fs::File::from_raw_fd(raw_file) };
        f.write_all(data).map_err(|e| ("io_error", format!("write paste file: {e}")))?;
        f.flush().map_err(|e| ("io_error", format!("flush paste file: {e}")))?;
        if unsafe { libc::fchmod(f.as_raw_fd(), 0o600) } != 0 {
            let err = std::io::Error::last_os_error();
            return Err(("io_error", format!("fchmod paste file: {err}")));
        }
    }

    // Expose atomically via linkat on the verified dirfd (never overwrites existing files or
    // follows symlinks at the destination).
    for attempt in 0..8 {
        let cand_name = if attempt == 0 {
            name.to_string()
        } else {
            format!("{stem}-{}.{ext}", rand_hex8())
        };
        let c_cand = CString::new(cand_name.as_bytes()).map_err(|_| ("bad_request", "invalid name".to_string()))?;
        let rc = unsafe {
            libc::linkat(
                paste_fd.as_raw_fd(),
                c_tmp.as_ptr(),
                paste_fd.as_raw_fd(),
                c_cand.as_ptr(),
                0,
            )
        };
        if rc == 0 {
            // `guard` unlinks `tmp_name` via `unlinkat` before `paste_fd` drops.
            return Ok(dir_path.join(cand_name));
        }
        let err = std::io::Error::last_os_error();
        match err.raw_os_error() {
            Some(libc::EEXIST) => continue,
            Some(libc::ENOSYS | libc::EOPNOTSUPP | libc::EPERM) => {
                // Filesystem without hard links: renameat to a freshly randomized name.
                let fallback_name = format!("{stem}-{}.{ext}", rand_hex8());
                let c_fb = CString::new(fallback_name.as_bytes()).map_err(|_| ("io_error", "invalid fallback name".to_string()))?;
                if unsafe { libc::renameat(paste_fd.as_raw_fd(), c_tmp.as_ptr(), paste_fd.as_raw_fd(), c_fb.as_ptr()) } != 0 {
                    let re = std::io::Error::last_os_error();
                    return Err(("io_error", format!("rename paste file: {re}")));
                }
                guard.name = None;
                return Ok(dir_path.join(fallback_name));
            }
            _ => return Err(("io_error", format!("link paste file: {err}"))),
        }
    }
    Err(("io_error", "could not allocate unique paste file name".into()))
}

/// Remove regular files in `<home>/.cache/clotho/paste/` whose modification time is older than
/// `ttl`. Walks `.cache`/`clotho`/`paste` with `O_DIRECTORY | O_NOFOLLOW` + uid checks and
/// performs every `fstatat(AT_SYMLINK_NOFOLLOW)` and `unlinkat` strictly against the verified
/// directory descriptor (never following symlinks, never removing subdirectories, and only
/// unlinking regular files owned by `current_uid()`).
pub fn prune_expired_under_home(home: &Path, ttl: Duration) {
    let Ok(paste_fd) = open_verified_paste_dir(home, false) else { return };
    let dir_path = home.join(".cache").join("clotho").join("paste");
    let Ok(entries) = std::fs::read_dir(&dir_path) else { return };
    let now_secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    let me_uid = clotho_proto::platform::current_uid();

    for entry in entries.flatten() {
        let os_name = entry.file_name();
        let bytes = os_name.as_bytes();
        if bytes.is_empty() || bytes.contains(&b'/') || bytes.contains(&0) {
            continue;
        }
        let Ok(c_name) = CString::new(bytes) else { continue };
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstatat(paste_fd.as_raw_fd(), c_name.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW) } != 0 {
            continue;
        }
        if (st.st_mode & libc::S_IFMT) != libc::S_IFREG || st.st_uid != me_uid {
            continue;
        }
        if st.st_mtime < 0 {
            continue;
        }
        let age_secs = now_secs.saturating_sub(st.st_mtime as u64);
        let is_tmp = os_name.to_str().is_some_and(|n| n.starts_with(".tmp-"));
        let cutoff = if is_tmp { ttl.as_secs().min(3600) } else { ttl.as_secs() };
        if age_secs >= cutoff {
            unsafe {
                libc::unlinkat(paste_fd.as_raw_fd(), c_name.as_ptr(), 0);
            }
        }
    }
}

/// Trigger a throttled, non-blocking background prune of expired paste files (> 7 days old).
pub fn maybe_prune_background(home: PathBuf) {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    let last = LAST_PRUNE_SECS.load(Ordering::Relaxed);
    if now.saturating_sub(last) < PRUNE_INTERVAL_SECS {
        return;
    }
    if LAST_PRUNE_SECS
        .compare_exchange(last, now, Ordering::SeqCst, Ordering::Relaxed)
        .is_ok()
    {
        tokio::task::spawn_blocking(move || prune_expired_under_home(&home, PASTE_TTL));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn bracketed_paste_strips_embedded_and_nested_breakouts_in_linear_time() {
        // Basic breakout attempts: end marker, start marker, and C1 CSI.
        assert_eq!(
            encode_paste("safe\x1b[201~evil\x1b[200~more", true),
            b"\x1b[200~safeevilmore\x1b[201~"
        );
        assert_eq!(
            encode_paste("a\u{009b}201~b\u{009b}200~c", true),
            b"\x1b[200~abc\x1b[201~"
        );
        // Nested reconstruction attempt: removing the inner ESC[201~ must NOT leave an outer ESC[201~!
        let nested = "pre\x1b[20\x1b[201~1~rm -rf /";
        let out = encode_paste(nested, true);
        let body = &out[6..out.len() - 6];
        assert_eq!(out, b"\x1b[200~prerm -rf /\x1b[201~");
        assert!(!String::from_utf8_lossy(body).contains("\x1b[201~"));
        assert!(!String::from_utf8_lossy(body).contains("\x1b[200~"));

        // 50,000 nested breakout levels must run in linear time (< 1s) and strip completely.
        let t0 = std::time::Instant::now();
        let deep = format!("start{}{}end", "\x1b[20".repeat(50_000), "1~".repeat(50_000));
        let deep_out = encode_paste(&deep, true);
        assert_eq!(deep_out, b"\x1b[200~startend\x1b[201~");
        assert!(t0.elapsed() < Duration::from_secs(1), "O(N) stripper took {:?}", t0.elapsed());

        // UTF-8 preserved around C1 CSI markers.
        assert_eq!(encode_paste("héllo\u{009b}201~🚀", true), "\x1b[200~héllo🚀\x1b[201~".as_bytes());

        // CRLF and LF normalize to CR inside both bracketed and unbracketed paste.
        assert_eq!(encode_paste("a\r\nb\nc", true), b"\x1b[200~a\rb\rc\x1b[201~");
        assert_eq!(encode_paste("a\r\nb\nc", false), b"a\rb\rc");
        assert!(encode_paste("", true).is_empty());
        assert!(encode_paste("", false).is_empty());
    }

    #[test]
    fn validate_paste_name_hardening() {
        for ok in [
            "shot.png",
            "20261211-150102-a1b2c3.PNG",
            "photo.jpg",
            "photo.jpeg",
            "img.webp",
            "anim.gif",
            "notes.txt",
            "README.md",
            "data.json",
            "app.log",
            "my file (1).png",
        ] {
            assert!(validate_paste_name(ok).is_ok(), "should accept {ok}");
        }
        for bad in [
            "",
            ".png",
            ".hidden.png",
            "-flag.png",
            "../evil.png",
            "foo/../bar.png",
            "foo/bar.png",
            "foo\\bar.png",
            "a..b.png",
            "bad\x00.png",
            "bad\n.png",
            "bad\x1b[31m.png",
            "script.sh",
            "binary.exe",
            "noext",
            "archive.tar.gz",
            &format!("{}.png", "a".repeat(130)),
        ] {
            assert!(validate_paste_name(bad).is_err(), "should reject {bad:?}");
        }
    }

    #[test]
    fn decode_paste_base64_enforces_4mib_cap() {
        let small = base64::engine::general_purpose::STANDARD.encode(b"hello world");
        assert_eq!(decode_paste_base64(&small).unwrap(), b"hello world");
        assert!(decode_paste_base64("!!!not-base64!!!").is_err());

        let exact = base64::engine::general_purpose::STANDARD.encode(vec![0xAB; PASTE_FILE_MAX]);
        assert_eq!(decode_paste_base64(&exact).unwrap().len(), PASTE_FILE_MAX);

        let over = base64::engine::general_purpose::STANDARD.encode(vec![0xAB; PASTE_FILE_MAX + 1]);
        assert!(decode_paste_base64(&over).is_err());
    }

    #[test]
    fn shell_escape_path_quotes_metacharacters_and_strips_controls() {
        assert_eq!(
            shell_escape_path("/home/user/.cache/clotho/paste/shot.png"),
            "/home/user/.cache/clotho/paste/shot.png"
        );
        assert_eq!(
            shell_escape_path("/Users/jane doe/.cache/clotho/paste/my (1)$file.png"),
            r"/Users/jane\ doe/.cache/clotho/paste/my\ \(1\)\$file.png"
        );
        assert_eq!(
            shell_escape_path("/home/a\nb\x1bc/.cache/clotho/paste/x.png"),
            "/home/abc/.cache/clotho/paste/x.png"
        );
    }

    #[test]
    fn write_paste_file_hardens_modes_avoids_overwrite_and_refuses_all_three_symlink_segments() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let cache = home.join(".cache");
        std::fs::create_dir_all(&cache).unwrap();
        std::fs::set_permissions(&cache, std::fs::Permissions::from_mode(0o755)).unwrap();
        let dir = cache.join("clotho").join("paste");

        let p1 = write_paste_file_under_home(home, "shot.png", b"png-1").unwrap();
        assert_eq!(p1, dir.join("shot.png"));
        assert_eq!(std::fs::read(&p1).unwrap(), b"png-1");
        assert_eq!(std::fs::metadata(&p1).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
        assert_eq!(std::fs::metadata(dir.parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);
        // Existing ~/.cache permissions are NOT overwritten.
        assert_eq!(std::fs::metadata(&cache).unwrap().permissions().mode() & 0o777, 0o755);

        // Second write with the same name allocates a unique non-clobbering file.
        let p2 = write_paste_file_under_home(home, "shot.png", b"png-2").unwrap();
        assert_ne!(p1, p2);
        assert_eq!(p2.extension().and_then(|e| e.to_str()), Some("png"));
        assert_eq!(std::fs::read(&p1).unwrap(), b"png-1");
        assert_eq!(std::fs::read(&p2).unwrap(), b"png-2");
        assert_eq!(std::fs::metadata(&p2).unwrap().permissions().mode() & 0o777, 0o600);

        // 1. Symlinked `.cache` is refused.
        let s1 = tempfile::tempdir().unwrap();
        let target1 = s1.path().join("real");
        std::fs::create_dir_all(&target1).unwrap();
        std::os::unix::fs::symlink(&target1, s1.path().join(".cache")).unwrap();
        assert_eq!(write_paste_file_under_home(s1.path(), "shot.png", b"x").unwrap_err().0, "permission_denied");

        // 2. Symlinked `.cache/clotho` is refused.
        let s2 = tempfile::tempdir().unwrap();
        let target2 = s2.path().join("real");
        std::fs::create_dir_all(&target2).unwrap();
        std::fs::create_dir_all(s2.path().join(".cache")).unwrap();
        std::os::unix::fs::symlink(&target2, s2.path().join(".cache").join("clotho")).unwrap();
        assert_eq!(write_paste_file_under_home(s2.path(), "shot.png", b"x").unwrap_err().0, "permission_denied");

        // 3. Symlinked `.cache/clotho/paste` is refused.
        let s3 = tempfile::tempdir().unwrap();
        let target3 = s3.path().join("real");
        std::fs::create_dir_all(&target3).unwrap();
        std::fs::create_dir_all(s3.path().join(".cache").join("clotho")).unwrap();
        std::os::unix::fs::symlink(&target3, s3.path().join(".cache").join("clotho").join("paste")).unwrap();
        assert_eq!(write_paste_file_under_home(s3.path(), "shot.png", b"x").unwrap_err().0, "permission_denied");
    }

    #[test]
    fn prune_expired_removes_old_regular_files_and_preserves_symlinks_and_subdirs() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let dir = home.join(".cache").join("clotho").join("paste");
        let old = write_paste_file_under_home(home, "old.png", b"old").unwrap();
        let fresh = write_paste_file_under_home(home, "fresh.png", b"fresh").unwrap();

        // Create an outside target file, a symlink inside paste dir pointing to it, and a subdir.
        let outside = tmp.path().join("outside-keep.txt");
        std::fs::write(&outside, b"keep").unwrap();
        let symlink_in_paste = dir.join("link.txt");
        std::os::unix::fs::symlink(&outside, &symlink_in_paste).unwrap();
        let subdir = dir.join("subdir");
        std::fs::create_dir(&subdir).unwrap();

        // Backdate `old`, `outside`, and `subdir` to 8 days ago.
        let eight_days_ago = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
            .saturating_sub(8 * 24 * 3600) as libc::time_t;
        let times = [
            libc::timespec { tv_sec: eight_days_ago, tv_nsec: 0 },
            libc::timespec { tv_sec: eight_days_ago, tv_nsec: 0 },
        ];
        for p in [&old, &outside, &subdir] {
            let c_path = CString::new(p.to_str().unwrap()).unwrap();
            assert_eq!(unsafe { libc::utimensat(libc::AT_FDCWD, c_path.as_ptr(), times.as_ptr(), 0) }, 0);
        }
        // Also backdate the symlink itself (AT_SYMLINK_NOFOLLOW).
        let c_link = CString::new(symlink_in_paste.to_str().unwrap()).unwrap();
        let _ = unsafe { libc::utimensat(libc::AT_FDCWD, c_link.as_ptr(), times.as_ptr(), libc::AT_SYMLINK_NOFOLLOW) };

        prune_expired_under_home(home, PASTE_TTL);
        assert!(!old.exists(), "expired regular file must be removed");
        assert!(fresh.exists(), "fresh regular file must remain");
        assert!(std::fs::symlink_metadata(&symlink_in_paste).is_ok(), "symlink inside paste dir must not be removed");
        assert!(outside.exists(), "symlink target outside paste dir must not be touched");
        assert!(subdir.is_dir(), "subdirectory must not be removed");
    }
}
