use std::collections::HashMap;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use clotho_proto::{platform, read_frame, write_frame, Frame};
use serde_json::{json, Value};
use tokio::net::UnixStream;

// mimalloc on Linux, the system allocator on macOS (clothod::alloc), counting live bytes for
// `debug.stats`.
#[global_allocator]
static GLOBAL: clothod::alloc::Counting = clothod::alloc::Counting(clothod::alloc::INNER);

const USAGE: &str = "usage: clothod <command> [--runtime-dir DIR]

commands:
  serve      run the daemon in the foreground (starts the PTY holder if needed)

Only the default runtime dir holds a persistent instance. Anything else (tests, experiments)
needs --ephemeral[=SECS|exit]: it ends itself, and removes its dir, after SECS (default 600)
with no clients and no panes, or when its last client disconnects (exit).

  start      start the daemon in the background unless it is running; wait until it accepts
  stop       stop the daemon; shells keep running in the holder
  shutdown [--forget]
             stop the daemon, the holder and every shell; --forget also deletes the saved
             layout, so the next start doesn't restore it
  holder     run the PTY holder in the foreground (normally started by `serve`)
  status     print what is running: versions, pids, executables, sockets
             --print-socket: print only the client socket path (use this, don't compute it)
  upgrade    install this binary, then switch the running daemon to it (stop + start, shells
             are kept), retrying if something else restarts an older one; verifies the result
  install    copy this binary to the versioned install dir (unless there) and print its path
             --print-path: only print the path    --prune: also delete versions no daemon runs
  bridge     start the daemon if needed, then relay stdin/stdout to its socket (for
             `ssh host clothod bridge`). Exit codes as for `start`.
  report --state starting|running|waiting|done|error|clear [--message M] [--kind NAME]
         [--needs-user yes|no] [--session S]
             tell the daemon what the program in this pane does: an agent, or any script.
             NAME is the agent's kind (claude, codex, ..., or your own name); --needs-user says
             whether a finished step (done) needs you. Errors are printed: exit 2 for usage, 1
             when the report did not reach the pane's daemon.
  report <state> [--agent K] ... | --claude-hook | --antigravity-hook | --gemini-hook
         | --codex-notify JSON
             the same, from an agent's own hook (always silent, exit 0): a state word, Claude
             Code's, Antigravity's or Gemini CLI's hook JSON on stdin, or Codex's notify JSON
             as the argument
  hooks print|install|uninstall claude|codex|antigravity|copilot, hooks status
             agent status hooks in ~/.claude/settings.json, ~/.codex/config.toml,
             ~/.gemini/config/hooks.json and ~/.copilot/hooks/clotho.json. Gemini CLI hooks
             are retired: `hooks uninstall gemini` still removes them from
             ~/.gemini/settings.json
  shell-init zsh|bash|fish
             print an opt-in OSC 133 shell integration script (eval \"$(clothod shell-init zsh)\")
  service install|uninstall|status
             start the daemon at login: a LaunchAgent (macOS) or systemd user unit (Linux) that
             runs `<install dir>/current/clothod start` once per login and never restarts it.
             Linux needs lingering (`loginctl enable-linger`). Prints the status as JSON.
  ps         list every clothod process of this user (role, runtime dir, build, pid, age);
             anything not belonging to the default instance is marked extra
  summarize  read an agent's status as JSON on stdin (kind, state, message, and optional
             prompt, tool, tool_input, permission, tail) and print what a notification would
             say: the message cleaned of Markdown, the claude (Haiku) rewrite or why there is
             none, and whether the turn needs the user (the model's label, and the guess from
             the text)
  build-id [FILE]
             print the install id (<version>-<hash>) of FILE, or of this binary
  version    print the version and build id

The runtime dir (sockets, locks) defaults to $CLOTHOD_RUNTIME_DIR or the OS default.";

fn main() {
    clothod::alloc::tune();
    // Before any thread exists: reading the umask means setting it for a moment.
    clothod::fs::init_umask();
    match run() {
        Ok(()) => {}
        Err(e) => {
            eprintln!("clothod: {e:#}");
            let incompatible = format!("{e:#}").contains(clothod::daemon::INCOMPATIBLE);
            std::process::exit(if incompatible { clothod::daemon::EXIT_INCOMPATIBLE } else { 1 });
        }
    }
}

fn run() -> Result<()> {
    // Agent hooks: no runtime, and in the hooks' forms no argument checks and never an error;
    // only the by-hand `--state` form says what went wrong (see agents::report).
    let all: Vec<String> = std::env::args().skip(1).collect();
    if all.first().map(String::as_str) == Some("report") {
        std::process::exit(clothod::agents::report(&all[1..]));
    }
    if all.first().map(String::as_str) == Some("shell-init") {
        return clothod::shell::cli(&all[1..]);
    }
    if all.first().map(String::as_str) == Some("hooks") {
        let dir = platform::runtime_dir();
        // Hooks call <base>/current/clothod; make sure there is one (without adding a version).
        return clothod::agents::hooks(&all[1..], || {
            if platform::install_base().join("current").join("clothod").is_file() {
                Ok(())
            } else {
                install(&dir, false, false)
            }
        });
    }
    let mut args = std::env::args().skip(1);
    let mut command = None;
    let mut dir: Option<PathBuf> = None;
    let mut flags = Vec::new();
    while let Some(a) = args.next() {
        match a.as_str() {
            "--runtime-dir" => dir = Some(args.next().context("--runtime-dir needs a value")?.into()),
            "--print-path" | "--prune" | "--quiet" | "--print-socket" | "--print-builds" => flags.push(a),
            e if e == "--ephemeral" || e.starts_with("--ephemeral=") => {
                // Inherited by everything this starts (serve, holder); see platform::ephemeral.
                let v = e.strip_prefix("--ephemeral=").unwrap_or("1");
                std::env::set_var("CLOTHOD_EPHEMERAL", v);
            }
            "--resume-fd" => {
                flags.push(a);
                flags.push(args.next().context("--resume-fd needs a value")?);
            }
            _ if command.as_deref() == Some("build-id") => flags.push(a),
            "--forget" if command.as_deref() == Some("shutdown") => flags.push(a),
            _ if command.as_deref() == Some("service") && !a.starts_with('-') => flags.push(a),
            "-h" | "--help" => {
                println!("{USAGE}");
                return Ok(());
            }
            _ if command.is_none() => command = Some(a),
            _ => bail!("unexpected argument `{a}`\n\n{USAGE}"),
        }
    }
    let dir = dir.unwrap_or_else(platform::runtime_dir);
    let rt = tokio::runtime::Runtime::new()?;
    match command.as_deref().unwrap_or("serve") {
        "serve" => {
            platform::check_instance_allowed(&dir).map_err(anyhow::Error::msg)?;
            rt.block_on(clothod::daemon::serve(dir))
        }
        "holder" => {
            let resume = flags.iter().position(|f| f == "--resume-fd").and_then(|i| flags.get(i + 1)).and_then(|v| v.parse().ok());
            rt.block_on(clotho_holder::run(&dir, resume))
        }
        "holder-formats" => {
            // State formats this build's holder can resume from (in-place holder upgrades).
            // Tests can pretend otherwise with a file in the runtime dir.
            match std::fs::read_to_string(dir.join("CLOTHOD_TEST_HOLDER_FORMATS")) {
                Ok(f) => println!("{}", f.trim()),
                Err(_) => println!("{}", clotho_holder::STATE_FORMAT),
            }
            Ok(())
        }
        "start" => rt.block_on(start(dir, false)),
        // macOS, internal: what `start`'s launchd job runs (clothod::launchd).
        "spawn-serve" => spawn_serve(&dir).map(|_| ()),
        "bridge" => rt.block_on(bridge(dir)),
        "build-id" => {
            let file = flags.iter().find(|f| !f.starts_with("--")).map(PathBuf::from);
            println!("{}", build_id(&file.map_or_else(std::env::current_exe, Ok)?)?);
            Ok(())
        }
        "summarize" => rt.block_on(summarize()),
        "stop" => rt.block_on(call(dir, "daemon.stop", json!({}))),
        "shutdown" => {
            let forget = flags.iter().any(|f| f == "--forget");
            rt.block_on(call(dir.clone(), "daemon.shutdown", json!({"forget": forget})))?;
            // Also when no daemon was running to do it.
            if forget {
                // Only a layout the targeted instance owns: never the user's for a test dir.
                if let Some(path) = clothod::layout::owned_path(&dir) {
                    clothod::layout::forget(&path);
                }
            }
            Ok(())
        }
        "status" if flags.iter().any(|f| f == "--print-socket") => {
            // Clients ask instead of computing the path themselves.
            println!("{}", clothod::daemon::socket_path(&dir).display());
            Ok(())
        }
        "status" if flags.iter().any(|f| f == "--print-builds") => {
            // Machine-readable: what actually runs (serve=<build>, holder=<build>,
            // holder_outdated=true|false); nothing if no daemon answers.
            if let Some((_, serve, holder, capable)) = rt.block_on(running_builds(&dir)) {
                println!("serve={serve}\nholder={holder}\nholder_can_upgrade={capable}\nholder_outdated={}", holder != serve);
            }
            Ok(())
        }
        "status" => rt.block_on(status(dir)),
        "install" => install(&dir, flags.iter().any(|f| f == "--print-path"), flags.iter().any(|f| f == "--prune")),
        "upgrade" => rt.block_on(upgrade(dir)),
        "service" => {
            let op = flags.iter().find(|f| !f.starts_with("--")).map(String::as_str).unwrap_or("status");
            match clothod::service::request(&dir, op) {
                Ok(v) => {
                    println!("{}", serde_json::to_string_pretty(&v)?);
                    Ok(())
                }
                Err(e) => bail!("service {op}: {} ({})", e.message, e.code),
            }
        }
        "ps" => {
            ps();
            Ok(())
        }
        "version" => {
            println!("clothod {} ({})", env!("CARGO_PKG_VERSION"), build_id(&std::env::current_exe()?)?);
            Ok(())
        }
        other => bail!("unknown command `{other}`\n\n{USAGE}"),
    }
}

async fn connect(dir: &std::path::Path) -> std::io::Result<UnixStream> {
    UnixStream::connect(clothod::daemon::socket_path(dir)).await
}

async fn start(dir: PathBuf, quiet: bool) -> Result<()> {
    platform::check_socket_path(&clothod::daemon::socket_path(&dir)).map_err(anyhow::Error::msg)?;
    platform::check_instance_allowed(&dir).map_err(anyhow::Error::msg)?;
    if connect(&dir).await.is_ok() {
        // macOS: a serve started from an SSH session with nobody logged in at the Mac is stuck in
        // that session's namespace. Started in the login session (the login unit at console
        // login, the app), move it here: stop it and start again, as an upgrade does (the
        // holder and its shells stay where they are).
        let ours = platform::launchd_namespace();
        let theirs = hello_value(&dir).and_then(|h| h["namespace"].as_str().map(String::from));
        match (ours.as_deref(), theirs.as_deref()) {
            (Some("Aqua"), Some(ns)) if ns != "Aqua" => {
                eprintln!("clothod: the running daemon is in launchd namespace {ns}; restarting it in this login session (shells are kept)");
                std::env::set_var(UPGRADING_ENV, "1");
                call(dir.clone(), "daemon.stop", json!({})).await?;
            }
            _ => {
                if !quiet {
                    println!("clothod already running ({})", clothod::daemon::socket_path(&dir).display());
                }
                return Ok(());
            }
        }
    }
    // An upgrade is switching this instance to another build: its own `start` comes through
    // (CLOTHOD_UPGRADING), anything else (a client reconnecting, a login unit) waits for the
    // daemon it brings up instead of starting the build being replaced.
    if std::env::var_os(UPGRADING_ENV).is_none() && upgrade_running(&dir) {
        let deadline = Instant::now() + Duration::from_secs(60);
        while Instant::now() < deadline && upgrade_running(&dir) {
            if connect(&dir).await.is_ok() {
                if !quiet {
                    println!("clothod already running, just upgraded ({})", clothod::daemon::socket_path(&dir).display());
                }
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        if connect(&dir).await.is_ok() {
            return Ok(());
        }
    }
    // Running, but its socket was deleted (temp cleaner): have it rebind instead of starting a
    // second daemon. Or it is on its way out (told to stop: its socket goes first, its live file
    // a moment later): then wait for it to exit and start. An upgrade's own start knows the
    // daemon it finds was just stopped, so it doesn't ask that one to rebind.
    if let Some(pid) = clotho_proto::listen::live_instance(&platform::log_dir(&dir).join("clothod.live")) {
        let upgrading = std::env::var_os(UPGRADING_ENV).is_some();
        if !upgrading {
            clotho_proto::listen::poke(pid);
        }
        let deadline = Instant::now() + Duration::from_secs(if upgrading { 30 } else { 5 });
        let mut exited = false;
        while Instant::now() < deadline {
            if connect(&dir).await.is_ok() {
                if !quiet {
                    println!("clothod running, socket restored ({})", clothod::daemon::socket_path(&dir).display());
                }
                return Ok(());
            }
            // Gone, or its live file is (it removes that last, on its way out).
            if clotho_proto::listen::live_instance(&platform::log_dir(&dir).join("clothod.live")) != Some(pid) {
                exited = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        if !exited {
            bail!("clothod (pid {pid}) is running but its socket {} did not come back", clothod::daemon::socket_path(&dir).display());
        }
    }
    if let Some(warning) = platform::session_survival_warning() {
        eprintln!("clothod: warning: {warning}");
    }
    let log_dir = platform::log_dir(&dir);
    platform::ensure_private_dir(&log_dir)?;
    let log_path = log_dir.join("clothod.log");
    let log_start = std::fs::metadata(&log_path).map(|m| m.len()).unwrap_or(0);
    // macOS, from an SSH session: through launchd, into the login session's namespace.
    match clothod::launchd::how() {
        clothod::launchd::Launch::Launchd => return start_via_launchd(&dir, &log_path, log_start, quiet).await,
        clothod::launchd::Launch::Stuck(warning) => eprintln!("clothod: warning: {warning}"),
        clothod::launchd::Launch::Direct => {}
    }
    let mut cmd = serve_command(&dir, &log_path)?;
    // With a systemd unit, the command we run is systemd-run, which exits once the unit started
    // (and the daemon's output goes to the journal, not our log).
    let via_systemd = platform::needs_systemd_unit();
    let mut child = cmd.spawn().context("starting clothod")?;
    let mut launcher_done = false;
    let mut wait = StartWait::new(&dir);
    loop {
        if connect(&dir).await.is_ok() {
            if !quiet {
                println!("clothod started ({})", clothod::daemon::socket_path(&dir).display());
            }
            return Ok(());
        }
        if !launcher_done {
            if let Some(status) = child.try_wait()? {
                if via_systemd && status.success() {
                    launcher_done = true;
                    continue;
                }
                // It exited: show why (its error is the last thing it logged).
                let log = std::fs::read(&log_path).unwrap_or_default();
                let tail = String::from_utf8_lossy(&log[(log_start as usize).min(log.len())..]).trim().to_string();
                if status.code() == Some(clothod::daemon::EXIT_INCOMPATIBLE) {
                    eprintln!("{tail}");
                    std::process::exit(clothod::daemon::EXIT_INCOMPATIBLE);
                }
                // Ours lost the lock to a serve that is still starting (recovering its panes):
                // that one is the daemon, so wait for it like for our own.
                if starting_serve(&dir).is_none() {
                    bail!("clothod exited ({status}):\n{tail}");
                }
                launcher_done = true;
                continue;
            }
        }
        if !wait.go_on(&dir, (!launcher_done).then(|| child.id())) {
            return Err(wait.failure(&log_path));
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

/// A `serve` of this runtime dir that runs but may not answer yet: it holds `clothod.lock`
/// while it recovers its panes, and binds the socket only after that.
struct StartingServe {
    pid: u32,
    /// The build of its executable (`unknown` if that can't be read).
    build: String,
    /// The pid is the one written in `clothod.lock`. Builds before the lock carried a pid are
    /// found by the process scan only, and are never signalled.
    from_lock: bool,
}

/// The serve of `dir`, reachable or not: the pid in `clothod.lock` if that is a live clothod
/// serve, else (older builds write no pid) a `serve` for this dir among this user's clothod
/// processes, as `ps` finds them. Never the holder, and never by probing the lock.
fn starting_serve(dir: &std::path::Path) -> Option<StartingServe> {
    let me = std::process::id();
    let holder: Option<u32> = std::fs::read_to_string(dir.join("holder.pid")).ok().and_then(|p| p.trim().parse().ok());
    let serves: Vec<(platform::ProcInfo, Option<PathBuf>)> = clothod_processes()
        .into_iter()
        .filter(|p| p.pid != me && Some(p.pid) != holder && p.args.get(1).is_some_and(|a| a == "serve"))
        .map(|p| {
            let runtime = process_runtime_dir(&p);
            (p, runtime)
        })
        .collect();
    let here = |d: &Option<PathBuf>| d.as_deref().is_some_and(|d| d == dir || same_file(d, dir));
    let found = |p: &platform::ProcInfo, from_lock: bool| {
        let build = p.exe.as_ref().and_then(|e| build_id(&e.canonicalize().unwrap_or_else(|_| e.clone())).ok());
        StartingServe { pid: p.pid, build: build.unwrap_or_else(|| "unknown".into()), from_lock }
    };
    // The lock file is in this dir, so a serve whose dir can't be read (macOS, another
    // environment) still counts; one known to serve another dir is a reused pid.
    if let Some(pid) = clotho_proto::listen::lock_pid(&dir.join("clothod.lock")) {
        if let Some((p, runtime)) = serves.iter().find(|(p, _)| p.pid == pid) {
            if runtime.is_none() || here(runtime) {
                return Some(found(p, true));
            }
        }
    }
    serves.iter().find(|(_, runtime)| here(runtime)).map(|(p, _)| found(p, false))
}

/// How long to wait for a serve that is alive but not answering: 600 s for an upgrade (a
/// daemon with many panes takes a while to recover them on a loaded machine), 60 s otherwise.
/// Tests set it in milliseconds in `<dir>/CLOTHOD_TEST_UPGRADE_WAIT_MS`.
fn wait_ceiling(dir: &std::path::Path, upgrading: bool) -> Duration {
    match std::fs::read_to_string(dir.join("CLOTHOD_TEST_UPGRADE_WAIT_MS")).ok().and_then(|v| v.trim().parse().ok()) {
        Some(ms) => Duration::from_millis(ms),
        None => Duration::from_secs(if upgrading { 600 } else { 60 }),
    }
}

/// The last lines of the log written since `start` (a byte offset), for an error message.
fn log_tail(log_path: &std::path::Path, start: u64) -> String {
    let log = std::fs::read(log_path).unwrap_or_default();
    let text = String::from_utf8_lossy(&log[(start as usize).min(log.len())..]).trim().to_string();
    if text.is_empty() {
        return format!("(nothing logged in {})", log_path.display());
    }
    let lines: Vec<&str> = text.lines().collect();
    lines[lines.len().saturating_sub(5)..].join("\n")
}

/// `start`'s wait for the serve it started: 10 s for one to appear, then for as long as one is
/// alive (ours, or the one that holds the lock), up to the ceiling, saying so every 10 s.
struct StartWait {
    began: Instant,
    appear: Duration,
    ceiling: Duration,
    checked: Option<Instant>,
    seen: Option<StartingServe>,
    noted: u64,
}

impl StartWait {
    fn new(dir: &std::path::Path) -> StartWait {
        let ceiling = wait_ceiling(dir, std::env::var_os(UPGRADING_ENV).is_some());
        StartWait { began: Instant::now(), appear: Duration::from_secs(10).min(ceiling), ceiling, checked: None, seen: None, noted: 0 }
    }

    /// Whether to wait on. `ours` is the serve this `start` spawned, while it runs.
    fn go_on(&mut self, dir: &std::path::Path, ours: Option<u32>) -> bool {
        let waited = self.began.elapsed();
        if waited < self.appear {
            return true;
        }
        // The process scan is not free: a few times a second is enough.
        if waited >= self.ceiling || self.checked.is_none_or(|c| c.elapsed() >= Duration::from_millis(250)) {
            self.seen = starting_serve(dir);
            self.checked = Some(Instant::now());
        }
        if waited >= self.ceiling {
            return false;
        }
        let Some(pid) = self.seen.as_ref().map(|s| s.pid).or(ours) else {
            return false;
        };
        let secs = waited.as_secs();
        if secs >= self.noted + 10 {
            self.noted = secs - secs % 10;
            eprintln!("clothod: waiting for clothod {pid} to recover its panes ({secs} s)");
        }
        true
    }

    /// Why the wait ended without a daemon.
    fn failure(&self, log_path: &std::path::Path) -> anyhow::Error {
        match &self.seen {
            Some(s) => anyhow::anyhow!(
                "clothod (pid {}, build {}) was still starting after {} s; see {}",
                s.pid,
                s.build,
                self.began.elapsed().as_secs(),
                log_path.display()
            ),
            None => anyhow::anyhow!("clothod did not start; see {}", log_path.display()),
        }
    }
}

/// `clothod serve --runtime-dir dir`, detached (own session, output to the log).
fn serve_command(dir: &std::path::Path, log_path: &std::path::Path) -> Result<std::process::Command> {
    let log = std::fs::OpenOptions::new().create(true).append(true).open(log_path)?;
    let mut cmd = clothod::session_independent_command(&std::env::current_exe()?);
    cmd.arg("serve").arg("--runtime-dir").arg(dir);
    clothod::detach(&mut cmd, log)?;
    Ok(cmd)
}

/// The launchd job's side: detach serve and exit (the job is unloaded right after).
fn spawn_serve(dir: &std::path::Path) -> Result<std::process::Child> {
    let log_dir = platform::log_dir(dir);
    platform::ensure_private_dir(&log_dir)?;
    Ok(serve_command(dir, &log_dir.join("clothod.log"))?.spawn()?)
}

/// `start` through a one-off launchd job in the login session's domain: wait for the socket as
/// usual; the job and its plist go whatever happens.
async fn start_via_launchd(dir: &std::path::Path, log_path: &std::path::Path, log_start: u64, quiet: bool) -> Result<()> {
    let job = clothod::launchd::Job::launch(&std::env::current_exe()?, dir, log_path).context("starting clothod through launchd")?;
    let mut wait = StartWait::new(dir);
    loop {
        if connect(dir).await.is_ok() {
            drop(job);
            if !quiet {
                println!("clothod started ({})", clothod::daemon::socket_path(dir).display());
            }
            return Ok(());
        }
        // The serve is the job's grandchild: only the lock and the process list show it.
        if !wait.go_on(dir, None) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    drop(job);
    let log = std::fs::read(log_path).unwrap_or_default();
    let tail = String::from_utf8_lossy(&log[(log_start as usize).min(log.len())..]).trim().to_string();
    if tail.contains(clothod::daemon::INCOMPATIBLE) {
        eprintln!("{tail}");
        std::process::exit(clothod::daemon::EXIT_INCOMPATIBLE);
    }
    if wait.seen.is_some() {
        return Err(wait.failure(log_path));
    }
    bail!("clothod did not start through launchd; see {}:\n{tail}", log_path.display())
}

async fn call(dir: PathBuf, method: &str, params: Value) -> Result<()> {
    let mut s = match connect(&dir).await {
        Ok(s) => s,
        Err(_) if method == "daemon.shutdown" => return shutdown_holder(&dir).await,
        Err(_) => {
            println!("clothod is not running");
            return Ok(());
        }
    };
    let hello = json!({"id": 1, "method": "hello", "params": {"protocol": clotho_proto::PROTOCOL, "client": "clothod-cli"}});
    // A listening socket accepts even when the daemon behind it never answers (stopped,
    // wedged, exiting): bounded, so a command against it fails instead of hanging.
    let exchange = async {
        write_frame(&mut s, &Frame::Json(hello)).await?;
        write_frame(&mut s, &Frame::Json(json!({"id": 2, "method": method, "params": params}))).await?;
        while let Some(f) = read_frame(&mut s).await? {
            if let Frame::Json(v) = f {
                if v["id"] == 2 {
                    if let Some(e) = v.get("error") {
                        bail!("{method}: {e}");
                    }
                    break;
                }
            }
        }
        Ok(())
    };
    let limit = client_timeout();
    tokio::time::timeout(limit, exchange).await.map_err(|_| no_answer(&dir, limit))??;
    // Wait for the daemon (and on shutdown the holder) to go away, so a `start` right after
    // gets a fresh instance rather than a dying one.
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline && connect(&dir).await.is_ok() {
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    if method == "daemon.shutdown" {
        wait_holder_gone(&dir).await;
    }
    println!("{method}: done");
    Ok(())
}

/// How long `stop`, `shutdown` and `status` wait for the daemon's reply: 15 s, or
/// $CLOTHOD_CLIENT_TIMEOUT seconds (tests).
fn client_timeout() -> Duration {
    std::env::var("CLOTHOD_CLIENT_TIMEOUT").ok().and_then(|v| v.parse::<f64>().ok()).filter(|v| *v > 0.0).map_or(Duration::from_secs(15), Duration::from_secs_f64)
}

fn no_answer(dir: &std::path::Path, limit: Duration) -> anyhow::Error {
    anyhow::anyhow!("clothod at {} did not answer within {} s", dir.display(), limit.as_secs_f64())
}

async fn status(dir: PathBuf) -> Result<()> {
    let sock = clothod::daemon::socket_path(&dir);
    println!("this binary: clothod {} ({})", env!("CARGO_PKG_VERSION"), std::env::current_exe()?.display());
    if let Ok(mut s) = connect(&dir).await {
        let hello = json!({"id": 1, "method": "hello", "params": {"protocol": clotho_proto::PROTOCOL, "client": "clothod-status"}});
        let limit = client_timeout();
        let reply = tokio::time::timeout(limit, async {
            write_frame(&mut s, &Frame::Json(hello)).await?;
            read_frame(&mut s).await
        })
        .await
        .map_err(|_| no_answer(&dir, limit))??;
        if let Some(Frame::Json(v)) = reply {
            let r = &v["result"];
            let h = &r["holder"];
            println!("daemon: running, pid {}, version {}, {} ({})", r["pid"], r["version"].as_str().unwrap_or("?"), r["exe"].as_str().unwrap_or("?"), sock.display());
            println!(
                "holder: running, pid {}, version {}, holder protocol {}, {}",
                h["pid"],
                h["version"].as_str().unwrap_or("?"),
                h["protocol"],
                h["exe"].as_str().unwrap_or("?")
            );
            println!("instance: {}", r["instance"].as_str().unwrap_or("?"));
            return Ok(());
        }
    }
    let running = false;
    // Connecting to the holder would look like a new logic process; check its lock instead.
    let holder = std::fs::File::open(dir.join("holder.lock"))
        .map(|f| nix::fcntl::Flock::lock(f, nix::fcntl::FlockArg::LockSharedNonblock).is_err())
        .unwrap_or(false);
    println!("daemon: {} ({})", if running { "running" } else { "stopped" }, sock.display());
    match (holder, std::fs::read_to_string(dir.join("holder.pid")).ok().and_then(|p| p.trim().parse::<u32>().ok())) {
        (true, Some(pid)) => {
            let exe = platform::process_exe(pid).map(|p| p.display().to_string()).unwrap_or_else(|| "?".into());
            println!("holder: running, pid {pid}, {exe}");
        }
        (true, None) => println!("holder: running"),
        (false, _) => println!("holder: stopped"),
    }
    Ok(())
}

/// `shutdown` with no logic process: tell the holder directly (shells end with it).
async fn shutdown_holder(dir: &std::path::Path) -> Result<()> {
    use clotho_proto::holder::{ToHolder, HOLDER_PROTOCOL};
    let Ok(mut s) = UnixStream::connect(clotho_holder::socket_path(dir)).await else {
        println!("clothod is not running");
        return Ok(());
    };
    for msg in [ToHolder::Hello { protocol: HOLDER_PROTOCOL, version: Some(env!("CARGO_PKG_VERSION").into()) }, ToHolder::Shutdown] {
        write_frame(&mut s, &Frame::Json(serde_json::to_value(msg)?)).await?;
    }
    wait_holder_gone(dir).await;
    println!("daemon.shutdown: holder stopped");
    Ok(())
}

/// FNV-1a over the file: identifies a build, so two builds with one version number get
/// separate install dirs. Not a security measure.
/// `clothod summarize`: what clothod::summary makes of one status, for checking it by hand.
async fn summarize() -> Result<()> {
    use std::io::Read;
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text)?;
    let v: Value = serde_json::from_str(&text).context("stdin must be a JSON object")?;
    let s = |k: &str| v.get(k).and_then(Value::as_str).map(String::from);
    let input = clothod::summary::Input {
        kind: s("kind").unwrap_or_else(|| "claude".into()),
        state: s("state").unwrap_or_else(|| "done".into()),
        message: s("message"),
        prompt: s("prompt"),
        tool: s("tool"),
        tool_input: s("tool_input"),
        permission: v.get("permission").and_then(Value::as_bool).unwrap_or(false),
        tail: s("tail"),
    };
    let guess = clothod::summary::needs_user_guess(input.message.as_deref(), input.tail.as_deref());
    let plain = input.message.as_deref().map(clothod::summary::plain);
    let scratch = std::env::temp_dir().join(format!("clothod-summarize-{}", std::process::id()));
    std::fs::create_dir_all(&scratch)?;
    let started = std::time::Instant::now();
    let rewrite = match clothod::summary::program() {
        None => Err("no claude found (or an ephemeral instance without CLOTHOD_SUMMARIZER)".to_string()),
        Some(p) => clothod::summary::Summarizer::new(&scratch, true).rewrite(&p, &input).await,
    };
    let _ = std::fs::remove_dir_all(&scratch);
    let out = match rewrite {
        Ok(r) => json!({"plain": plain, "rewrite": r.text, "needs_user": r.needs_user, "needs_user_guess": guess, "ms": started.elapsed().as_millis() as u64}),
        Err(e) => json!({"plain": plain, "error": e, "needs_user_guess": guess, "ms": started.elapsed().as_millis() as u64}),
    };
    println!("{}", serde_json::to_string_pretty(&out)?);
    Ok(())
}

fn build_id(path: &std::path::Path) -> Result<String> {
    Ok(platform::build_id(path)?)
}

/// `clothod install`: put this binary at `<install_base>/<version>-<hash>/clothod` (atomically)
/// and print that path. Clients install their bundled binary this way and run it from there,
/// so replacing the bundle never touches a running holder's executable.
fn install(dir: &std::path::Path, print_only: bool, prune: bool) -> Result<()> {
    let target = install_path(dir, print_only, prune)?;
    println!("{}", target.display());
    Ok(())
}

/// Installed version dirs (`<version>-<hash>`) under `base`.
fn installed_versions(base: &std::path::Path) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_dir(base)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n != "current" && !n.starts_with('.') && base.join(n).join("clothod").is_file())
        .collect();
    v.sort();
    v
}

/// Copy this binary to `<base>/<id>/clothod` (atomically) unless it is there. Doesn't touch
/// `current` or other versions.
fn place_self(base: &std::path::Path) -> Result<(String, PathBuf)> {
    let exe = std::env::current_exe()?;
    let id = build_id(&exe)?;
    let target = base.join(&id).join("clothod");
    if !target.exists() {
        std::fs::create_dir_all(base.join(&id))?;
        let tmp = base.join(&id).join(format!(".clothod.{}", std::process::id()));
        std::fs::copy(&exe, &tmp)?;
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755))?;
        std::fs::rename(&tmp, &target)?;
    }
    Ok((id, target))
}

/// Delete every version dir except `keep_id` and any build a live clothod process of this user
/// runs (which only a full restart can retire).
fn remove_other_versions(base: &std::path::Path, keep_id: &str) {
    // Only a serve or holder keeps a version: it may exec its binary again. Anything else (an
    // app's `bridge` that reconnected from the old build mid-upgrade, a `report` from a hook)
    // runs fine from a deleted file, and keeping its version would leave two installed.
    let daemons = || -> Vec<PathBuf> {
        clothod_processes()
            .into_iter()
            .filter(|p| p.args.get(1).is_some_and(|a| a == "serve" || a == "holder"))
            .filter_map(|p| p.exe)
            .collect()
    };
    // A daemon that just switched can still show its old executable for a moment.
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        let live = daemons();
        let mut kept = false;
        for v in installed_versions(base) {
            if v == keep_id {
                continue;
            }
            let bin = base.join(&v).join("clothod");
            if live.iter().any(|l| same_file(l, &bin)) {
                kept = true;
                continue;
            }
            let _ = std::fs::remove_dir_all(base.join(&v));
        }
        if !kept || std::time::Instant::now() >= deadline {
            return;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// `clothod install`: one version per machine. Installs this build only if nothing is
/// installed yet (or it already is); a different installed version means `upgrade`, which
/// switches the running daemon and removes the old one.
fn install_path(_dir: &std::path::Path, print_only: bool, prune: bool) -> Result<PathBuf> {
    let base = platform::install_base();
    let id = build_id(&std::env::current_exe()?)?;
    let target = base.join(&id).join("clothod");
    if print_only {
        return Ok(target);
    }
    let others: Vec<String> = installed_versions(&base).into_iter().filter(|v| *v != id).collect();
    if !target.exists() && !others.is_empty() {
        bail!(
            "clothod {} is installed; installing {id} as well would leave two versions. \
             Use `clothod upgrade` to switch to this build (shells are kept).",
            others.join(", ")
        );
    }
    place_self(&base)?;
    // `current` is the installed build's, and only `upgrade` moves it once another version is
    // there: in the middle of an upgrade the old and the new dir both exist, and an app
    // installing its bundled (old) build before each start would point `current` back at the
    // build being replaced. A first install (or one from before `current` existed) sets it.
    let have_current = base.join("current").join("clothod").is_file();
    if others.is_empty() || !have_current {
        point_current_at(&base, &id)?;
    }
    if prune {
        remove_other_versions(&base, &id);
    }
    Ok(target)
}

/// `clothod bridge`: the remote end of `ssh host clothod bridge`. Makes sure the daemon runs,
/// then copies bytes between stdio and the daemon socket until either side closes. Nothing but
/// protocol bytes may ever go to stdout.
async fn bridge(dir: PathBuf) -> Result<()> {
    start(dir.clone(), true).await?;
    let sock = connect(&dir).await.context("connecting to clothod")?;
    let (mut srd, mut swr) = sock.into_split();
    let mut stdin = tokio::io::stdin();
    let mut stdout = tokio::io::stdout();
    let up = async {
        let r = tokio::io::copy(&mut stdin, &mut swr).await;
        let _ = tokio::io::AsyncWriteExt::shutdown(&mut swr).await;
        r
    };
    let down = async {
        let r = tokio::io::copy(&mut srd, &mut stdout).await;
        let _ = tokio::io::AsyncWriteExt::flush(&mut stdout).await;
        r
    };
    // Either direction ending ends the bridge: the client hung up, or the daemon went away.
    // Exit right here: the runtime would otherwise wait at shutdown for the blocking thread that
    // reads stdin, keeping ssh (and the client's view of the link) alive after the daemon died.
    let daemon_gone = tokio::select! {
        _ = up => false,
        _ = down => true,
    };
    if daemon_gone {
        eprintln!("clothod bridge: the daemon closed the connection");
        std::process::exit(EXIT_DAEMON_GONE);
    }
    std::process::exit(0);
}

/// `clothod bridge` exit code when the daemon side closed (the client should reconnect).
const EXIT_DAEMON_GONE: i32 = 2;

/// Until the holder's lock is free (it exited), up to 5 s.
async fn wait_holder_gone(dir: &std::path::Path) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        let held = std::fs::File::open(dir.join("holder.lock"))
            .map(|f| nix::fcntl::Flock::lock(f, nix::fcntl::FlockArg::LockSharedNonblock).is_err())
            .unwrap_or(false);
        if !held {
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

/// `<base>/current` -> `<id>` (relative, replaced atomically): a path that always runs the
/// newest installed build. Agent hooks call `<base>/current/clothod report`.
fn point_current_at(base: &std::path::Path, id: &str) -> Result<()> {
    let link = base.join("current");
    if std::fs::read_link(&link).ok().as_deref() == Some(std::path::Path::new(id)) {
        return Ok(());
    }
    let tmp = base.join(format!(".current.{}", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    std::os::unix::fs::symlink(id, &tmp)?;
    std::fs::rename(&tmp, &link)?;
    Ok(())
}


fn same_file(a: &std::path::Path, b: &std::path::Path) -> bool {
    a.canonicalize().ok().zip(b.canonicalize().ok()).is_some_and(|(x, y)| x == y)
}

/// The daemon's own build and its holder's, from `hello`: (serve exe, serve build, holder
/// build, holder can upgrade in place).
async fn running_builds(dir: &std::path::Path) -> Option<(PathBuf, String, String, bool)> {
    let mut s = connect(dir).await.ok()?;
    let hello = json!({"id": 1, "method": "hello", "params": {"protocol": clotho_proto::PROTOCOL, "client": "clothod-upgrade"}});
    write_frame(&mut s, &Frame::Json(hello)).await.ok()?;
    let v = match tokio::time::timeout(Duration::from_secs(5), read_frame(&mut s)).await {
        Ok(Ok(Some(Frame::Json(v)))) => v,
        _ => return None,
    };
    let r = &v["result"];
    Some((
        PathBuf::from(r["exe"].as_str()?),
        r["build"].as_str().unwrap_or_default().to_string(),
        r["holder"]["build"].as_str().unwrap_or_default().to_string(),
        r["holder"]["can_upgrade"].as_bool().unwrap_or(false),
    ))
}

/// Set for the `start` an upgrade runs itself, which must not wait for its own upgrade.
const UPGRADING_ENV: &str = "CLOTHOD_UPGRADING";

fn upgrade_lock_path(dir: &std::path::Path) -> PathBuf {
    dir.join("upgrade.lock")
}

/// Whether an upgrade of this instance is in progress: it holds `upgrade.lock` (released when it
/// exits, also if it crashes).
fn upgrade_running(dir: &std::path::Path) -> bool {
    std::fs::File::open(upgrade_lock_path(dir))
        .map(|f| nix::fcntl::Flock::lock(f, nix::fcntl::FlockArg::LockSharedNonblock).is_err())
        .unwrap_or(false)
}

/// How often `switch_to` stops another build that came up before it gives up.
const MAX_STOPS: u32 = 5;

/// Make `exe` the running logic process (its start upgrades a capable holder to it), following
/// a serve that is still starting instead of starting a second one, and stopping another build
/// that something else revives. Returns whether the holder runs `exe` too.
async fn switch_to(dir: &std::path::Path, exe: &std::path::Path) -> Result<bool> {
    let want = build_id(exe)?;
    let began = Instant::now();
    let ceiling = wait_ceiling(dir, true);
    let log_path = platform::log_dir(dir).join("clothod.log");
    let log_len = || std::fs::metadata(&log_path).map(|m| m.len()).unwrap_or(0);
    let mut log_start = log_len();
    // Only stops of another build count. A daemon that holds the lock but is still starting
    // (slow with many panes, or on a loaded machine) isn't reachable yet: that is waited for.
    let mut stops = 0;
    // The serve just told to stop: on its way out, not starting.
    let mut stopped: Option<u32> = None;
    let mut failed_starts = 0;
    let mut noted = 0;
    loop {
        match running_builds(dir).await {
            // By build, not path: a serve started through `current` reports that symlink as its
            // executable on macOS, and `current` may already point at `exe` while the old build
            // still runs.
            Some((_, serve, holder, _)) if serve == want => {
                // Started by us (or already right): the holder followed unless it can't.
                return Ok(holder == want);
            }
            Some((cur, serve, ..)) => {
                let pid = starting_serve(dir).map(|s| s.pid);
                if stops >= MAX_STOPS {
                    bail!(
                        "another clothod keeps getting started: another build ({serve}, pid {}) was started {stops} times during the switch; \
                         {} is installed but not running",
                        pid.map_or_else(|| "?".to_string(), |p| p.to_string()),
                        exe.display()
                    );
                }
                stops += 1;
                eprintln!("clothod: switching from {} (attempt {stops})", cur.display());
                call(dir.to_path_buf(), "daemon.stop", json!({})).await?;
                stopped = pid;
            }
            None => {}
        }
        let starting = starting_serve(dir);
        let waited = began.elapsed();
        if waited >= ceiling {
            return Err(switch_gave_up(starting, &want, waited, &log_path, log_start).await);
        }
        match starting {
            // Alive but not answering yet: never start a second one next to it. The wanted
            // build is waited for; another build too, and stopped above once it answers.
            Some(s) if Some(s.pid) != stopped => {
                let secs = waited.as_secs();
                if secs >= noted + 10 {
                    noted = secs - secs % 10;
                    eprintln!("clothod: waiting for clothod {} to recover its panes ({secs} s)", s.pid);
                }
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
            // No serve (or only the one just stopped, which `start` waits out): start the new
            // build right away to keep the window for a racing old `start` small. It returns
            // once the daemon answers, or with what it saw.
            _ => {
                log_start = log_len();
                let status = std::process::Command::new(exe)
                    .arg("start")
                    .arg("--runtime-dir")
                    .arg(dir)
                    .env(UPGRADING_ENV, std::process::id().to_string())
                    .stdout(std::process::Stdio::null())
                    .status()?;
                if status.code() == Some(clothod::daemon::EXIT_INCOMPATIBLE) {
                    std::process::exit(clothod::daemon::EXIT_INCOMPATIBLE);
                }
                if status.success() || starting_serve(dir).is_some() {
                    failed_starts = 0;
                } else {
                    // It failed and left no serve behind: the serve itself gave up.
                    failed_starts += 1;
                    if failed_starts >= 3 {
                        bail!("the new clothod exited while starting: {}", log_tail(&log_path, log_start));
                    }
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
}

/// `switch_to` at its ceiling: say what was seen. A wanted build that is still starting is
/// ended (SIGTERM), so that a rollback can take the lock, but only when its pid is the one in
/// the lock file: a pid found by the process scan is never signalled. The holder, where the
/// shells live, is never signalled either.
async fn switch_gave_up(starting: Option<StartingServe>, want: &str, waited: Duration, log_path: &std::path::Path, log_start: u64) -> anyhow::Error {
    let secs = waited.as_secs();
    match starting {
        Some(s) if s.build == want => {
            let mut note = "";
            if s.from_lock {
                unsafe {
                    libc::kill(s.pid as libc::pid_t, libc::SIGTERM);
                }
                // Its lock goes with it.
                let deadline = Instant::now() + Duration::from_secs(10);
                while Instant::now() < deadline && platform::process_alive(s.pid) {
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
                if platform::process_alive(s.pid) {
                    note = "; it was told to end (SIGTERM) and has not yet";
                }
            } else {
                note = "; it was left running";
            }
            anyhow::anyhow!("the new clothod (pid {}, build {}) was still starting after {secs} s{note}", s.pid, s.build)
        }
        Some(s) => anyhow::anyhow!("another build ({}, pid {}) was still starting after {secs} s", s.build, s.pid),
        None => anyhow::anyhow!("the new clothod exited while starting: {}", log_tail(log_path, log_start)),
    }
}

/// `clothod upgrade`: move this machine to this build, all or nothing. Install it next to the
/// current one, switch serve (whose start upgrades a capable holder in place, shells kept),
/// verify, then make it the only installed version. On failure, go back to the old build and
/// remove the new one.
async fn upgrade(dir: PathBuf) -> Result<()> {
    let base = platform::install_base();
    let had = installed_versions(&base);
    let old_current = std::fs::read_link(base.join("current")).ok();
    let (id, target) = place_self(&base)?;
    // The old serve's executable, resolved now: it may be `current`, which moves below.
    let before = running_builds(&dir).await.map(|(exe, ..)| exe.canonicalize().unwrap_or(exe));
    // Held until this process exits: `start` from anyone else waits for the new daemon rather
    // than bring back the old one while serve is switching. A second upgrade waits its turn.
    platform::ensure_private_dir(&dir)?;
    let lock = std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(upgrade_lock_path(&dir))?;
    // Bounded: a stuck upgrade elsewhere makes this one fail rather than wait forever.
    let mut lock = lock;
    let deadline = Instant::now() + Duration::from_secs(120);
    let _upgrade_lock = loop {
        match nix::fcntl::Flock::lock(lock, nix::fcntl::FlockArg::LockExclusiveNonblock) {
            Ok(l) => break l,
            Err((f, nix::errno::Errno::EWOULDBLOCK)) if Instant::now() < deadline => {
                lock = f;
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            Err((_, nix::errno::Errno::EWOULDBLOCK)) => bail!("another clothod upgrade has held {} for 120 s", upgrade_lock_path(&dir).display()),
            Err((_, e)) => return Err(e.into()),
        }
    };
    // `current` first: a client or login unit that restarts the daemon through it (and doesn't
    // know the lock: older builds) gets the new build. The rollback below restores it.
    point_current_at(&base, &id)?;

    let result: Result<bool> = async {
        let holder_followed = switch_to(&dir, &target).await?;
        if dir.join("CLOTHOD_TEST_FAIL_UPGRADE").exists() {
            bail!("injected failure (test)");
        }
        // Under load the new serve can take a while to answer (recovering every pane, moving
        // the holder in place), so wait for the switch to settle before judging it.
        let deadline = std::time::Instant::now() + Duration::from_secs(60);
        let after = loop {
            let after = running_builds(&dir).await;
            let settled = after.as_ref().is_some_and(|a| a.1 != id || !a.3 || a.2 == id);
            if settled || std::time::Instant::now() >= deadline {
                break after;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        };
        let after = after.context("daemon not reachable after the switch")?;
        anyhow::ensure!(after.1 == id, "serve runs {} ({}), not {id}", after.1, after.0.display());
        if after.3 {
            anyhow::ensure!(after.2 == id, "holder runs {}, not {id}", after.2);
        }
        Ok(holder_followed && after.2 == id)
    }
    .await;

    match result {
        Ok(holder_current) => {
            point_current_at(&base, &id)?;
            remove_other_versions(&base, &id);
            println!("running {}", target.display());
            if !holder_current {
                if let Some((_, _, hb, false)) = running_builds(&dir).await {
                    eprintln!(
                        "clothod: the holder still runs {hb}, which predates in-place upgrades; it keeps all shells \
                         alive, and a one-time full restart (`clothod shutdown`, ends every shell) moves it to {id}"
                    );
                }
            }
            Ok(())
        }
        Err(e) => {
            // Roll back: the old serve again (its start moves a capable holder back), old
            // `current`, and the new build gone unless it was there before.
            let mut back = String::new();
            if let Some(old_exe) = &before {
                if old_exe.exists() && !same_file(old_exe, &target) {
                    // The same switch: it follows the old build's start, however long.
                    if let Err(be) = switch_to(&dir, old_exe).await {
                        back = format!("; going back to {} failed: {be:#}", old_exe.display());
                    }
                }
            }
            // What really runs now, whatever was intended.
            let running = running_builds(&dir).await;
            let starting = if running.is_none() { starting_serve(&dir) } else { None };
            let now = match (&running, &starting) {
                (Some((_, serve, holder, _)), _) => format!("serve runs {serve}, holder runs {holder}"),
                (None, Some(s)) => format!("serve {} (pid {}) is still starting, holder not known until it answers", s.build, s.pid),
                (None, None) => "no serve is running".to_string(),
            };
            // The new build's serve woke late and is the daemon after all: taking its files and
            // `current` from under it would break the next start and every hook.
            let new_serve = running.as_ref().is_some_and(|r| r.1 == id) || starting.as_ref().is_some_and(|s| s.build == id);
            if new_serve {
                bail!("upgrade to {id} failed, not rolled back ({id} stays installed and current: its serve is running or still starting): {e:#}{back}; now: {now}");
            }
            if let Some(old) = &old_current {
                let _ = point_current_at(&base, &old.to_string_lossy());
            }
            if !had.contains(&id) {
                let _ = std::fs::remove_dir_all(base.join(&id));
            }
            bail!("upgrade to {id} failed, rolled back: {e:#}{back}; now: {now}")
        }
    }
}

/// This user's clothod processes (by executable name).
fn clothod_processes() -> Vec<platform::ProcInfo> {
    platform::own_processes()
        .into_iter()
        .filter(|p| p.exe.as_ref().and_then(|e| e.file_name()).is_some_and(|n| n.to_string_lossy().starts_with("clothod")))
        .collect()
}

/// The runtime dir a clothod process actually uses: `--runtime-dir`, else $CLOTHOD_RUNTIME_DIR
/// from the environment it started with, else the default. `None` when that environment can't
/// be read: unknown, never taken for the default.
fn process_runtime_dir(p: &platform::ProcInfo) -> Option<PathBuf> {
    match p.args.iter().position(|a| a == "--runtime-dir").and_then(|i| p.args.get(i + 1)) {
        Some(d) => Some(PathBuf::from(d)),
        None => match platform::process_env_var(p.pid, "CLOTHOD_RUNTIME_DIR") {
            Ok(Some(d)) if !d.is_empty() => Some(PathBuf::from(d)),
            Ok(_) => Some(platform::default_runtime_dir()),
            Err(()) => None,
        },
    }
}

/// What an instance's daemon says about its own processes: pid -> build, from `hello`
/// (serve's own build, and the holder's as it reported it). Unlike hashing the file on disk,
/// this is right after the file was replaced or the holder upgraded in place.
/// A running instance's `hello` reply, if it answers within half a second.
fn hello_value(runtime: &std::path::Path) -> Option<Value> {
    use std::io::{Read, Write};
    let mut s = std::os::unix::net::UnixStream::connect(runtime.join("clothod.sock")).ok()?;
    let _ = s.set_read_timeout(Some(Duration::from_millis(500)));
    let hello = json!({"id": 1, "method": "hello", "params": {"protocol": clotho_proto::PROTOCOL, "client": "clothod-cli"}});
    s.write_all(&Frame::Json(hello).encode()).ok()?;
    let mut len = [0u8; 4];
    s.read_exact(&mut len).ok()?;
    let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
    s.read_exact(&mut body).ok()?;
    let v: Value = serde_json::from_slice(body.get(1..)?).ok()?;
    Some(v["result"].clone())
}

/// What a running instance says about its processes: pid -> (build, launchd namespace).
fn reported_builds(runtime: &std::path::Path) -> HashMap<u32, (String, Option<String>)> {
    let mut out = HashMap::new();
    if let Some(r) = hello_value(runtime) {
        let r = &r;
        let ns = |v: &Value| v.as_str().map(String::from);
        if let (Some(pid), Some(b)) = (r["pid"].as_u64(), r["build"].as_str()) {
            out.insert(pid as u32, (b.to_string(), ns(&r["namespace"])));
        }
        if let (Some(pid), Some(b)) = (r["holder"]["pid"].as_u64(), r["holder"]["build"].as_str()) {
            out.insert(pid as u32, (b.to_string(), ns(&r["holder"]["namespace"])));
        }
    }
    out
}

/// `clothod ps`.
fn ps() {
    let default = platform::default_runtime_dir();
    let mut reported: HashMap<PathBuf, HashMap<u32, (String, Option<String>)>> = HashMap::new();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let mut rows = Vec::new();
    for p in clothod_processes() {
        let role = p.args.get(1).cloned().unwrap_or_default();
        if role == "ps" || role.is_empty() {
            continue;
        }
        let runtime = process_runtime_dir(&p);
        let exe = p.exe.clone().unwrap_or_default();
        let empty = HashMap::new();
        let known = match &runtime {
            Some(r) => reported.entry(r.clone()).or_insert_with(|| reported_builds(r)),
            None => &empty,
        };
        // macOS: the launchd namespace it reported. Anything but Aqua means its shells (holder)
        // or its gh lookups (serve) can lose system services.
        let ns = known.get(&p.pid).and_then(|k| k.1.clone()).map(|n| format!("  launchd: {n}")).unwrap_or_default();
        let build = match known.get(&p.pid) {
            Some((b, _)) => b.clone(),
            // Nobody answered for it: all we know is where it lives (an install dir names the
            // build) or what the file holds now.
            None => match exe.parent().and_then(|d| d.file_name()).map(|n| n.to_string_lossy().into_owned()) {
                Some(dir) if dir.contains('-') && dir.chars().next().is_some_and(|c| c.is_ascii_digit()) => format!("{dir} (on disk)"),
                _ => build_id(&exe).map(|b| format!("?-{} (on disk)", b.rsplit('-').next().unwrap_or(""))).unwrap_or_else(|_| "(deleted)".into()),
            },
        };
        let age = p.started.map(|s| now.saturating_sub(s)).unwrap_or(0);
        let age = if age >= 3600 { format!("{}h{:02}m", age / 3600, age % 3600 / 60) } else { format!("{}m{:02}s", age / 60, age % 60) };
        let extra = if runtime.as_ref() == Some(&default) { "" } else { "  EXTRA" };
        let shown = runtime.as_ref().map_or_else(|| "?".to_string(), |r| r.display().to_string());
        rows.push(format!("{:>7}  {:<7} {:>7}  {:<30} {}  {}{ns}{extra}", p.pid, role, age, build, shown, exe.display()));
    }
    println!("{:>7}  {:<7} {:>7}  {:<30} {}  {}", "PID", "ROLE", "AGE", "BUILD", "RUNTIME", "EXE");
    for r in rows {
        println!("{r}");
    }
}
