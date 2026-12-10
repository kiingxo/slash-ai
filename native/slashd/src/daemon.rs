//! Long-running background mode, service installation and status.

use crate::history::{self, Point};
use crate::metrics;
use crate::rpc::{self, Ctx, Reply};
use crate::store::{self, Store};
use crate::util::{self, RpcResult};
use crate::{log, track};
use serde_json::{json, Value};
use std::fs;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const SAMPLE_EVERY: Duration = Duration::from_secs(10);
const SCAN_EVERY: Duration = Duration::from_secs(60);
const MAINT_EVERY: Duration = Duration::from_secs(3600);

fn pid_path() -> PathBuf {
    util::slash_dir().join("daemon.pid")
}
fn heartbeat_path() -> PathBuf {
    util::slash_dir().join("daemon.json")
}
fn service_path() -> PathBuf {
    util::slash_dir().join("service.json")
}

/// Store size cap: $SLASHD_STORE_CAP_MB or ~/.slash/config.json {"store_cap_mb": N}.
pub fn store_cap() -> u64 {
    if let Some(mb) = std::env::var("SLASHD_STORE_CAP_MB").ok().and_then(|v| v.parse::<u64>().ok()) {
        return mb.max(1) * 1024 * 1024;
    }
    fs::read(util::slash_dir().join("config.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v.get("store_cap_mb").and_then(|m| m.as_u64()))
        .map(|mb| mb.max(1) * 1024 * 1024)
        .unwrap_or(store::DEFAULT_CAP)
}

/// PID of a live daemon, if any.
pub fn running_pid() -> Option<i32> {
    let pid: i32 = fs::read_to_string(pid_path()).ok()?.trim().parse().ok()?;
    if !util::pid_alive(pid) {
        return None;
    }
    // Guard against PID reuse when /proc is available.
    if let Ok(cmd) = fs::read(format!("/proc/{}/cmdline", pid)) {
        let s = String::from_utf8_lossy(&cmd);
        if !s.contains("slashd") || !s.contains("daemon") {
            return None;
        }
    }
    Some(pid)
}

struct Minute {
    minute: u64,
    n: u32,
    cpu: f64,
    mem: f64,
    load: f64,
    disk: f64,
    rx: f64,
    tx: f64,
}

pub fn run() -> i32 {
    unsafe {
        libc::signal(libc::SIGHUP, libc::SIG_IGN);
        libc::nice(10);
    }
    let dir = util::slash_dir();
    if let Err(e) = fs::create_dir_all(&dir) {
        eprintln!("slashd: cannot create {}: {}", dir.display(), e);
        return 1;
    }
    let lock = match fs::OpenOptions::new().create(true).write(true).truncate(false).open(dir.join("daemon.lock")) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("slashd: cannot open lock: {}", e);
            return 1;
        }
    };
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        eprintln!("slashd: daemon already running");
        return 0;
    }
    let pid = std::process::id();
    let _ = util::write_atomic_simple(&pid_path(), format!("{}\n", pid).as_bytes());
    let started_at = util::now_s();
    let hist_dir = history::dir();
    let st = Store::open_default();
    log!("daemon started pid={}", pid);
    crate::sentinel::spawn_daemon_thread();

    let mut prev = metrics::take_sample(false, false);
    let mut cur_min: Option<Minute> = None;
    let mut last_scan: Option<Instant> = None;
    let mut last_maint: Option<Instant> = None;
    let mut last_sample_ts = 0u64;
    loop {
        // Maintenance first so a fresh daemon scans immediately.
        if last_scan.map_or(true, |t| t.elapsed() >= SCAN_EVERY) {
            let r = track::scan(&st);
            log!("scan: {:?}", r);
            last_scan = Some(Instant::now());
        }
        if last_maint.map_or(true, |t| t.elapsed() >= MAINT_EVERY) {
            let _ = st.prune(store_cap());
            history::prune(&hist_dir, util::now_s() as i64);
            last_maint = Some(Instant::now());
        }

        // Sleep to the next 10 s boundary.
        let now_ms = util::now_ms();
        let period = SAMPLE_EVERY.as_millis() as u64;
        std::thread::sleep(Duration::from_millis(period - now_ms % period));

        let s = metrics::take_sample(false, false);
        let secs = s.at.duration_since(prev.at).as_secs_f64();
        let cpu = metrics::cpu_pct(&prev.cpu, &s.cpu).total;
        let (prx, ptx) = metrics::net_totals(&prev);
        let (rx, tx) = metrics::net_totals(&s);
        let mem = metrics::parse_meminfo(&util::read_file_string("/proc/meminfo").unwrap_or_default()).used_pct();
        let load = metrics::parse_loadavg(&util::read_file_string("/proc/loadavg").unwrap_or_default())[0];
        let disk = metrics::root_disk_pct();
        let rxr = metrics::rate(prx, rx, secs);
        let txr = metrics::rate(ptx, tx, secs);
        prev = s;
        let now = util::now_s();
        last_sample_ts = now.max(last_sample_ts);
        let minute = now / 60;
        if let Some(m) = &cur_min {
            if m.minute != minute && m.n > 0 {
                let n = m.n as f64;
                let p = Point {
                    ts: (m.minute * 60) as u32,
                    cpu: (m.cpu / n) as f32,
                    mem_pct: (m.mem / n) as f32,
                    load1: (m.load / n) as f32,
                    disk_pct: (m.disk / n) as f32,
                    rx_bps: (m.rx / n) as f32,
                    tx_bps: (m.tx / n) as f32,
                };
                if let Err(e) = history::append(&hist_dir, &p) {
                    log!("history append failed: {}", e);
                }
                cur_min = None;
            }
        }
        let m = cur_min.get_or_insert(Minute { minute, n: 0, cpu: 0.0, mem: 0.0, load: 0.0, disk: 0.0, rx: 0.0, tx: 0.0 });
        m.n += 1;
        m.cpu += cpu;
        m.mem += mem;
        m.load += load;
        m.disk += disk;
        m.rx += rxr;
        m.tx += txr;

        let hb = json!({
            "pid": pid, "version": util::VERSION, "started_at": started_at, "last_sample_ts": last_sample_ts,
            "exe": std::env::current_exe().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(),
        });
        let _ = util::write_atomic_simple(&heartbeat_path(), hb.to_string().as_bytes());
    }
}

