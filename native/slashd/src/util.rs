//! Shared helpers: RPC errors, base64, hashing, paths, time, user lookup and
//! running short-lived helper commands with a timeout.

use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::File;
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

// ---------------------------------------------------------------------------
// Errors

#[derive(Debug, Clone)]
pub struct RpcError {
    pub code: &'static str,
    pub message: String,
    pub extra: Option<Map<String, Value>>,
}

impl RpcError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        RpcError { code, message: message.into(), extra: None }
    }
    pub fn with(mut self, key: &str, v: Value) -> Self {
        self.extra.get_or_insert_with(Map::new).insert(key.to_string(), v);
        self
    }
    pub fn to_json(&self) -> Value {
        let mut m = Map::new();
        m.insert("code".into(), Value::String(self.code.into()));
        m.insert("message".into(), Value::String(self.message.clone()));
        if let Some(extra) = &self.extra {
            for (k, v) in extra {
                m.insert(k.clone(), v.clone());
            }
        }
        Value::Object(m)
    }
    pub fn invalid(msg: impl Into<String>) -> Self {
        Self::new("invalid_params", msg)
    }
    /// Map an io::Error for a given path to a stable error code.
    pub fn io(e: &io::Error, path: &Path) -> Self {
        let code = match e.kind() {
            io::ErrorKind::NotFound => "not_found",
            io::ErrorKind::PermissionDenied => "permission_denied",
            io::ErrorKind::AlreadyExists => "already_exists",
            _ => match e.raw_os_error() {
                Some(libc::EISDIR) => "is_directory",
                Some(libc::ENOTDIR) => "not_a_directory",
                Some(libc::EROFS) => "read_only",
                Some(libc::ENOSPC) => "no_space",
                Some(libc::EACCES) | Some(libc::EPERM) => "permission_denied",
                _ => "io_error",
            },
        };
        RpcError::new(code, format!("{}: {}", path.display(), e)).with("path", json!(path.to_string_lossy()))
    }
}

pub type RpcResult<T> = Result<T, RpcError>;

// ---------------------------------------------------------------------------
// Param helpers

pub fn p_str<'a>(p: &'a Value, k: &str) -> Option<&'a str> {
    p.get(k).and_then(|v| v.as_str())
}
pub fn p_req_str<'a>(p: &'a Value, k: &str) -> RpcResult<&'a str> {
    p_str(p, k).ok_or_else(|| RpcError::invalid(format!("missing string param '{}'", k)))
}
pub fn p_u64(p: &Value, k: &str) -> Option<u64> {
    match p.get(k) {
        Some(Value::Number(n)) => n.as_u64().or_else(|| n.as_f64().filter(|f| *f >= 0.0).map(|f| f as u64)),
        Some(Value::String(s)) => s.trim().parse().ok(),
        _ => None,
    }
}
pub fn p_bool(p: &Value, k: &str) -> Option<bool> {
    p.get(k).and_then(|v| v.as_bool())
}

// ---------------------------------------------------------------------------
// Base64 (standard alphabet, padded)

const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub fn b64_encode(data: &[u8]) -> String {
    let mut out = String::with_capacity((data.len() + 2) / 3 * 4);
    for chunk in data.chunks(3) {
        let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(B64[(n >> 18) as usize & 63] as char);
        out.push(B64[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { B64[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { B64[n as usize & 63] as char } else { '=' });
    }
    out
}

pub fn b64_decode(s: &str) -> Option<Vec<u8>> {
    fn val(c: u8) -> Option<u32> {
        Some(match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            _ => return None,
        } as u32)
    }
    let mut out = Vec::with_capacity(s.len() / 4 * 3);
    let mut acc = 0u32;
    let mut bits = 0u32;
    for &c in s.as_bytes() {
        if c == b'=' {
            break;
        }
        if c.is_ascii_whitespace() {
            continue;
        }
        acc = (acc << 6) | val(c)?;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Some(out)
}

// ---------------------------------------------------------------------------
// Hashing

pub fn hex(bytes: &[u8]) -> String {
    const H: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push(H[(b >> 4) as usize] as char);
        s.push(H[(b & 15) as usize] as char);
    }
    s
}

pub fn sha256_bytes(data: &[u8]) -> String {
    hex(&Sha256::digest(data))
}

pub fn sha256_file(path: &Path) -> io::Result<String> {
    let mut f = File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(hex(&h.finalize()))
}

pub fn is_sha256(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
}

// ---------------------------------------------------------------------------
// Time

pub fn now_s() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}
pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}
/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
pub fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = m as i64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

