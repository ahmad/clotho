//! Chunked terminal paste (`pane.paste`) and one-shot paste-to-file (`pane.paste_file`,
//! feature `pane.paste`, docs/protocol.md).

use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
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

/// Strip embedded bracketed-paste start/end markers (`ESC[200~`, `ESC[201~`, and 8-bit C1 CSI
/// equivalents) to a fixed point so nested sequences like `\x1b[20\x1b[201~1~` can never
/// reassemble a breakout sequence after a single pass.
pub fn strip_bracketed_paste_markers(text: &str) -> String {
    let mut s = text.to_string();
    loop {
        let next = s
            .replace("\x1b[201~", "")
            .replace("\x1b[200~", "")
            .replace("\u{009b}201~", "")
            .replace("\u{009b}200~", "");
        if next.len() == s.len() {
            return next;
        }
        s = next;
    }
}

/// Normalize CRLF and LF line endings to CR (`\r`), matching standard terminal paste behavior.
pub fn normalize_paste_newlines(text: &str) -> String {
    text.replace("\r\n", "\r").replace('\n', "\r")
}

/// Encode UTF-8 text for pasting into a PTY.
/// - Empty text returns an empty byte vector.
/// - Normalizes `\r\n` and `\n` to `\r`.
/// - When `bracketed` is true, strips any embedded bracketed-paste breakout markers to a fixed
///   point and wraps in `ESC[200~ ... ESC[201~`.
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

/// Resolve `~/.cache/clotho/paste` safely from `$HOME`.
pub fn paste_dir() -> Result<PathBuf, (&'static str, String)> {
    let home = std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .map(PathBuf::from)
        .ok_or(("io_error", "HOME is not set".to_string()))?;
    if !home.is_absolute() {
        return Err(("io_error", "HOME must be an absolute path".to_string()));
    }
    if let Some(s) = home.to_str() {
        if s.chars().any(|c| c.is_control() || c == '\u{2028}' || c == '\u{2029}') {
            return Err(("io_error", "HOME contains control characters".to_string()));
        }
    }
    Ok(home.join(".cache").join("clotho").join("paste"))
}

/// Create `dir` (`~/.cache/clotho/paste`) and its `clotho` parent with `0700` permissions,
/// refusing symlinks on either `clotho` or `paste`.
pub fn ensure_paste_dir(dir: &Path) -> Result<(), (&'static str, String)> {
    let parent = dir.parent().ok_or(("io_error", "invalid paste directory".to_string()))?;
    if let Some(grand) = parent.parent() {
        std::fs::create_dir_all(grand).map_err(|e| ("io_error", format!("{}: {e}", grand.display())))?;
    }
    ensure_private_dir(parent)?;
    ensure_private_dir(dir)?;
    Ok(())
}

fn ensure_private_dir(dir: &Path) -> Result<(), (&'static str, String)> {
    match std::fs::symlink_metadata(dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(("permission_denied", format!("{} must be a private directory, not a symlink", dir.display())));
            }
            if meta.mode() & 0o077 != 0 {
                std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
                    .map_err(|e| ("io_error", format!("{}: {e}", dir.display())))?;
            }
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            match std::fs::DirBuilder::new().mode(0o700).create(dir) {
                Ok(()) => {}
                Err(ce) if ce.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(ce) => return Err(("io_error", format!("{}: {ce}", dir.display()))),
            }
            let meta = std::fs::symlink_metadata(dir).map_err(|e| ("io_error", format!("{}: {e}", dir.display())))?;
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(("permission_denied", format!("{} must be a private directory, not a symlink", dir.display())));
            }
            if meta.mode() & 0o077 != 0 {
                std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
                    .map_err(|e| ("io_error", format!("{}: {e}", dir.display())))?;
            }
            Ok(())
        }
        Err(e) => Err(("io_error", format!("{}: {e}", dir.display()))),
    }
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

struct RemoveOnDrop(Option<PathBuf>);
impl Drop for RemoveOnDrop {
    fn drop(&mut self) {
        if let Some(p) = self.0.take() {
            let _ = std::fs::remove_file(p);
        }
    }
}

/// Atomically write `data` into `dir` under `name` (or `<stem>-<hex8>.<ext>` if `name` already
/// exists) with `0600` permissions, never following symlinks and never clobbering existing files.
pub fn write_paste_file_in(dir: &Path, name: &str, data: &[u8]) -> Result<PathBuf, (&'static str, String)> {
    let (stem, ext) = validate_paste_name(name).map_err(|m| ("bad_request", m))?;
    ensure_paste_dir(dir)?;

    let tmp_name = format!(".tmp-{}-{}", std::process::id(), rand_hex8());
    let tmp_path = dir.join(tmp_name);
    let mut guard = RemoveOnDrop(Some(tmp_path.clone()));
    {
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&tmp_path)
            .map_err(|e| ("io_error", format!("{}: {e}", tmp_path.display())))?;
        f.write_all(data).map_err(|e| ("io_error", format!("{}: {e}", tmp_path.display())))?;
        f.flush().map_err(|e| ("io_error", format!("{}: {e}", tmp_path.display())))?;
        f.set_permissions(std::fs::Permissions::from_mode(0o600))
            .map_err(|e| ("io_error", format!("{}: {e}", tmp_path.display())))?;
    }

    // Expose atomically without clobbering existing files or following symlinks at destination.
    for attempt in 0..8 {
        let candidate = if attempt == 0 {
            dir.join(name)
        } else {
            dir.join(format!("{stem}-{}.{ext}", rand_hex8()))
        };
        match std::fs::hard_link(&tmp_path, &candidate) {
            Ok(()) => {
                // Temp link removed cleanly when `guard` drops.
                return Ok(candidate);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e)
                if matches!(
                    e.raw_os_error(),
                    Some(libc::ENOSYS | libc::EOPNOTSUPP | libc::EPERM)
                ) =>
            {
                // Filesystem without hard links: rename to a freshly randomized non-colliding name.
                let fallback = dir.join(format!("{stem}-{}.{ext}", rand_hex8()));
                std::fs::rename(&tmp_path, &fallback)
                    .map_err(|re| ("io_error", format!("{}: {re}", fallback.display())))?;
                guard.0 = None;
                return Ok(fallback);
            }
            Err(e) => return Err(("io_error", format!("{}: {e}", candidate.display()))),
        }
    }
    Err(("io_error", "could not allocate unique paste file name".into()))
}