// ---------------------------------------------------------------------------
// Status

pub fn status() -> Value {
    let hb: Value = fs::read(heartbeat_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or(Value::Null);
    let svc: Value = fs::read(service_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or(Value::Null);
    let pid = running_pid();
    let (store_bytes, objects) = Store::open_default().usage();
    let cfg = track::load_config();
    let last = hb.get("last_sample_ts").and_then(|v| v.as_u64());
    json!({
        "installed": !svc.is_null(),
        "mode": svc.get("mode").cloned().unwrap_or(Value::Null),
        "running": pid.is_some(),
        "pid": pid,
        "version": hb.get("version").cloned().unwrap_or(Value::Null),
        "rpc_version": util::VERSION,
        "started_at": hb.get("started_at").cloned().unwrap_or(Value::Null),
        "last_sample_ts": last,
        "stale": pid.is_some() && last.map_or(true, |t| util::now_s().saturating_sub(t) > 120),
        "history_points": history::count_points(&history::dir()),
        "tracked_count": cfg.paths.len(),
        "store_bytes": store_bytes,
        "store_objects": objects,
        "store_cap": store_cap(),
    })
}

pub fn rpc_status(_ctx: &Ctx, _p: &Value) -> RpcResult<Reply> {
    rpc::ok(status())
}

// ---------------------------------------------------------------------------
// Service installation

fn sh(prog: &str, args: &[&str]) -> (bool, String) {
    match util::run_cmd(prog, args, Duration::from_secs(30), 64 * 1024) {
        Ok(o) => (o.status == Some(0), format!("{}{}", String::from_utf8_lossy(&o.stdout), String::from_utf8_lossy(&o.stderr)).trim().to_string()),
        Err(e) => (false, e.to_string()),
    }
}

fn user_env() {
    // `systemctl --user` needs XDG_RUNTIME_DIR (and the user bus) — non-login SSH may lack it.
    if std::env::var_os("XDG_RUNTIME_DIR").is_none() {
        let d = format!("/run/user/{}", util::euid());
        if Path::new(&d).is_dir() {
            std::env::set_var("XDG_RUNTIME_DIR", &d);
            if std::env::var_os("DBUS_SESSION_BUS_ADDRESS").is_none() && Path::new(&format!("{}/bus", d)).exists() {
                std::env::set_var("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={}/bus", d));
            }
        }
    }
}

fn unit_text(exe: &Path, user_mode: bool) -> String {
    let mut env = format!("Environment=HOME={}\n", util::home_dir().display());
    if let Ok(h) = std::env::var("SLASHD_HOME") {
        env.push_str(&format!("Environment=SLASHD_HOME={}\n", h));
    }
    format!(
        "[Unit]\nDescription=Slash server agent (slashd)\nAfter=network.target\n\n[Service]\nType=simple\nExecStart=\"{}\" daemon\nRestart=always\nRestartSec=10\nNice=10\nIOSchedulingClass=idle\nMemoryMax=64M\n{}\n[Install]\nWantedBy={}\n",
        exe.display(),
        env,
        if user_mode { "default.target" } else { "multi-user.target" }
    )
}

fn cron_line(exe: &Path) -> String {
    format!("@reboot \"{}\" daemon >/dev/null 2>&1 # slashd", exe.display())
}

fn crontab_set(add: Option<String>) -> bool {
    if util::which("crontab").is_none() {
        return false;
    }
    let cur = util::run_cmd("crontab", &["-l"], Duration::from_secs(10), 1 << 20).map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
    let mut lines: Vec<&str> = cur.lines().filter(|l| !l.trim_end().ends_with("# slashd")).collect();
    let addl;
    if let Some(a) = &add {
        addl = a.clone();
        lines.push(&addl);
    }
    let mut text = lines.join("\n");
    text.push('\n');
    let Ok(mut child) = Command::new(util::which("crontab").unwrap()).arg("-").stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn() else { return false };
    use std::io::Write;
    if let Some(mut si) = child.stdin.take() {
        let _ = si.write_all(text.as_bytes());
    }
    child.wait().map(|s| s.success()).unwrap_or(false)
}

fn spawn_detached(exe: &Path) -> bool {
    use std::os::unix::process::CommandExt;
    let mut c = Command::new(exe);
    c.arg("daemon").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).current_dir("/");
    unsafe {
        c.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    c.spawn().is_ok()
}

fn stop_running() {
    if let Some(pid) = running_pid() {
        unsafe {
            libc::kill(pid, libc::SIGTERM);
        }
        for _ in 0..50 {
            if !util::pid_alive(pid) {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        if util::pid_alive(pid) {
            unsafe {
                libc::kill(pid, libc::SIGKILL);
            }
        }
    }
}

fn wait_running(secs: u64) -> Option<i32> {
    let t = Instant::now();
    while t.elapsed() < Duration::from_secs(secs) {
        if let Some(p) = running_pid() {
            return Some(p);
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    None
}

fn system_unit_path() -> PathBuf {
    PathBuf::from("/etc/systemd/system/slashd.service")
}
fn user_unit_path() -> PathBuf {
    util::home_dir().join(".config/systemd/user/slashd.service")
}

fn remove_all_quiet() {
    if util::euid() == 0 && system_unit_path().exists() {
        sh("systemctl", &["disable", "--now", "slashd.service"]);
        let _ = fs::remove_file(system_unit_path());
        sh("systemctl", &["daemon-reload"]);
    }
    if user_unit_path().exists() {
        user_env();
        sh("systemctl", &["--user", "disable", "--now", "slashd.service"]);
        let _ = fs::remove_file(user_unit_path());
        sh("systemctl", &["--user", "daemon-reload"]);
    }
    crontab_set(None);
    stop_running();
}

fn emit(v: Value) {
    println!("{}", v);
}

pub fn install_service() -> i32 {
    let exe = match std::env::current_exe().and_then(fs::canonicalize) {
        Ok(p) => p,
        Err(e) => {
            emit(json!({"ok": false, "error": format!("cannot determine executable path: {}", e)}));
            return 1;
        }
    };
    let _ = fs::create_dir_all(util::slash_dir());
    remove_all_quiet();
    let systemd = crate::sysinfo::has_systemd() && util::which("systemctl").is_some();
    let mut notes: Vec<String> = Vec::new();
    let mut mode = None;

    if systemd && util::euid() == 0 {
        if fs::write(system_unit_path(), unit_text(&exe, false)).is_ok() {
            sh("systemctl", &["daemon-reload"]);
            let (ok, out) = sh("systemctl", &["enable", "--now", "slashd.service"]);
            if ok {
                sh("systemctl", &["restart", "slashd.service"]);
                mode = Some("systemd-system");
            } else {
                notes.push(format!("systemctl enable failed: {}", out));
                let _ = fs::remove_file(system_unit_path());
            }
        }
    } else if systemd {
        user_env();
        let up = user_unit_path();
        if fs::create_dir_all(up.parent().unwrap()).is_ok() && fs::write(&up, unit_text(&exe, true)).is_ok() {
            let (ok_reload, out) = sh("systemctl", &["--user", "daemon-reload"]);
            let (ok, out2) = if ok_reload { sh("systemctl", &["--user", "enable", "--now", "slashd.service"]) } else { (false, out) };
            if ok {
                sh("systemctl", &["--user", "restart", "slashd.service"]);
                mode = Some("systemd-user");
                let user = util::current_user();
                let (lok, lout) = sh("loginctl", &["enable-linger", &user]);
                if !lok {
                    notes.push(format!("loginctl enable-linger failed (daemon may stop at logout): {}", lout));
                }
            } else {
                notes.push(format!("systemctl --user unavailable: {}", out2));
                let _ = fs::remove_file(&up);
            }
        }
    }
    if mode.is_none() {
        if crontab_set(Some(cron_line(&exe))) {
            mode = Some("cron");
        } else {
            notes.push("crontab unavailable; daemon will not start at boot".into());
            mode = Some("nohup");
        }
        spawn_detached(&exe);
    }
    let mode = mode.unwrap();
    let _ = util::write_atomic_simple(&service_path(), json!({"mode": mode, "exe": exe.to_string_lossy(), "installed_at": util::now_s(), "version": util::VERSION}).to_string().as_bytes());
    let pid = wait_running(5);
    emit(json!({"ok": pid.is_some(), "mode": mode, "running": pid.is_some(), "pid": pid, "notes": notes}));
    if pid.is_some() {
        0
    } else {
        1
    }
}

pub fn uninstall_service() -> i32 {
    remove_all_quiet();
    let _ = fs::remove_file(service_path());
    let _ = fs::remove_file(pid_path());
    emit(json!({"ok": true, "running": running_pid().is_some()}));
    0
}