pub fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

/// Unix seconds for a UTC wall-clock time.
pub fn utc_to_unix(y: i64, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> i64 {
    days_from_civil(y, mo, d) * 86400 + (h as i64) * 3600 + (mi as i64) * 60 + s as i64
}

/// Unix seconds for a local wall-clock time (uses the system time zone via mktime).
#[allow(deprecated)]
pub fn local_to_unix(y: i64, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> i64 {
    // SAFETY: tm is plain data; mktime only reads/normalises it.
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        tm.tm_year = (y - 1900) as libc::c_int;
        tm.tm_mon = mo as libc::c_int - 1;
        tm.tm_mday = d as libc::c_int;
        tm.tm_hour = h as libc::c_int;
        tm.tm_min = mi as libc::c_int;
        tm.tm_sec = s as libc::c_int;
        tm.tm_isdst = -1;
        let t = libc::mktime(&mut tm);
        if t == -1 {
            utc_to_unix(y, mo, d, h, mi, s)
        } else {
            t as i64
        }
    }
}

/// Current (year, month) in local time.
#[allow(deprecated)]
pub fn local_year_month() -> (i64, u32) {
    unsafe {
        let t: libc::time_t = now_s() as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&t, &mut tm).is_null() {
            let (y, m, _) = civil_from_days(now_s() as i64 / 86400);
            return (y, m);
        }
        (tm.tm_year as i64 + 1900, tm.tm_mon as u32 + 1)
    }
}

/// UTC date string YYYYMMDD for a unix timestamp.
pub fn ymd(ts: i64) -> String {
    let (y, m, d) = civil_from_days(ts.div_euclid(86400));
    format!("{:04}{:02}{:02}", y, m, d)
}

pub fn month_from_abbr(s: &str) -> Option<u32> {
    let m = match s.get(..3)?.to_ascii_lowercase().as_str() {
        "jan" => 1,
        "feb" => 2,
        "mar" => 3,
        "apr" => 4,
        "may" => 5,
        "jun" => 6,
        "jul" => 7,
        "aug" => 8,
        "sep" => 9,
        "oct" => 10,
        "nov" => 11,
        "dec" => 12,
        _ => return None,
    };
    Some(m)
}

// ---------------------------------------------------------------------------
// Paths

pub fn home_dir() -> PathBuf {
    if let Ok(h) = std::env::var("HOME") {
        if !h.is_empty() {
            return PathBuf::from(h);
        }
    }
    let uid = unsafe { libc::geteuid() };
    if let Some(u) = passwd().get(&uid) {
        return PathBuf::from(&u.1);
    }
    PathBuf::from("/")
}

/// Root of slashd's own state (~/.slash, overridable with SLASHD_HOME for tests).
pub fn slash_dir() -> PathBuf {
    if let Ok(h) = std::env::var("SLASHD_HOME") {
        if !h.is_empty() {
            return PathBuf::from(h);
        }
    }
    home_dir().join(".slash")
}

/// Lexically normalise: drop `.`, resolve `..` without touching the filesystem.
pub fn normalize(p: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in p.components() {
        match c {
            Component::ParentDir => {
                if !out.pop() {
                    out.push("/");
                }
            }
            Component::CurDir => {}
            other => out.push(other.as_os_str()),
        }
    }
    if out.as_os_str().is_empty() {
        out.push("/");
    }
    out
}

/// Resolve a user-supplied path: `~` expansion, relative paths are relative to $HOME.
pub fn resolve_path(s: &str) -> RpcResult<PathBuf> {
    if s.is_empty() {
        return Err(RpcError::invalid("empty path"));
    }
    if s.contains('\0') {
        return Err(RpcError::invalid("path contains NUL"));
    }
    let p = if s == "~" {
        home_dir()
    } else if let Some(rest) = s.strip_prefix("~/") {
        home_dir().join(rest)
    } else {
        let p = PathBuf::from(s);
        if p.is_absolute() {
            p
        } else {
            home_dir().join(p)
        }
    };
    Ok(normalize(&p))
}