/// Remove regular files in `dir` whose modification time is older than `ttl`.
/// Never follows symlinks or deletes subdirectories.
pub fn prune_expired_in(dir: &Path, ttl: Duration) {
    let Ok(meta) = std::fs::symlink_metadata(dir) else { return };
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return;
    }
    let now = SystemTime::now();
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(m) = std::fs::symlink_metadata(&path) else { continue };
        if !m.file_type().is_file() {
            continue;
        }
        let Ok(modified) = m.modified() else { continue };
        let Ok(age) = now.duration_since(modified) else { continue };
        let is_tmp = entry.file_name().to_str().is_some_and(|n| n.starts_with(".tmp-"));
        let cutoff = if is_tmp { ttl.min(Duration::from_secs(3600)) } else { ttl };
        if age >= cutoff {
            let _ = std::fs::remove_file(&path);
        }
    }
}

/// Trigger a throttled, non-blocking background prune of expired paste files (> 7 days old).
pub fn maybe_prune_background(dir: PathBuf) {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    let last = LAST_PRUNE_SECS.load(Ordering::Relaxed);
    if now.saturating_sub(last) < PRUNE_INTERVAL_SECS {
        return;
    }
    if LAST_PRUNE_SECS
        .compare_exchange(last, now, Ordering::SeqCst, Ordering::Relaxed)
        .is_ok()
    {
        tokio::task::spawn_blocking(move || prune_expired_in(&dir, PASTE_TTL));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bracketed_paste_strips_embedded_and_nested_breakouts() {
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
    fn write_paste_file_sets_0600_and_0700_and_avoids_overwrite_and_symlinks() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join(".cache").join("clotho").join("paste");

        let p1 = write_paste_file_in(&dir, "shot.png", b"png-1").unwrap();
        assert_eq!(p1, dir.join("shot.png"));
        assert_eq!(std::fs::read(&p1).unwrap(), b"png-1");
        assert_eq!(std::fs::metadata(&p1).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
        assert_eq!(std::fs::metadata(dir.parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);

        // Second write with the same name allocates a unique non-clobbering file.
        let p2 = write_paste_file_in(&dir, "shot.png", b"png-2").unwrap();
        assert_ne!(p1, p2);
        assert!(p2.extension().and_then(|e| e.to_str()) == Some("png"));
        assert_eq!(std::fs::read(&p1).unwrap(), b"png-1");
        assert_eq!(std::fs::read(&p2).unwrap(), b"png-2");
        assert_eq!(std::fs::metadata(&p2).unwrap().permissions().mode() & 0o777, 0o600);

        // Symlinked paste dir is refused.
        let sym_root = tempfile::tempdir().unwrap();
        let target = sym_root.path().join("real");
        std::fs::create_dir_all(&target).unwrap();
        let link_parent = sym_root.path().join(".cache").join("clotho");
        std::fs::create_dir_all(&link_parent).unwrap();
        let link_dir = link_parent.join("paste");
        std::os::unix::fs::symlink(&target, &link_dir).unwrap();
        let err = write_paste_file_in(&link_dir, "shot.png", b"x").unwrap_err();
        assert_eq!(err.0, "permission_denied");
    }

    #[test]
    fn prune_expired_removes_old_files_only() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join(".cache").join("clotho").join("paste");
        let old = write_paste_file_in(&dir, "old.png", b"old").unwrap();
        let fresh = write_paste_file_in(&dir, "fresh.png", b"fresh").unwrap();
        // Set mtime of `old` to 8 days ago via utimensat.
        let eight_days_ago = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
            .saturating_sub(8 * 24 * 3600) as libc::time_t;
        let times = [
            libc::timespec { tv_sec: eight_days_ago, tv_nsec: 0 },
            libc::timespec { tv_sec: eight_days_ago, tv_nsec: 0 },
        ];
        let c_path = std::ffi::CString::new(old.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::utimensat(libc::AT_FDCWD, c_path.as_ptr(), times.as_ptr(), 0) }, 0);

        prune_expired_in(&dir, PASTE_TTL);
        assert!(!old.exists(), "expired file must be removed");
        assert!(fresh.exists(), "fresh file must remain");
    }
}