/// File names that must never be copied into the version store.
pub fn is_secret_name(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    n.starts_with(".env")
        || n.ends_with(".env")
        || n.ends_with(".key")
        || n.ends_with(".pem")
        || n.ends_with(".p12")
        || n.ends_with(".pfx")
        || n.ends_with(".jks")
        || n.ends_with(".keystore")
        || n.ends_with(".kdbx")
        || n.starts_with("id_")
        || n.contains("secret")
        || n.starts_with("credentials")
        || n == "shadow"
        || n == "gshadow"
        || n == "shadow-"
        || n == "gshadow-"
        || n == ".netrc"
        || n == ".pgpass"
        || n == "htpasswd"
        || n == ".htpasswd"
}

pub fn is_secret_path(p: &Path) -> bool {
    p.file_name().map(|n| is_secret_name(&n.to_string_lossy())).unwrap_or(false)
}

// ---------------------------------------------------------------------------
// Users / groups (from /etc/passwd and /etc/group; cached)

/// uid -> (name, home)
pub fn passwd() -> &'static HashMap<u32, (String, String)> {
    static P: OnceLock<HashMap<u32, (String, String)>> = OnceLock::new();
    P.get_or_init(|| parse_passwd(&std::fs::read_to_string("/etc/passwd").unwrap_or_default()))
}

pub fn parse_passwd(s: &str) -> HashMap<u32, (String, String)> {
    let mut m = HashMap::new();
    for line in s.lines() {
        let f: Vec<&str> = line.split(':').collect();
        if f.len() >= 6 {
            if let Ok(uid) = f[2].parse::<u32>() {
                m.entry(uid).or_insert_with(|| (f[0].to_string(), f[5].to_string()));
            }
        }
    }
    m
}

fn groups() -> &'static HashMap<u32, String> {
    static G: OnceLock<HashMap<u32, String>> = OnceLock::new();
    G.get_or_init(|| {
        let s = std::fs::read_to_string("/etc/group").unwrap_or_default();
        let mut m = HashMap::new();
        for line in s.lines() {
            let f: Vec<&str> = line.split(':').collect();
            if f.len() >= 3 {
                if let Ok(gid) = f[2].parse::<u32>() {
                    m.entry(gid).or_insert_with(|| f[0].to_string());
                }
            }
        }
        m
    })
}

pub fn user_name(uid: u32) -> String {
    static EXTRA: OnceLock<Mutex<HashMap<u32, String>>> = OnceLock::new();
    if let Some(u) = passwd().get(&uid) {
        return u.0.clone();
    }
    // NSS users (LDAP etc.) are not in /etc/passwd; ask libc once per uid.
    let cache = EXTRA.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(n) = cache.lock().unwrap().get(&uid) {
        return n.clone();
    }
    let name = unsafe {
        let pw = libc::getpwuid(uid);
        if pw.is_null() || (*pw).pw_name.is_null() {
            uid.to_string()
        } else {
            std::ffi::CStr::from_ptr((*pw).pw_name).to_string_lossy().into_owned()
        }
    };
    cache.lock().unwrap().insert(uid, name.clone());
    name
}

pub fn group_name(gid: u32) -> String {
    groups().get(&gid).cloned().unwrap_or_else(|| gid.to_string())
}

pub fn euid() -> u32 {
    unsafe { libc::geteuid() }
}

pub fn current_user() -> String {
    let n = user_name(euid());
    if n.chars().all(|c| c.is_ascii_digit()) {
        if let Ok(u) = std::env::var("USER") {
            return u;
        }
    }
    n
}

// ---------------------------------------------------------------------------
// Running helper commands

pub struct CmdOutput {
    pub status: Option<i32>,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    #[allow(dead_code)]
    pub timed_out: bool,
}

/// Locate an executable in PATH (plus the usual sbin dirs, which non-login
/// SSH sessions often lack).
pub fn which(name: &str) -> Option<PathBuf> {
    let path = std::env::var("PATH").unwrap_or_default();
    let extra = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    for dir in path.split(':').chain(extra.split(':')) {
        if dir.is_empty() {
            continue;
        }
        let p = Path::new(dir).join(name);
        if let Ok(md) = std::fs::metadata(&p) {
            use std::os::unix::fs::PermissionsExt;
            if md.is_file() && md.permissions().mode() & 0o111 != 0 {
                return Some(p);
            }
        }
    }
    None
}

/// Run a command (no shell) with a timeout and an output cap. Never inherits our stdout.
pub fn run_cmd(prog: &str, args: &[&str], timeout: Duration, cap: usize) -> io::Result<CmdOutput> {
    run_cmd_input(prog, args, None, timeout, cap)
}

/// Like `run_cmd`, optionally feeding `input` on stdin (secrets go here, never on argv).
pub fn run_cmd_input(prog: &str, args: &[&str], input: Option<Vec<u8>>, timeout: Duration, cap: usize) -> io::Result<CmdOutput> {
    let exe = which(prog).ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("{} not found", prog)))?;
    let mut cmd = Command::new(exe);
    cmd.args(args)
        .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("LC_ALL", "C")
        .env("SYSTEMD_PAGER", "")
        .env("SYSTEMD_COLORS", "0");
    use std::os::unix::process::CommandExt;
    cmd.process_group(0);
    let mut child = cmd.spawn()?;
    if let (Some(mut w), Some(data)) = (child.stdin.take(), input) {
        std::thread::spawn(move || {
            use std::io::Write;
            let _ = w.write_all(&data);
        });
    }
    let (Some(mut out), Some(mut err)) = (child.stdout.take(), child.stderr.take()) else {
        kill_group(child.id() as i32);
        let _ = child.wait();
        return Err(io::Error::new(io::ErrorKind::Other, "no pipes"));
    };
    let t_out = std::thread::spawn(move || read_capped(&mut out, cap));
    let t_err = std::thread::spawn(move || read_capped(&mut err, 64 * 1024));
    let start = Instant::now();
    let mut timed_out = false;
    let mut sleep = 1u64;
    let status = loop {
        match child.try_wait()? {
            Some(s) => break s.code(),
            None => {
                if start.elapsed() > timeout {
                    timed_out = true;
                    kill_group(child.id() as i32);
                    let _ = child.wait();
                    break None;
                }
                std::thread::sleep(Duration::from_millis(sleep));
                sleep = (sleep * 2).min(20);
            }
        }
    };
    let stdout = t_out.join().unwrap_or_default();
    let stderr = t_err.join().unwrap_or_default();
    Ok(CmdOutput { status, stdout, stderr, timed_out })
}

/// Read a stream to EOF, keeping at most `cap` bytes (the rest is drained).
pub fn read_capped(r: &mut dyn Read, cap: usize) -> Vec<u8> {
    let mut v = Vec::new();
    let mut buf = [0u8; 16384];
    loop {
        match r.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                let room = cap.saturating_sub(v.len());
                v.extend_from_slice(&buf[..n.min(room)]);
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    v
}

pub fn kill_group(pgid: i32) {
    if pgid > 0 {
        unsafe {
            libc::kill(-pgid, libc::SIGKILL);
            libc::kill(pgid, libc::SIGKILL);
        }
    }
}

pub fn pid_alive(pid: i32) -> bool {
    if pid <= 0 {
        return false;
    }
    let r = unsafe { libc::kill(pid, 0) };
    r == 0 || io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// Debug logging to stderr, enabled with SLASHD_LOG=1.
pub fn log_enabled() -> bool {
    static L: OnceLock<bool> = OnceLock::new();
    *L.get_or_init(|| std::env::var("SLASHD_LOG").map(|v| !v.is_empty() && v != "0").unwrap_or(false))
}

#[macro_export]
macro_rules! log {
    ($($t:tt)*) => {
        if $crate::util::log_enabled() {
            eprintln!("slashd: {}", format!($($t)*));
        }
    };
}

/// Truncate a string to at most `max` chars, on a char boundary.
pub fn trunc_chars(s: &str, max: usize) -> String {
    match s.char_indices().nth(max) {
        Some((i, _)) => s[..i].to_string(),
        None => s.to_string(),
    }
}

pub fn read_file_string(p: impl AsRef<Path>) -> Option<String> {
    std::fs::read_to_string(p).ok()
}

/// Write a file atomically (temp + fsync + rename) — for our own state files.
pub fn write_atomic_simple(path: &Path, data: &[u8]) -> io::Result<()> {
    use std::io::Write;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = path.with_extension(format!("tmp{}", std::process::id()));
    {
        let mut f = File::create(&tmp)?;
        f.write_all(data)?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)
}

/// A 0600 file in ~/.slash/tmp (0700), removed on drop. Used to hand secrets
/// (headers, request bodies) to helper programs without putting them on argv.
pub struct TempFile {
    pub path: PathBuf,
}

impl TempFile {
    pub fn create(prefix: &str, data: &[u8]) -> io::Result<TempFile> {
        use std::io::Write;
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        static N: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        let dir = slash_dir().join("tmp");
        std::fs::create_dir_all(&dir)?;
        let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
        for _ in 0..16 {
            let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let path = dir.join(format!("{}-{}-{}-{}", prefix, std::process::id(), now_ms() % 1_000_000, n));
            match std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path) {
                Ok(mut f) => {
                    let tf = TempFile { path };
                    f.write_all(data)?;
                    return Ok(tf);
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
        Err(io::Error::new(io::ErrorKind::AlreadyExists, "could not create a temp file"))
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Ensure a file holding secrets is 0600 (repairing it if needed). Returns true if it was repaired.
pub fn ensure_private(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    if let Ok(md) = std::fs::metadata(path) {
        if md.permissions().mode() & 0o077 != 0 {
            return std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).is_ok();
        }
    }
    false
}

/// ISO-8601 UTC ("2026-12-10T10:00:00Z") for a unix timestamp.
pub fn iso8601(ts: i64) -> String {
    let (y, m, d) = civil_from_days(ts.div_euclid(86400));
    let s = ts.rem_euclid(86400);
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z", y, m, d, s / 3600, s % 3600 / 60, s % 60)
}

/// Cut to `max` chars, ending with "…" when shortened.
pub fn cut(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else {
        let mut o = trunc_chars(s, max.saturating_sub(1));
        o.push('…');
        o
    }
}

/// Tests that touch ~/.slash state share one temp SLASHD_HOME and run one at a time.
#[cfg(test)]
pub fn test_home() -> std::sync::MutexGuard<'static, ()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    static H: OnceLock<PathBuf> = OnceLock::new();
    H.get_or_init(|| {
        let d = std::env::temp_dir().join(format!("slashd-test-home-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        std::env::set_var("SLASHD_HOME", &d);
        d
    });
    L.get_or_init(|| Mutex::new(())).lock().unwrap_or_else(|e| e.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso_and_cut() {
        assert_eq!(iso8601(1709209815), "2024-02-29T12:30:15Z");
        assert_eq!(cut("abcdef", 4), "abc…");
        assert_eq!(cut("abc", 4), "abc");
    }

    #[test]
    fn base64_roundtrip() {
        for s in ["", "f", "fo", "foo", "foob", "fooba", "foobar"] {
            let e = b64_encode(s.as_bytes());
            assert_eq!(b64_decode(&e).unwrap(), s.as_bytes());
        }
        assert_eq!(b64_encode(b"foobar"), "Zm9vYmFy");
        assert_eq!(b64_encode(b"fo"), "Zm8=");
        assert!(b64_decode("@@").is_none());
    }

    #[test]
    fn sha() {
        assert_eq!(sha256_bytes(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assert!(is_sha256("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
        assert!(!is_sha256("../etc/passwd"));
    }

    #[test]
    fn dates() {
        assert_eq!(utc_to_unix(1970, 1, 1, 0, 0, 0), 0);
        assert_eq!(utc_to_unix(2024, 2, 29, 12, 30, 15), 1709209815);
        assert_eq!(civil_from_days(19782), (2024, 2, 29));
        assert_eq!(ymd(1709209815), "20240229");
    }

    #[test]
    fn normalize_paths() {
        assert_eq!(normalize(Path::new("/a/b/../c/./d")), PathBuf::from("/a/c/d"));
        assert_eq!(normalize(Path::new("/../../etc")), PathBuf::from("/etc"));
    }

    #[test]
    fn secrets() {
        for n in [".env", ".env.production", "server.key", "cert.pem", "id_rsa", "my_secret.txt", "shadow", "credentials.json", "x.p12"] {
            assert!(is_secret_name(n), "{}", n);
        }
        for n in ["nginx.conf", "docker-compose.yml", "environment.ts"] {
            assert!(!is_secret_name(n), "{}", n);
        }
    }

    #[test]
    fn passwd_parse() {
        let m = parse_passwd("root:x:0:0:root:/root:/bin/bash\nwww-data:x:33:33::/var/www:/usr/sbin/nologin\n");
        assert_eq!(m[&0].0, "root");
        assert_eq!(m[&33].1, "/var/www");
    }
}
