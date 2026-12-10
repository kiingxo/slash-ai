//! Sentinel: the daemon watches its own server, opens incidents, has the
//! user's LLM investigate them on the server (read-only), and notifies.
//!
//! Config: ~/.slash/sentinel.json (see PROTOCOL.md). The pure parts (config
//! parsing, the rule engine) are unit-tested; probes are best-effort.

use crate::channels::{self, Channel, Delivery, Message, Severity, State};
use crate::incidents;
use crate::llm::{self, AiConfig};
use crate::redact::redact;
use crate::report;
use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, RpcError, RpcResult};
use crate::{drain, http, logs, metrics, timeline};
use regex::Regex;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, SystemTime};

pub fn config_path() -> PathBuf {
    util::slash_dir().join("sentinel.json")
}
fn status_path() -> PathBuf {
    util::slash_dir().join("sentinel-status.json")
}
fn seen_ips_path() -> PathBuf {
    util::slash_dir().join("sentinel-seen-ips.json")
}

// ---------------------------------------------------------------------------
// Config

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Cpu,
    Memory,
    Disk,
    Load,
    Inodes,
    Swap,
    ServiceFailed,
    Container,
    Oom,
    Http,
    Tcp,
    Cert,
    ProcessAbsent,
    Login,
    ConfigChange,
    LogPattern,
}

const KIND_NAMES: &[(&str, Kind)] = &[
    ("cpu", Kind::Cpu),
    ("memory", Kind::Memory),
    ("disk", Kind::Disk),
    ("load", Kind::Load),
    ("inodes", Kind::Inodes),
    ("swap", Kind::Swap),
    ("service_failed", Kind::ServiceFailed),
    ("container", Kind::Container),
    ("oom", Kind::Oom),
    ("http", Kind::Http),
    ("tcp", Kind::Tcp),
    ("cert", Kind::Cert),
    ("process_absent", Kind::ProcessAbsent),
    ("login", Kind::Login),
    ("config_change", Kind::ConfigChange),
    ("log_pattern", Kind::LogPattern),
];

impl Kind {
    pub fn parse(s: &str) -> Option<Kind> {
        KIND_NAMES.iter().find(|(n, _)| *n == s).map(|(_, k)| *k)
    }
    pub fn name(self) -> &'static str {
        KIND_NAMES.iter().find(|(_, k)| *k == self).map(|(n, _)| *n).unwrap_or("?")
    }
    pub fn is_threshold(self) -> bool {
        matches!(self, Kind::Cpu | Kind::Memory | Kind::Disk | Kind::Load | Kind::Inodes | Kind::Swap)
    }
    fn default_interval(self) -> i64 {
        match self {
            k if k.is_threshold() => 10,
            Kind::ServiceFailed | Kind::Container => 30,
            Kind::Cert => 6 * 3600,
            _ => 60,
        }
    }
    fn default_for_minutes(self) -> f64 {
        match self {
            k if k.is_threshold() => 5.0,
            Kind::Http | Kind::Tcp | Kind::ProcessAbsent => 1.0,
            _ => 0.0,
        }
    }
}

#[derive(Clone, Debug)]
pub struct Rule {
    pub id: String,
    pub name: String,
    pub kind: Kind,
    pub severity: Severity,
    pub enabled: bool,
    pub for_s: i64,
    pub interval_s: i64,
    pub threshold: f64,
    pub clear_margin: f64,
    pub mount: String,
    pub units: Vec<String>,
    pub names: Vec<String>,
    pub restart_count: usize,
    pub restart_window_s: i64,
    pub url: String,
    pub expect_status: u16,
    pub max_latency_ms: u64,
    pub contains: String,
    pub timeout_s: u64,
    pub host: String,
    pub port: u16,
    pub days_left: f64,
    pub matcher: String,
    pub source: Value,
    pub regex: Option<Regex>,
    pub count: u64,
    pub window_s: i64,
    pub paths: Vec<String>,
    pub resolve_after_s: i64,
}

#[derive(Clone, Debug)]
pub struct Config {
    pub server_id: String,
    pub server_name: String,
    pub cooldown_s: i64,
    pub maintenance_until: i64,
    pub muted: Vec<String>,
    pub heartbeat_url: Option<String>,
    pub rules: Vec<Rule>,
    pub channels: Vec<Channel>,
    pub ai: AiConfig,
}

fn issue(path: String, message: &str) -> Value {
    json!({"path": path, "message": message})
}

fn str_list(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(a)) => a.iter().filter_map(|x| x.as_str()).map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect(),
        Some(Value::String(s)) if !s.trim().is_empty() => vec![s.trim().to_string()],
        _ => Vec::new(),
    }
}

fn valid_host(h: &str) -> bool {
    !h.is_empty() && h.len() <= 253 && !h.starts_with('-') && h.chars().all(|c| c.is_ascii_alphanumeric() || ".-:[]_".contains(c))
}

fn default_name(r: &Rule) -> String {
    let t = r.threshold;
    match r.kind {
        Kind::Cpu => format!("CPU > {}%", t),
        Kind::Memory => format!("Memory > {}%", t),
        Kind::Swap => format!("Swap > {}%", t),
        Kind::Load => format!("Load > {}% of cores", t),
        Kind::Disk => format!("Disk {} > {}%", if r.mount == "*" { "" } else { &r.mount }, t).replace("  ", " "),
        Kind::Inodes => format!("Inodes {} > {}%", if r.mount == "*" { "" } else { &r.mount }, t).replace("  ", " "),
        Kind::ServiceFailed => "Service failed".into(),
        Kind::Container => "Container problem".into(),
        Kind::Oom => "OOM kill".into(),
        Kind::Http => format!("Endpoint {}", r.url),
        Kind::Tcp => format!("TCP {}:{}", r.host, r.port),
        Kind::Cert => format!("TLS cert {} < {}d", r.host, r.days_left),
        Kind::ProcessAbsent => format!("Process '{}' not running", r.matcher),
        Kind::Login => "SSH login from a new IP".into(),
        Kind::ConfigChange => "Config changed".into(),
        Kind::LogPattern => format!("Log pattern /{}/", r.regex.as_ref().map(|x| x.as_str()).unwrap_or("")),
    }
}

fn parse_rule(v: &Value, at: &str, errs: &mut Vec<Value>) -> Option<Rule> {
    let n0 = errs.len();
    let mut err = |f: &str, m: &str| errs.push(issue(format!("{}.{}", at, f), m));
    if !v.is_object() {
        err("", "must be an object");
        return None;
    }
    let num = |k: &str| v.get(k).and_then(|x| x.as_f64());
    let st = |k: &str| v.get(k).and_then(|x| x.as_str()).map(|s| s.trim().to_string()).unwrap_or_default();
    let id = st("id");
    if id.is_empty() || id.len() > 64 || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-') {
        err("id", "required: 1-64 chars of [A-Za-z0-9_-]");
    }
    let kind = match Kind::parse(&st("kind")) {
        Some(k) => k,
        None => {
            err("kind", "unknown kind (cpu, memory, disk, load, inodes, swap, service_failed, container, oom, http, tcp, cert, process_absent, login, config_change, log_pattern)");
            return None;
        }
    };
    let severity = match v.get("severity").and_then(|x| x.as_str()) {
        None => Severity::Warning,
        Some(s) => Severity::parse(s).unwrap_or_else(|| {
            err("severity", "must be info, warning or critical");
            Severity::Warning
        }),
    };
    let for_minutes = num("for_minutes").unwrap_or(kind.default_for_minutes());
    if !(0.0..=1440.0).contains(&for_minutes) {
        err("for_minutes", "must be between 0 and 1440");
    }
    let mut r = Rule {
        id,
        name: st("name"),
        kind,
        severity,
        enabled: v.get("enabled").and_then(|x| x.as_bool()).unwrap_or(true),
        for_s: (for_minutes * 60.0) as i64,
        interval_s: num("interval_s").map(|x| x as i64).unwrap_or(kind.default_interval()).clamp(10, 86400),
        threshold: num("threshold").unwrap_or(f64::NAN),
        clear_margin: num("clear_margin").unwrap_or(3.0).clamp(0.0, 100.0),
        mount: { let m = st("mount"); if m.is_empty() { "/".into() } else { m } },
        units: str_list(v.get("units")),
        names: str_list(v.get("names").or_else(|| v.get("name_filter"))),
        restart_count: num("restart_count").unwrap_or(3.0).clamp(1.0, 1000.0) as usize,
        restart_window_s: (num("restart_window_minutes").unwrap_or(10.0).clamp(1.0, 1440.0) * 60.0) as i64,
        url: st("url"),
        expect_status: num("expect_status").unwrap_or(0.0) as u16,
        max_latency_ms: num("max_latency_ms").unwrap_or(0.0).max(0.0) as u64,
        contains: v.get("contains").and_then(|x| x.as_str()).unwrap_or("").to_string(),
        timeout_s: num("timeout_s").unwrap_or(10.0).clamp(1.0, 60.0) as u64,
        host: st("host"),
        port: num("port").unwrap_or(if kind == Kind::Cert { 443.0 } else { 0.0 }) as u16,
        days_left: num("days_left").unwrap_or(14.0),
        matcher: st("match"),
        source: v.get("source").cloned().unwrap_or(Value::Null),
        regex: None,
        count: num("count").unwrap_or(1.0).max(1.0) as u64,
        window_s: (num("window_minutes").unwrap_or(5.0).clamp(1.0, 1440.0) * 60.0) as i64,
        paths: str_list(v.get("paths")),
        resolve_after_s: (num("resolve_after_minutes").unwrap_or(30.0).clamp(1.0, 10080.0) * 60.0) as i64,
    };
    match kind {
        k if k.is_threshold() => {
            if !(r.threshold > 0.0 && r.threshold <= 100.0) && !(k == Kind::Load && r.threshold > 0.0 && r.threshold <= 10000.0) {
                err("threshold", "required: a percentage (0-100]");
            }
        }
        Kind::Http => {
            if !(r.url.starts_with("http://") || r.url.starts_with("https://")) {
                err("url", "an http(s) URL is required");
            }
        }
        Kind::Tcp => {
            if !valid_host(&r.host) {
                err("host", "a hostname or IP is required");
            }
            if r.port == 0 {
                err("port", "required (1-65535)");
            }
        }
        Kind::Cert => {
            if !valid_host(&r.host) {
                err("host", "a hostname is required");
            }
            if r.port == 0 {
                err("port", "must be 1-65535");
            }
        }
        Kind::ProcessAbsent => {
            if r.matcher.is_empty() {
                err("match", "a cmdline substring is required");
            }
        }
        Kind::LogPattern => {
            if let Err(e) = logs::parse_source(Some(&r.source)) {
                err("source", &e.message);
            }
            match v.get("regex").and_then(|x| x.as_str()) {
                Some(p) if !p.is_empty() => match regex::RegexBuilder::new(p).size_limit(1 << 20).build() {
                    Ok(re) => r.regex = Some(re),
                    Err(e) => err("regex", &format!("invalid regex: {}", e)),
                },
                _ => err("regex", "required"),
            }
        }
        _ => {}
    }
    if r.name.is_empty() {
        r.name = default_name(&r);
    }
    r.name = util::trunc_chars(&r.name, 120);
    if errs.len() > n0 {
        None
    } else {
        Some(r)
    }
}

/// Validate a config object. Returns the parsed config (None when there are
/// errors), errors and warnings, each `{path, message}`.
pub fn parse_config(v: &Value) -> (Option<Config>, Vec<Value>, Vec<Value>) {
    let mut errs = Vec::new();
    let mut warns = Vec::new();
    if !v.is_object() {
        return (None, vec![issue(String::new(), "config must be a JSON object")], warns);
    }
    let mut rules = Vec::new();
    let mut ids = HashSet::new();
    let raw_rules = v.get("rules").and_then(|x| x.as_array()).cloned().unwrap_or_default();
    if v.get("rules").map_or(false, |r| !r.is_array()) {
        errs.push(issue("rules".into(), "must be a list"));
    }
    if raw_rules.len() > 200 {
        errs.push(issue("rules".into(), "at most 200 rules"));
    }
    for (i, r) in raw_rules.iter().take(200).enumerate() {
        if let Some(rule) = parse_rule(r, &format!("rules[{}]", i), &mut errs) {
            if !ids.insert(rule.id.clone()) {
                errs.push(issue(format!("rules[{}].id", i), "duplicate id"));
            }
            rules.push(rule);
        }
    }
    let mut chans = Vec::new();
    let mut cids = HashSet::new();
    for (i, c) in v.get("channels").and_then(|x| x.as_array()).into_iter().flatten().take(50).enumerate() {
        match channels::parse_channel(c) {
            Ok(ch) => {
                if !cids.insert(ch.id.clone()) {
                    errs.push(issue(format!("channels[{}].id", i), "duplicate id"));
                }
                chans.push(ch);
            }
            Err((f, m)) => errs.push(issue(format!("channels[{}].{}", i, f), &m)),
        }
    }
    let ai = match AiConfig::parse(v.get("ai")) {
        Ok(a) => a,
        Err(e) => {
            errs.push(issue("ai".into(), &e));
            AiConfig::parse(None).expect("default ai config")
        }
    };
    if ai.enabled && ai.key().is_err() {
        warns.push(issue("ai.key_file".into(), &format!("no API key in {}: investigations will fail", ai.key_file.display())));
    }
    let heartbeat_url = v.get("heartbeat_url").and_then(|x| x.as_str()).map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    if let Some(h) = &heartbeat_url {
        if !(h.starts_with("https://") || h.starts_with("http://")) {
            errs.push(issue("heartbeat_url".into(), "must be an http(s) URL"));
        }
    }
    if chans.is_empty() && !rules.is_empty() {
        warns.push(issue("channels".into(), "no channels: incidents are recorded but nobody is notified"));
    }
    if (!chans.is_empty() || heartbeat_url.is_some()) && http::client().is_none() {
        warns.push(issue("channels".into(), "neither curl nor wget is installed: notifications cannot be sent"));
    }
    let server_id = v.get("server_id").and_then(|x| x.as_str()).map(String::from).filter(|s| !s.is_empty()).unwrap_or_else(crate::sysinfo::hostname);
    let server_name = v.get("server_name").and_then(|x| x.as_str()).map(String::from).filter(|s| !s.is_empty()).unwrap_or_else(crate::sysinfo::hostname);
    let cfg = Config {
        server_id: util::trunc_chars(&server_id, 128),
        server_name: util::trunc_chars(&server_name, 128),
        cooldown_s: (v.get("cooldown_minutes").and_then(|x| x.as_f64()).unwrap_or(30.0).clamp(0.0, 10080.0) * 60.0) as i64,
        maintenance_until: v.get("maintenance_until").and_then(|x| x.as_i64()).unwrap_or(0),
        muted: str_list(v.get("muted_rules")),
        heartbeat_url,
        rules,
        channels: chans,
        ai,
    };
    if errs.is_empty() {
        (Some(cfg), errs, warns)
    } else {
        (None, errs, warns)
    }
}

pub struct Loaded {
    pub exists: bool,
    pub config: Option<Config>,
    pub errors: Vec<Value>,
    pub warnings: Vec<Value>,
}

fn file_stamp(p: &std::path::Path) -> Option<(SystemTime, u64)> {
    std::fs::metadata(p).ok().map(|m| (m.modified().unwrap_or(SystemTime::UNIX_EPOCH), m.len()))
}

/// Read ~/.slash/sentinel.json, repairing its mode to 0600.
pub fn load_config() -> Loaded {
    let p = config_path();
    let Ok(bytes) = std::fs::read(&p) else {
        return Loaded { exists: false, config: None, errors: Vec::new(), warnings: Vec::new() };
    };
    let repaired = util::ensure_private(&p);
    if bytes.len() > 4 << 20 {
        return Loaded { exists: true, config: None, errors: vec![issue(String::new(), "sentinel.json is larger than 4 MiB")], warnings: Vec::new() };
    }
    let v: Value = match serde_json::from_slice(&bytes) {
        Ok(v) => v,
        Err(e) => return Loaded { exists: true, config: None, errors: vec![issue(String::new(), &format!("invalid JSON: {}", e))], warnings: Vec::new() },
    };
    let (config, errors, mut warnings) = parse_config(&v);
    if repaired {
        warnings.push(issue(String::new(), "sentinel.json was readable by others; its mode was repaired to 0600"));
    }
    Loaded { exists: true, config, errors, warnings }
}

// ---------------------------------------------------------------------------
// Rule engine (pure)

#[derive(Debug, Clone, PartialEq)]
pub enum Obs {
    /// A threshold metric; judged against the rule's threshold with hysteresis.
    Value { value: f64, shown: String, detail: String },
    Bad { value: String, detail: String },
    Ok { value: String, detail: String },
    /// A discrete event (OOM kill, new login IP, config change, container death).
    Event { value: String, detail: String },
}

#[derive(Debug, Clone, PartialEq)]
pub enum Tr {
    Fire { key: String, subject: String, value: String, detail: String },
    Repeat { key: String, subject: String, value: String, detail: String },
    Resolve { key: String, subject: String, detail: String, quiet: bool },
}

#[derive(Default, Clone, Debug)]
struct KeyState {
    pending_since: Option<i64>,
    firing: bool,
    event: bool,
    last_event: i64,
}

#[derive(Default)]
pub struct Engine {
    keys: HashMap<String, KeyState>,
}

pub fn key_of(rule_id: &str, subject: &str) -> String {
    format!("{}|{}", rule_id, subject)
}

impl Engine {
    pub fn is_bad(r: &Rule, firing: bool, obs: &Obs) -> bool {
        match obs {
            Obs::Value { value, .. } => *value > r.threshold || (firing && *value > r.threshold - r.clear_margin),
            Obs::Bad { .. } | Obs::Event { .. } => true,
            Obs::Ok { .. } => false,
        }
    }

    pub fn observe(&mut self, r: &Rule, subject: &str, obs: Obs, now: i64) -> Option<Tr> {
        let key = key_of(&r.id, subject);
        let st = self.keys.entry(key.clone()).or_default();
        let (value, detail) = match &obs {
            Obs::Value { shown, detail, .. } => (shown.clone(), detail.clone()),
            Obs::Bad { value, detail } | Obs::Ok { value, detail } | Obs::Event { value, detail } => (value.clone(), detail.clone()),
        };
        if let Obs::Event { .. } = obs {
            st.event = true;
            st.last_event = now;
            if st.firing {
                return Some(Tr::Repeat { key, subject: subject.into(), value, detail });
            }
            st.firing = true;
            return Some(Tr::Fire { key, subject: subject.into(), value, detail });
        }
        st.event = false;
        if Self::is_bad(r, st.firing, &obs) {
            if st.firing {
                return None;
            }
            let since = *st.pending_since.get_or_insert(now);
            if now - since >= r.for_s {
                st.firing = true;
                st.pending_since = None;
                return Some(Tr::Fire { key, subject: subject.into(), value, detail });
            }
            None
        } else {
            st.pending_since = None;
            if st.firing {
                st.firing = false;
                return Some(Tr::Resolve { key, subject: subject.into(), detail, quiet: false });
            }
            None
        }
    }

    /// After a successful probe: conditions whose subject was not observed are
    /// over; event incidents resolve quietly after `resolve_after` without events.
    pub fn sweep(&mut self, r: &Rule, seen: &HashSet<String>, now: i64) -> Vec<Tr> {
        let prefix = format!("{}|", r.id);
        let mut out = Vec::new();
        let mut drop_keys = Vec::new();
        for (key, st) in self.keys.iter_mut() {
            let Some(subject) = key.strip_prefix(&prefix) else { continue };
            if st.event {
                if st.firing && now - st.last_event >= r.resolve_after_s {
                    st.firing = false;
                    out.push(Tr::Resolve { key: key.clone(), subject: subject.into(), detail: "No new events".into(), quiet: true });
                }
                if !st.firing {
                    drop_keys.push(key.clone());
                }
            } else if !seen.contains(subject) {
                if st.firing {
                    out.push(Tr::Resolve { key: key.clone(), subject: subject.into(), detail: "No longer observed".into(), quiet: false });
                }
                drop_keys.push(key.clone());
            }
        }
        for k in drop_keys {
            self.keys.remove(&k);
        }
        out.sort_by(|a, b| format!("{:?}", a).cmp(&format!("{:?}", b)));
        out
    }

    pub fn restore(&mut self, key: &str, event: bool, last_event: i64) {
        self.keys.insert(key.to_string(), KeyState { pending_since: None, firing: true, event, last_event });
    }

    pub fn forget(&mut self, key: &str) {
        self.keys.remove(key);
    }

    pub fn state(&self, key: &str) -> &'static str {
        match self.keys.get(key) {
            Some(s) if s.firing => "firing",
            Some(s) if s.pending_since.is_some() => "pending",
            _ => "ok",
        }
    }
}

// ---------------------------------------------------------------------------
// Probes

#[derive(Default)]
pub struct ProbeState {
    pub last_run: i64,
    /// Event cursor (unix s): events after this are new.
    pub cursor: i64,
    dies: HashMap<String, VecDeque<i64>>,
    seen_ips: Option<HashSet<String>>,
    pub last_obs: Vec<Value>,
    pub last_error: Option<String>,
}

pub struct Host {
    pub cpu: Option<f64>,
    pub mem: metrics::MemInfo,
    pub load1: f64,
    pub cores: usize,
    pub disks: Vec<Value>,
}

pub struct HostSampler {
    prev: Option<metrics::CpuTimes>,
}

impl HostSampler {
    pub fn new() -> Self {
        HostSampler { prev: None }
    }
    pub fn sample(&mut self) -> Host {
        let (cpu_now, cores) = metrics::parse_stat_cpus(&util::read_file_string("/proc/stat").unwrap_or_default());
        let cpu = self.prev.filter(|_| cpu_now.total > 0).map(|p| metrics::cpu_pct(&p, &cpu_now).total);
        if cpu_now.total > 0 {
            self.prev = Some(cpu_now);
        }
        Host {
            cpu,
            mem: metrics::parse_meminfo(&util::read_file_string("/proc/meminfo").unwrap_or_default()),
            load1: metrics::parse_loadavg(&util::read_file_string("/proc/loadavg").unwrap_or_default())[0],
            cores: if cores.is_empty() { crate::sysinfo::cores() } else { cores.len() },
            disks: metrics::disks(),
        }
    }
}

fn pct_obs(v: f64, label: &str) -> Obs {
    let v = metrics::r1(v);
    Obs::Value { value: v, shown: format!("{}%", v), detail: format!("{} at {}%", label, v) }
}

fn name_matches(filters: &[String], name: &str) -> bool {
    filters.is_empty()
        || filters.iter().any(|f| match f.strip_suffix('*') {
            Some(p) => name.starts_with(p),
            None => f == name,
        })
}

fn unit_matches(filters: &[String], unit: &str) -> bool {
    filters.is_empty() || filters.iter().any(|f| f == unit || format!("{}.service", f) == unit)
}

/// Parse "Mar  1 12:00:00 2025 GMT" (openssl / curl certificate dates).
pub fn parse_cert_date(s: &str) -> Option<i64> {
    let t: Vec<&str> = s.split_whitespace().collect();
    if t.len() < 4 {
        return None;
    }
    let mo = util::month_from_abbr(t[0])?;
    let d: u32 = t[1].parse().ok()?;
    let hms: Vec<u32> = t[2].split(':').filter_map(|x| x.parse().ok()).collect();
    let y: i64 = t[3].parse().ok()?;
    if hms.len() != 3 {
        return None;
    }
    Some(util::utc_to_unix(y, mo, d, hms[0], hms[1], hms[2]))
}

fn cert_expiry(host: &str, port: u16, timeout: Duration) -> Result<i64, String> {
    let target = format!("{}:{}", host, port);
    if util::which("openssl").is_some() {
        if let Ok(o) = util::run_cmd_input("openssl", &["s_client", "-connect", &target, "-servername", host], Some(Vec::new()), timeout, 1 << 20) {
            let out = String::from_utf8_lossy(&o.stdout);
            if let (Some(a), Some(b)) = (out.find("-----BEGIN CERTIFICATE-----"), out.find("-----END CERTIFICATE-----")) {
                let pem = out[a..b + 25].to_string();
                if let Ok(x) = util::run_cmd_input("openssl", &["x509", "-noout", "-enddate"], Some(pem.into_bytes()), Duration::from_secs(5), 4096) {
                    if let Some(ts) = String::from_utf8_lossy(&x.stdout).trim().strip_prefix("notAfter=").and_then(parse_cert_date) {
                        return Ok(ts);
                    }
                }
            }
        }
    }
    if util::which("curl").is_some() {
        let url = format!("https://{}/", target);
        let secs = timeout.as_secs().max(1).to_string();
        if let Ok(o) = util::run_cmd("curl", &["-q", "-skv", "-o", "/dev/null", "--max-time", &secs, &url], timeout + Duration::from_secs(2), 4096) {
            let err = String::from_utf8_lossy(&o.stderr);
            if let Some(ts) = err.lines().find_map(|l| l.split_once("expire date:").and_then(|(_, d)| parse_cert_date(d.trim()))) {
                return Ok(ts);
            }
            return Err(format!("no certificate from {}", target));
        }
    }
    Err("openssl or curl is required for cert checks".into())
}

fn docker_events(since: i64, now: i64) -> Result<Vec<Value>, String> {
    use std::io::Read;
    let filters = crate::docker::qenc(r#"{"type":["container"],"event":["die","oom"]}"#);
    let path = format!("/events?since={}&until={}&filters={}", since, now, filters);
    let resp = crate::docker::get(&path, Some(Duration::from_secs(5))).map_err(|e| format!("docker: {}", e))?;
    if resp.status >= 300 {
        return Err(format!("docker events: HTTP {}", resp.status));
    }
    let mut data = Vec::new();
    let _ = resp.body.take(8 << 20).read_to_end(&mut data);
    Ok(serde_json::Deserializer::from_slice(&data).into_iter::<Value>().flatten().take(5000).collect())
}

fn ip_of_login(title: &str) -> Option<String> {
    let rest = title.split(" from ").nth(1)?;
    Some(rest.split_whitespace().next()?.to_string())
}

/// Measure one rule. Errors mean "no data" (nothing changes state).
pub fn probe(r: &Rule, ps: &mut ProbeState, host: &Host, now: i64, dry_run: bool) -> Result<Vec<(String, Obs)>, String> {
    if ps.cursor == 0 {
        // Daemon: only events from now on. sentinel-check: the last hour.
        ps.cursor = if dry_run { now - 3600 } else { now };
    }
    let mut out = Vec::new();
    match r.kind {
        Kind::Cpu => out.push((String::new(), pct_obs(host.cpu.ok_or("warming up (needs two samples)")?, "CPU"))),
        Kind::Memory => {
            if host.mem.total == 0 {
                return Err("/proc/meminfo unavailable".into());
            }
            out.push((String::new(), pct_obs(host.mem.used_pct(), "Memory")))
        }
        Kind::Swap => {
            let used = host.mem.swap_total.saturating_sub(host.mem.swap_free);
            out.push((String::new(), pct_obs(metrics::pct(used, host.mem.swap_total), "Swap")))
        }
        Kind::Load => {
            let p = metrics::r1(host.load1 / host.cores.max(1) as f64 * 100.0);
            out.push((String::new(), Obs::Value { value: p, shown: format!("{:.2}", host.load1), detail: format!("Load {:.2} on {} cores ({}%)", host.load1, host.cores, p) }));
        }
        Kind::Disk | Kind::Inodes => {
            for d in &host.disks {
                let mount = d["mount"].as_str().unwrap_or("");
                if r.mount != "*" && r.mount != mount {
                    continue;
                }
                let (field, label) = if r.kind == Kind::Disk { ("used_pct", "Disk") } else { ("inodes_pct", "Inodes on") };
                let v = d[field].as_f64().unwrap_or(0.0);
                let mut o = pct_obs(v, &format!("{} {}", label, mount));
                if let (Obs::Value { detail, .. }, Kind::Disk) = (&mut o, r.kind) {
                    detail.push_str(&format!(" ({} free)", report::bytes(d["avail"].as_u64().unwrap_or(0))));
                }
                out.push((mount.to_string(), o));
            }
            if out.is_empty() && r.mount != "*" {
                return Err(format!("mount {} not found", r.mount));
            }
        }
        Kind::ServiceFailed => {
            if !crate::sysinfo::has_systemd() {
                return Err("systemd not available".into());
            }
            for u in metrics::services_failed() {
                if unit_matches(&r.units, &u) {
                    out.push((u.clone(), Obs::Bad { value: "failed".into(), detail: format!("{} entered the failed state", u) }));
                }
            }
        }
        Kind::Container => {
            if !crate::docker::available() {
                return Err("docker socket unavailable".into());
            }
            let events = docker_events(ps.cursor + 1, now)?;
            ps.cursor = now;
            for e in &events {
                let attrs = e.pointer("/Actor/Attributes");
                let name = attrs.and_then(|a| a.get("name")).and_then(|x| x.as_str()).unwrap_or("?").to_string();
                if !name_matches(&r.names, &name) {
                    continue;
                }
                let action = e.get("Action").or_else(|| e.get("status")).and_then(|x| x.as_str()).unwrap_or("");
                let ts = e.get("time").and_then(|x| x.as_i64()).unwrap_or(now);
                if action == "die" {
                    let code = attrs.and_then(|a| a.get("exitCode")).and_then(|x| x.as_str()).unwrap_or("?").to_string();
                    ps.dies.entry(name.clone()).or_default().push_back(ts);
                    if code != "0" {
                        out.push((format!("{}:died", name), Obs::Event { value: format!("exit {}", code), detail: format!("Container {} exited with code {}", name, code) }));
                    }
                } else if action == "oom" {
                    out.push((format!("{}:oom", name), Obs::Event { value: "oom".into(), detail: format!("Container {} hit its memory limit (OOM kill)", name) }));
                }
            }
            for (name, q) in ps.dies.iter_mut() {
                while q.front().map_or(false, |t| *t < now - r.restart_window_s) {
                    q.pop_front();
                }
                let n = q.len();
                let o = if n >= r.restart_count {
                    Obs::Bad { value: format!("{} restarts", n), detail: format!("Container {} restarted {} times in {} min (restart loop)", name, n, r.restart_window_s / 60) }
                } else {
                    Obs::Ok { value: format!("{} restarts", n), detail: format!("Container {} stable", name) }
                };
                out.push((format!("{}:restart_loop", name), o));
            }
            ps.dies.retain(|_, q| !q.is_empty());
            for c in metrics::containers_cached().iter() {
                if !name_matches(&r.names, &c.name) || c.state != "running" {
                    continue;
                }
                if c.status.contains("(unhealthy)") {
                    out.push((format!("{}:unhealthy", c.name), Obs::Bad { value: "unhealthy".into(), detail: format!("Container {} is unhealthy ({})", c.name, c.status) }));
                }
            }
        }
        Kind::Oom | Kind::Login => {
            let kind = if r.kind == Kind::Oom { "oom" } else { "login" };
            let since = ps.cursor;
            let evs = timeline::collect(since - 5, Some(&[kind.to_string()]));
            ps.cursor = now;
            if r.kind == Kind::Oom {
                for e in evs.iter().filter(|e| e.ts > since) {
                    out.push((String::new(), Obs::Event { value: "oom".into(), detail: format!("{}\n{}", e.title, util::trunc_chars(&e.detail, 500)) }));
                }
            } else {
                // Seen-IP set: the first run records history as a baseline.
                if ps.seen_ips.is_none() {
                    let existing: Option<HashSet<String>> = std::fs::read(seen_ips_path()).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()).and_then(|v| v.get("ips").and_then(|a| a.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()));
                    let set = match existing {
                        Some(s) => s,
                        None => {
                            let base: HashSet<String> = timeline::collect(now - 30 * 86400, Some(&["login".to_string()])).iter().filter_map(|e| ip_of_login(&e.title)).collect();
                            if !dry_run {
                                save_seen_ips(&base);
                            }
                            base
                        }
                    };
                    ps.seen_ips = Some(set);
                }
                let seen = ps.seen_ips.get_or_insert_with(HashSet::new);
                let mut changed = false;
                for e in evs.iter().filter(|e| e.ts > since) {
                    let Some(ip) = ip_of_login(&e.title) else { continue };
                    if seen.contains(&ip) {
                        continue;
                    }
                    if !dry_run {
                        seen.insert(ip.clone());
                        changed = true;
                    }
                    out.push((ip.clone(), Obs::Event { value: ip.clone(), detail: format!("{} — first login ever seen from {}", e.title, ip) }));
                }
                if changed {
                    save_seen_ips(seen);
                }
            }
        }
        Kind::ConfigChange => {
            let since = ps.cursor;
            ps.cursor = now;
            for e in crate::store::Store::open_default().entries() {
                if (e.ts as i64) <= since || e.op != "tracked" || e.reason.as_deref() == Some("baseline") {
                    continue;
                }
                if !r.paths.is_empty() && !r.paths.iter().any(|p| e.path == *p || e.path.starts_with(&format!("{}/", p.trim_end_matches('/')))) {
                    continue;
                }
                let what = if e.sha256.is_none() { "deleted" } else { "changed" };
                out.push((e.path.clone(), Obs::Event { value: what.into(), detail: format!("{} {} (version {}; undo with fs.restore)", e.path, what, e.version_id) }));
            }
        }
        Kind::LogPattern => {
            let src = logs::parse_source(Some(&r.source)).map_err(|e| e.message)?;
            let re = r.regex.as_ref().ok_or("no regex")?;
            let lines = logs::read_lines(&src, 5000).map_err(|e| e.message)?;
            let from = now - r.window_s;
            let (mut n, mut last_ts, mut last_line) = (0u64, None, String::new());
            for l in &lines {
                let ts = drain::extract_ts(l).0.or(last_ts);
                last_ts = ts;
                if ts.map_or(false, |t| t >= from) && re.is_match(l) {
                    n += 1;
                    last_line = l.clone();
                }
            }
            let detail = format!("{} match{} of /{}/ in {} min{}", n, if n == 1 { "" } else { "es" }, re.as_str(), r.window_s / 60, if n > 0 { format!("; last: {}", util::trunc_chars(&redact(&last_line), 300)) } else { String::new() });
            out.push((String::new(), if n >= r.count { Obs::Bad { value: n.to_string(), detail } } else { Obs::Ok { value: n.to_string(), detail } }));
        }
        Kind::Http => {
            let mut req = http::Request::get(&r.url, Duration::from_secs(r.timeout_s));
            req.max_body = 1 << 20;
            let o = match http::request(&req) {
                Err(e) if e.code == "unavailable" || e.code == "invalid_params" => return Err(e.message),
                Err(e) => Obs::Bad { value: "down".into(), detail: format!("{} unreachable: {}", r.url, e.message) },
                Ok(resp) => {
                    let ms = resp.elapsed_ms;
                    let st = resp.status;
                    let bad = if r.expect_status > 0 && st != r.expect_status {
                        Some(format!("{} returned {} (expected {})", r.url, st, r.expect_status))
                    } else if r.expect_status == 0 && !(200..400).contains(&st) {
                        Some(format!("{} returned {}", r.url, st))
                    } else if !r.contains.is_empty() && !resp.text().contains(&r.contains) {
                        Some(format!("{} body is missing \"{}\"", r.url, r.contains))
                    } else if r.max_latency_ms > 0 && ms > r.max_latency_ms {
                        Some(format!("{} slow: {} ms (limit {} ms)", r.url, ms, r.max_latency_ms))
                    } else {
                        None
                    };
                    match bad {
                        Some(d) => Obs::Bad { value: format!("{} ms", ms), detail: d },
                        None => Obs::Ok { value: format!("{} ms", ms), detail: format!("{} {} in {} ms", r.url, st, ms) },
                    }
                }
            };
            out.push((String::new(), o));
        }
        Kind::Tcp => {
            use std::net::{TcpStream, ToSocketAddrs};
            let target = format!("{}:{}", r.host.trim_start_matches('[').trim_end_matches(']'), r.port);
            let addrs: Vec<_> = (r.host.as_str(), r.port).to_socket_addrs().map(|a| a.collect()).unwrap_or_default();
            let ok = addrs.iter().take(4).any(|a| TcpStream::connect_timeout(a, Duration::from_secs(r.timeout_s.min(10))).is_ok());
            out.push((
                String::new(),
                if ok {
                    Obs::Ok { value: "open".into(), detail: format!("TCP {} open", target) }
                } else {
                    Obs::Bad { value: "closed".into(), detail: if addrs.is_empty() { format!("TCP {}: cannot resolve host", target) } else { format!("TCP {} unreachable", target) } }
                },
            ));
        }
        Kind::Cert => {
            let o = match cert_expiry(&r.host, r.port, Duration::from_secs(r.timeout_s.max(10))) {
                Ok(exp) => {
                    let days = metrics::r1((exp - now) as f64 / 86400.0);
                    let d = format!("TLS certificate for {}:{} expires in {} days ({})", r.host, r.port, days, util::iso8601(exp));
                    if days < r.days_left {
                        Obs::Bad { value: format!("{}d", days), detail: d }
                    } else {
                        Obs::Ok { value: format!("{}d", days), detail: d }
                    }
                }
                Err(e) if e.contains("required") => return Err(e),
                Err(e) => Obs::Bad { value: "none".into(), detail: format!("TLS check for {}:{} failed: {}", r.host, r.port, e) },
            };
            out.push((String::new(), o));
        }
        Kind::ProcessAbsent => {
            let rd = std::fs::read_dir("/proc").map_err(|_| "no /proc".to_string())?;
            let me = std::process::id().to_string();
            let mut found = None;
            for e in rd.flatten() {
                let n = e.file_name().to_string_lossy().into_owned();
                if !n.bytes().all(|b| b.is_ascii_digit()) || n == me {
                    continue;
                }
                if let Ok(b) = std::fs::read(e.path().join("cmdline")) {
                    let s = String::from_utf8_lossy(&b).replace('\0', " ");
                    if s.contains(&r.matcher) {
                        found = Some(n);
                        break;
                    }
                }
            }
            out.push((
                String::new(),
                match found {
                    Some(pid) => Obs::Ok { value: "running".into(), detail: format!("'{}' running (pid {})", r.matcher, pid) },
                    None => Obs::Bad { value: "absent".into(), detail: format!("No process matching '{}' is running", r.matcher) },
                },
            ));
        }
    }
    Ok(out)
}

fn save_seen_ips(set: &HashSet<String>) {
    let mut v: Vec<&String> = set.iter().collect();
    v.sort();
    v.truncate(10000);
    let _ = util::write_atomic_simple(&seen_ips_path(), json!({"ips": v}).to_string().as_bytes());
}

fn obs_json(r: &Rule, subject: &str, o: &Obs) -> Value {
    let (value, detail) = match o {
        Obs::Value { shown, detail, .. } => (shown, detail),
        Obs::Bad { value, detail } | Obs::Ok { value, detail } | Obs::Event { value, detail } => (value, detail),
    };
    json!({"subject": subject, "value": value, "detail": detail, "bad": Engine::is_bad(r, false, o)})
}

// ---------------------------------------------------------------------------
// Notifications and investigations

fn now_i() -> i64 {
    util::now_s() as i64
}

fn rule_label(inc: &Value) -> String {
    let name = inc["rule_name"].as_str().unwrap_or("");
    match inc["subject"].as_str() {
        Some(s) if !s.is_empty() && !name.contains(s) => format!("{} ({})", name, s),
        _ => name.to_string(),
    }
}

pub fn diagnosis_text(inv: &Value) -> Option<String> {
    if inv["status"] != "done" {
        return None;
    }
    let mut t = String::new();
    let conf = inv["confidence"].as_f64().map(|c| format!(", confidence {:.0}%", c * 100.0)).unwrap_or_default();
    t.push_str(&format!("AI diagnosis ({}{}):\n{}", inv["model"].as_str().unwrap_or("?"), conf, inv["summary"].as_str().unwrap_or("")));
    if let Some(c) = inv["likely_cause"].as_str().filter(|s| !s.is_empty()) {
        t.push_str(&format!("\nLikely cause: {}", c));
    }
    let ev: Vec<&str> = inv["evidence"].as_array().map(|a| a.iter().filter_map(|x| x.as_str()).take(5).collect()).unwrap_or_default();
    if !ev.is_empty() {
        t.push_str("\nEvidence:");
        for e in ev {
            t.push_str(&format!("\n- {}", e));
        }
    }
    if let Some(d) = inv.pointer("/suggested_fix/description").and_then(|x| x.as_str()).filter(|s| !s.is_empty()) {
        t.push_str(&format!("\nSuggested fix (risk: {}): {}", inv.pointer("/suggested_fix/risk").and_then(|x| x.as_str()).unwrap_or("?"), d));
        for c in inv.pointer("/suggested_fix/commands").and_then(|x| x.as_array()).into_iter().flatten().filter_map(|x| x.as_str()).take(5) {
            t.push_str(&format!("\n  $ {}", c));
        }
    }
    Some(t)
}

fn message_for(cfg: &Config, inc: &Value, state: State, with_diag: bool) -> Message {
    let sev = Severity::parse(inc["severity"].as_str().unwrap_or("")).unwrap_or(Severity::Warning);
    let rule = rule_label(inc);
    let mut text = inc["detail"].as_str().unwrap_or("").to_string();
    if state == State::Resolved {
        text = format!("{}\n(fired {}, open for {})", inc["resolve_detail"].as_str().unwrap_or("Condition cleared"), util::iso8601(inc["fired_at"].as_i64().unwrap_or(0)), report::duration((inc["resolved_at"].as_i64().unwrap_or(0) - inc["fired_at"].as_i64().unwrap_or(0)).max(0) as u64));
    } else if with_diag {
        match diagnosis_text(&inc["investigation"]) {
            Some(d) => text = format!("{}\n\n{}", text, d),
            None if matches!(inc.pointer("/investigation/status").and_then(|x| x.as_str()), Some("pending") | Some("running")) => text.push_str("\n\nAI investigation in progress; the diagnosis will follow."),
            None => {}
        }
    }
    let subject = inc["subject"].as_str().unwrap_or("");
    let rule_id = inc["rule_id"].as_str().unwrap_or("");
    Message {
        state,
        severity: sev,
        title: channels::title_for(state, sev, &cfg.server_name, &rule),
        text,
        server: cfg.server_name.clone(),
        rule,
        value: inc["value"].as_str().unwrap_or("-").to_string(),
        at: util::iso8601(now_i()),
        dedup_key: if subject.is_empty() { format!("{}:{}", cfg.server_id, rule_id) } else { format!("{}:{}:{}", cfg.server_id, rule_id, subject) },
    }
}

fn deliver(cfg: &Config, id: &str, m: &Message, skip_pagerduty: bool) -> Vec<Delivery> {
    let mut out = Vec::new();
    for c in cfg.channels.iter().filter(|c| c.accepts(m.severity) && !(skip_pagerduty && c.kind == "pagerduty")) {
        out.push(channels::send(c, m));
    }
    let at = now_i();
    let state = m.state.name();
    let _ = incidents::update(id, |inc| {
        let mut d: Vec<Value> = inc["deliveries"].as_array().cloned().unwrap_or_default();
        for x in &out {
            let mut j = x.to_json();
            j["at"] = json!(at);
            j["state"] = json!(state);
            d.push(j);
        }
        let skip = d.len().saturating_sub(50);
        inc["deliveries"] = json!(d.split_off(skip));
    });
    out
}

/// Concurrency + hourly budget for automatic investigations.
fn slots() -> &'static (Mutex<usize>, Condvar) {
    static S: OnceLock<(Mutex<usize>, Condvar)> = OnceLock::new();
    S.get_or_init(|| (Mutex::new(0), Condvar::new()))
}
const MAX_CONCURRENT: usize = 2;
const MAX_PER_HOUR: usize = 12;

struct Slot;
impl Slot {
    fn acquire(cancel: &AtomicBool) -> Option<Slot> {
        let (m, cv) = slots();
        let mut n = m.lock().unwrap_or_else(|e| e.into_inner());
        while *n >= MAX_CONCURRENT {
            if cancel.load(Ordering::Relaxed) {
                return None;
            }
            n = cv.wait_timeout(n, Duration::from_millis(500)).map(|r| r.0).unwrap_or_else(|e| e.into_inner().0);
        }
        *n += 1;
        Some(Slot)
    }
}
impl Drop for Slot {
    fn drop(&mut self) {
        let (m, cv) = slots();
        let mut n = m.lock().unwrap_or_else(|e| e.into_inner());
        *n = n.saturating_sub(1);
        cv.notify_one();
    }
}

fn hourly_budget_ok() -> bool {
    static H: OnceLock<Mutex<VecDeque<i64>>> = OnceLock::new();
    let mut q = H.get_or_init(|| Mutex::new(VecDeque::new())).lock().unwrap_or_else(|e| e.into_inner());
    let now = now_i();
    while q.front().map_or(false, |t| *t < now - 3600) {
        q.pop_front();
    }
    if q.len() >= MAX_PER_HOUR {
        return false;
    }
    q.push_back(now);
    true
}

fn related_source(cfg: &Config, inc: &Value) -> Value {
    let subject = inc["subject"].as_str().unwrap_or("");
    let rule = cfg.rules.iter().find(|r| inc["rule_id"] == r.id.as_str());
    match inc["kind"].as_str().unwrap_or("") {
        "service_failed" if !subject.is_empty() => json!({"kind": "journal", "unit": subject}),
        "container" if !subject.is_empty() => json!({"kind": "docker", "container": subject.split(':').next().unwrap_or(subject)}),
        "log_pattern" => rule.map(|r| r.source.clone()).unwrap_or(json!({"kind": "journal"})),
        _ => {
            if util::which("journalctl").is_some() {
                json!({"kind": "journal"})
            } else if std::path::Path::new("/var/log/syslog").exists() {
                json!({"kind": "file", "path": "/var/log/syslog"})
            } else {
                json!({"kind": "file", "path": "/var/log/messages"})
            }
        }
    }
}

/// The context bundle sent with the first request (redacted, capped).
pub fn build_context(cfg: &Config, inc: &Value) -> String {
    let never = || Arc::new(AtomicBool::new(false));
    let mut c = String::new();
    let fired = inc["fired_at"].as_i64().unwrap_or(0);
    c.push_str(&format!(
        "# Incident\nServer: {} (id {})\nAlert: {}\nKind: {} · severity {} · fired {} UTC\nValue: {}\nDetail: {}\n",
        cfg.server_name,
        cfg.server_id,
        inc["title"].as_str().unwrap_or(""),
        inc["kind"].as_str().unwrap_or(""),
        inc["severity"].as_str().unwrap_or(""),
        util::iso8601(fired),
        inc["value"].as_str().unwrap_or("-"),
        inc["detail"].as_str().unwrap_or("")
    ));
    if inc["test"] == true {
        c.push_str("NOTE: this is a synthetic test incident sent to verify the AI setup. Do a quick general health check (one or two tool calls) and report.\n");
    }
    let hello = rpc::call_local("hello", json!({}), never()).unwrap_or(Value::Null);
    c.push_str("\n# Current state\n");
    c.push_str(&report::overview(&hello, &metrics::snapshot()));
    c.push_str("\n# Metrics\n");
    c.push_str(&report::history_summary(60));
    c.push_str("\n# Timeline (last 3 h)\n");
    let tl = rpc::call_local("timeline", json!({"since_minutes": 180, "limit": 400}), never()).unwrap_or(Value::Null);
    c.push_str(&report::timeline(tl["events"].as_array().map(|a| a.as_slice()).unwrap_or(&[]), 120));
    let src = related_source(cfg, inc);
    c.push_str(&format!("\n# Log patterns ({}, last 3 h)\n", src));
    match rpc::call_local("logs.patterns", json!({"source": src, "lines": 5000, "since_minutes": 180, "limit": 30}), never()) {
        Ok(v) => c.push_str(&report::patterns(&v, 30)),
        Err(e) => c.push_str(&format!("unavailable: {}\n", e.message)),
    }
    if util::which("journalctl").is_some() {
        c.push_str("\n# Recent errors (journalctl -p err, last 3 h)\n");
        if let Ok(o) = util::run_cmd("journalctl", &["--no-pager", "-q", "-p", "err", "-n", "200", "--since", "-3h", "-o", "short-iso"], Duration::from_secs(15), 256 * 1024) {
            let s = String::from_utf8_lossy(&o.stdout);
            let lines: Vec<&str> = s.lines().collect();
            let tail = &lines[lines.len().saturating_sub(200)..];
            let mut t = tail.join("\n");
            if t.len() > 20000 {
                let mut cut = t.len() - 20000;
                while !t.is_char_boundary(cut) {
                    cut += 1;
                }
                t = format!("…{}", &t[cut..]);
            }
            c.push_str(if t.is_empty() { "none" } else { &t });
            c.push('\n');
        }
    }
    c.push_str("\n# Task\nFind the most likely cause of this alert. Use the tools to dig further (logs of the affected unit or container, config, recent changes). Then answer with the JSON object described in your instructions.\n");
    let mut c = redact(&c);
    if c.len() > 60_000 {
        let mut cut = 60_000;
        while !c.is_char_boundary(cut) {
            cut -= 1;
        }
        c.truncate(cut);
        c.push_str("\n[context truncated]");
    }
    c
}

/// Run (or re-run) an investigation for incident `id`, saving the result.
pub fn run_investigation(cfg: &Config, id: &str, cancel: &AtomicBool, max_rounds: Option<u32>) -> RpcResult<Value> {
    let mut ai = cfg.ai.clone();
    if let Some(m) = max_rounds {
        ai.max_rounds = ai.max_rounds.min(m);
    }
    let base = json!({"status": "pending", "provider": ai.provider.name(), "model": ai.model, "started_at": null, "finished_at": null, "rounds": 0, "error": null});
    incidents::update(id, |inc| inc["investigation"] = base.clone())?;
    let _slot = Slot::acquire(cancel).ok_or_else(|| RpcError::new("cancelled", "cancelled"))?;
    let started = now_i();
    let inc = incidents::update(id, |inc| {
        inc["investigation"]["status"] = json!("running");
        inc["investigation"]["started_at"] = json!(started);
    })?;
    let result: Result<(llm::Diagnosis, u32), String> = (|| {
        let key = ai.key()?;
        let context = build_context(cfg, &inc);
        let mut send = llm::http_transport(&ai, key);
        let mut exec = |n: &str, i: &Value| llm::exec_tool(n, i);
        llm::run_loop(&ai, &context, &mut send, &mut exec, cancel)
    })();
    let finished = now_i();
    let inv = match result {
        Ok((d, rounds)) => json!({
            "status": "done", "provider": ai.provider.name(), "model": ai.model, "started_at": started, "finished_at": finished,
            "summary": d.summary, "likely_cause": d.likely_cause, "evidence": d.evidence,
            "suggested_fix": {"description": d.fix_description, "commands": d.fix_commands, "risk": if d.fix_risk.is_empty() { Value::Null } else { json!(d.fix_risk) }},
            "confidence": d.confidence, "rounds": rounds, "error": null,
        }),
        Err(e) => {
            crate::log!("investigation {} failed: {}", id, e);
            json!({"status": "failed", "provider": ai.provider.name(), "model": ai.model, "started_at": started, "finished_at": finished, "rounds": 0, "error": util::trunc_chars(&redact(&e), 500)})
        }
    };
    incidents::update(id, |i| i["investigation"] = inv)
}

/// incidents.investigate: re-run now (blocking).
pub fn investigate_now(id: &str, cancel: &AtomicBool) -> RpcResult<Value> {
    let l = load_config();
    let cfg = l.config.ok_or_else(|| RpcError::new("unavailable", if l.exists { "sentinel.json has errors" } else { "no sentinel.json" }))?;
    if !cfg.ai.enabled {
        return Err(RpcError::new("unavailable", "AI investigations are disabled (ai.enabled is false)"));
    }
    run_investigation(&cfg, id, cancel, None)
}

/// Investigate (if enabled) and notify (if `notify`), in one message when the
/// investigation finishes within 90 s, else a message now and a follow-up.
fn open_flow(cfg: Arc<Config>, id: String, investigate: bool, notify: bool) {
    let never = Arc::new(AtomicBool::new(false));
    let (tx, rx) = std::sync::mpsc::channel::<()>();
    if investigate {
        let (cfg2, id2, never2) = (cfg.clone(), id.clone(), never.clone());
        let _ = std::thread::Builder::new().name("investigate".into()).stack_size(1 << 20).spawn(move || {
            let _ = run_investigation(&cfg2, &id2, &never2, None);
            let _ = tx.send(());
        });
    } else {
        drop(tx);
    }
    if !notify {
        return;
    }
    let first_full = !investigate || rx.recv_timeout(Duration::from_secs(90)).is_ok();
    let Some(inc) = incidents::load(&id) else { return };
    let m = message_for(&cfg, &inc, State::Firing, true);
    deliver(&cfg, &id, &m, false);
    if !first_full && rx.recv().is_ok() {
        if let Some(inc) = incidents::load(&id) {
            if let Some(d) = diagnosis_text(&inc["investigation"]) {
                if inc["resolved_at"].is_null() {
                    let mut m = message_for(&cfg, &inc, State::Firing, false);
                    m.title = format!("{} — diagnosis ready", m.title);
                    m.text = d;
                    deliver(&cfg, &id, &m, true);
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Runtime (daemon)

pub struct Runtime {
    cfg: Option<Arc<Config>>,
    stamp: Option<(SystemTime, u64)>,
    errors: Vec<Value>,
    warnings: Vec<Value>,
    engine: Engine,
    probes: HashMap<String, ProbeState>,
    host: HostSampler,
    open: HashMap<String, String>,
    last_notified: HashMap<String, i64>,
    last_heartbeat: i64,
    hb_busy: Arc<AtomicBool>,
    restored: bool,
    last_eval: i64,
}

impl Runtime {
    pub fn new() -> Runtime {
        Runtime {
            cfg: None,
            stamp: None,
            errors: Vec::new(),
            warnings: Vec::new(),
            engine: Engine::default(),
            probes: HashMap::new(),
            host: HostSampler::new(),
            open: HashMap::new(),
            last_notified: HashMap::new(),
            last_heartbeat: 0,
            hb_busy: Arc::new(AtomicBool::new(false)),
            restored: false,
            last_eval: 0,
        }
    }

    fn reload_if_changed(&mut self) {
        let stamp = file_stamp(&config_path());
        if stamp == self.stamp && (self.cfg.is_some() || !self.errors.is_empty() || stamp.is_none()) {
            return;
        }
        self.stamp = stamp;
        let l = load_config();
        self.errors = l.errors;
        self.warnings = l.warnings;
        match l.config {
            Some(c) => {
                crate::log!("sentinel: loaded {} rules, {} channels", c.rules.len(), c.channels.len());
                self.cfg = Some(Arc::new(c));
            }
            None if !l.exists => self.cfg = None,
            None => {} // keep the last good config; errors are reported in status
        }
        // Rules that disappeared (or were disabled): close their incidents quietly.
        let live: HashSet<String> = self.cfg.as_ref().map(|c| c.rules.iter().filter(|r| r.enabled).map(|r| r.id.clone()).collect()).unwrap_or_default();
        let gone: Vec<(String, String)> = self.open.iter().filter(|(k, _)| !live.contains(k.split('|').next().unwrap_or(""))).map(|(k, v)| (k.clone(), v.clone())).collect();
        for (k, id) in gone {
            self.engine.forget(&k);
            self.open.remove(&k);
            let _ = incidents::update(&id, |i| {
                i["resolved_at"] = json!(now_i());
                i["resolve_detail"] = json!("Rule removed or disabled");
            });
        }
        self.probes.retain(|id, _| live.contains(id));
    }

    fn restore(&mut self) {
        self.restored = true;
        for e in incidents::load_index() {
            if !e["resolved_at"].is_null() || e["test"] == true {
                continue;
            }
            let (Some(key), Some(id)) = (e["key"].as_str(), e["id"].as_str()) else { continue };
            let event = matches!(e["kind"].as_str(), Some("oom" | "login" | "config_change")) || key.ends_with(":died") || key.ends_with(":oom");
            self.engine.restore(key, event, e["updated_at"].as_i64().unwrap_or(0));
            self.open.insert(key.to_string(), id.to_string());
        }
    }

    fn suppressed(&self, cfg: &Config, rule_id: &str, key: &str, now: i64) -> Option<&'static str> {
        if cfg.maintenance_until > now {
            Some("maintenance")
        } else if cfg.muted.iter().any(|m| m == rule_id) {
            Some("muted")
        } else if self.last_notified.get(key).map_or(false, |t| now - t < cfg.cooldown_s) {
            Some("cooldown")
        } else {
            None
        }
    }

    fn apply(&mut self, cfg: &Arc<Config>, r: &Rule, t: Tr, now: i64) {
        match t {
            Tr::Fire { key, subject, value, detail } => {
                let reason = self.suppressed(cfg, &r.id, &key, now);
                let notify = reason.is_none() && !cfg.channels.is_empty();
                let investigate = cfg.ai.enabled && !matches!(reason, Some("maintenance") | Some("muted")) && hourly_budget_ok();
                let id = incidents::new_id();
                let title = if subject.is_empty() || r.name.contains(&subject) { r.name.clone() } else { format!("{} ({})", r.name, subject) };
                let mut inc = json!({
                    "id": id, "key": key, "rule_id": r.id, "rule_name": r.name, "kind": r.kind.name(), "subject": subject,
                    "severity": r.severity.name(), "title": title, "detail": detail, "value": value,
                    "server_id": cfg.server_id, "server_name": cfg.server_name,
                    "fired_at": now, "resolved_at": null, "acknowledged": false, "notified": notify,
                    "suppressed": reason, "events": 1, "test": false,
                    "investigation": {"status": if investigate { "pending" } else { "skipped" }, "provider": cfg.ai.provider.name(), "model": cfg.ai.model,
                        "started_at": null, "finished_at": null, "rounds": 0,
                        "error": if investigate { Value::Null } else if !cfg.ai.enabled { json!("ai disabled") } else if reason.is_some() { json!(format!("suppressed ({})", reason.unwrap_or(""))) } else { json!("hourly investigation budget exhausted") }},
                });
                if let Err(e) = incidents::save(&mut inc) {
                    crate::log!("sentinel: cannot save incident: {}", e.message);
                    return;
                }
                crate::log!("sentinel: {} fired: {}", key, detail);
                self.open.insert(key.clone(), id.clone());
                if notify {
                    self.last_notified.insert(key, now);
                }
                if notify || investigate {
                    let c = cfg.clone();
                    let _ = std::thread::Builder::new().name("incident".into()).stack_size(1 << 20).spawn(move || open_flow(c, id, investigate, notify));
                }
            }
            Tr::Repeat { key, value, detail, .. } => {
                if let Some(id) = self.open.get(&key) {
                    let _ = incidents::update(id, |i| {
                        i["events"] = json!(i["events"].as_u64().unwrap_or(1) + 1);
                        i["value"] = json!(value);
                        i["detail"] = json!(detail);
                        i["last_event_at"] = json!(now);
                    });
                }
            }
            Tr::Resolve { key, detail, quiet, .. } => {
                let Some(id) = self.open.remove(&key) else { return };
                crate::log!("sentinel: {} resolved", key);
                let Ok(inc) = incidents::update(&id, |i| {
                    i["resolved_at"] = json!(now);
                    i["resolve_detail"] = json!(detail);
                }) else {
                    return;
                };
                if !quiet && inc["notified"] == true && cfg.maintenance_until <= now {
                    let c = cfg.clone();
                    let _ = std::thread::Builder::new().name("resolve".into()).stack_size(1 << 20).spawn(move || {
                        let m = message_for(&c, &inc, State::Resolved, false);
                        deliver(&c, &id, &m, false);
                    });
                }
            }
        }
    }

    /// Announce incidents whose notification was suppressed, once suppression ends.
    fn late_announce(&mut self, cfg: &Arc<Config>, now: i64) {
        if cfg.channels.is_empty() {
            return;
        }
        let open: Vec<(String, String)> = self.open.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
        for (key, id) in open {
            let rule_id = key.split('|').next().unwrap_or("");
            if self.suppressed(cfg, rule_id, &key, now).is_some() {
                continue;
            }
            let Some(inc) = incidents::load(&id) else { continue };
            if inc["notified"] == true || inc["acknowledged"] == true {
                continue;
            }
            if incidents::update(&id, |i| i["notified"] = json!(true)).is_err() {
                continue;
            }
            self.last_notified.insert(key, now);
            let c = cfg.clone();
            let _ = std::thread::Builder::new().name("incident".into()).stack_size(1 << 20).spawn(move || open_flow(c, id, false, true));
        }
    }

    fn heartbeat(&mut self, cfg: &Config, now: i64) {
        let Some(url) = cfg.heartbeat_url.clone() else { return };
        if now - self.last_heartbeat < 60 || self.hb_busy.swap(true, Ordering::SeqCst) {
            return;
        }
        self.last_heartbeat = now;
        let busy = self.hb_busy.clone();
        let _ = std::thread::Builder::new().name("heartbeat".into()).stack_size(256 * 1024).spawn(move || {
            if let Err(e) = http::request(&http::Request::get(&url, Duration::from_secs(10))) {
                crate::log!("heartbeat failed: {}", e.message);
            }
            busy.store(false, Ordering::SeqCst);
        });
    }

    /// One evaluation pass.
    pub fn tick(&mut self) {
        self.reload_if_changed();
        if !self.restored {
            self.restore();
        }
        let now = now_i();
        let host = self.host.sample();
        let Some(cfg) = self.cfg.clone() else {
            self.write_status(now, &[]);
            return;
        };
        let due: Vec<&Rule> = cfg.rules.iter().filter(|r| r.enabled && now - self.probes.get(&r.id).map_or(0, |p| p.last_run) >= r.interval_s - 2).collect();
        for r in &due {
            self.probes.entry(r.id.clone()).or_default();
        }
        // Probe in parallel (network checks can take seconds).
        let mut results: Vec<(String, Result<Vec<(String, Obs)>, String>)> = Vec::new();
        {
            let host = &host;
            let mut states: Vec<(&Rule, &mut ProbeState)> = Vec::new();
            let ids: HashSet<&str> = due.iter().map(|r| r.id.as_str()).collect();
            for (id, ps) in self.probes.iter_mut() {
                if ids.contains(id.as_str()) {
                    if let Some(r) = due.iter().find(|r| &r.id == id) {
                        states.push((r, ps));
                    }
                }
            }
            std::thread::scope(|s| {
                let hs: Vec<_> = states
                    .into_iter()
                    .map(|(r, ps)| {
                        s.spawn(move || {
                            ps.last_run = now;
                            (r.id.clone(), probe(r, ps, host, now, false))
                        })
                    })
                    .collect();
                for h in hs {
                    if let Ok(x) = h.join() {
                        results.push(x);
                    }
                }
            });
        }
        for (rid, res) in results {
            let Some(r) = cfg.rules.iter().find(|r| r.id == rid) else { continue };
            match res {
                Ok(obs) => {
                    let mut seen = HashSet::new();
                    let mut js = Vec::new();
                    for (subject, o) in obs {
                        js.push(obs_json(r, &subject, &o));
                        seen.insert(subject.clone());
                        if let Some(t) = self.engine.observe(r, &subject, o, now) {
                            self.apply(&cfg, r, t, now);
                        }
                    }
                    for t in self.engine.sweep(r, &seen, now) {
                        self.apply(&cfg, r, t, now);
                    }
                    if let Some(ps) = self.probes.get_mut(&rid) {
                        js.truncate(50);
                        ps.last_obs = js;
                        ps.last_error = None;
                    }
                }
                Err(e) => {
                    if let Some(ps) = self.probes.get_mut(&rid) {
                        ps.last_error = Some(e);
                    }
                }
            }
        }
        self.late_announce(&cfg, now);
        self.heartbeat(&cfg, now);
        self.last_eval = now;
        self.write_status(now, &cfg.rules);
    }

    fn write_status(&self, now: i64, rules: &[Rule]) {
        let rs: Vec<Value> = rules
            .iter()
            .map(|r| {
                let ps = self.probes.get(&r.id);
                let prefix = format!("{}|", r.id);
                let firing: Vec<&str> = self.open.keys().filter_map(|k| k.strip_prefix(&prefix)).collect();
                let pending = ps.map_or(false, |p| p.last_obs.iter().any(|o| self.engine.state(&key_of(&r.id, o["subject"].as_str().unwrap_or(""))) == "pending"));
                let state = if !r.enabled {
                    "disabled"
                } else if !firing.is_empty() {
                    "firing"
                } else if ps.and_then(|p| p.last_error.as_ref()).is_some() {
                    "error"
                } else if pending {
                    "pending"
                } else if ps.map_or(true, |p| p.last_run == 0) {
                    "waiting"
                } else {
                    "ok"
                };
                json!({
                    "id": r.id, "name": r.name, "kind": r.kind.name(), "severity": r.severity.name(), "state": state,
                    "firing_subjects": firing, "checked_at": ps.map(|p| p.last_run).filter(|t| *t > 0),
                    "observations": ps.map(|p| p.last_obs.clone()).unwrap_or_default(),
                    "error": ps.and_then(|p| p.last_error.clone()),
                    "muted": self.cfg.as_ref().map_or(false, |c| c.muted.contains(&r.id)),
                })
            })
            .collect();
        let v = json!({
            "ts": now, "pid": std::process::id(), "version": util::VERSION,
            "config_loaded": self.cfg.is_some(), "errors": self.errors, "warnings": self.warnings,
            "open_incidents": self.open.len(), "rules": rs,
        });
        let _ = util::write_atomic_simple(&status_path(), v.to_string().as_bytes());
    }
}

/// Started by `slashd daemon`: evaluates every 10 s (offset 5 s from sampling).
pub fn spawn_daemon_thread() {
    let _ = std::thread::Builder::new().name("sentinel".into()).stack_size(2 << 20).spawn(|| {
        let mut rt = Runtime::new();
        loop {
            let now_ms = util::now_ms();
            std::thread::sleep(Duration::from_millis(10_000 - (now_ms + 5_000) % 10_000));
            rt.tick();
        }
    });
}

// ---------------------------------------------------------------------------
// CLI and RPC

/// `slashd sentinel-check`: one dry-run evaluation pass, printed as JSON.
pub fn check_cli() -> i32 {
    let l = load_config();
    let Some(cfg) = l.config else {
        println!("{}", json!({"ok": false, "config_exists": l.exists, "errors": l.errors, "warnings": l.warnings}));
        return 1;
    };
    let mut hs = HostSampler::new();
    hs.sample();
    std::thread::sleep(Duration::from_millis(1000));
    let host = hs.sample();
    let now = now_i();
    let rules: Vec<Value> = std::thread::scope(|s| {
        let hs: Vec<_> = cfg
            .rules
            .iter()
            .map(|r| {
                let host = &host;
                s.spawn(move || {
                    if !r.enabled {
                        return json!({"id": r.id, "kind": r.kind.name(), "enabled": false});
                    }
                    let mut ps = ProbeState::default();
                    match probe(r, &mut ps, host, now, true) {
                        Ok(obs) => {
                            let os: Vec<Value> = obs.iter().map(|(s, o)| obs_json(r, s, o)).collect();
                            let bad = os.iter().any(|o| o["bad"] == true);
                            json!({"id": r.id, "name": r.name, "kind": r.kind.name(), "severity": r.severity.name(), "bad": bad, "would_fire_now": bad && r.for_s == 0, "for_minutes": r.for_s as f64 / 60.0, "observations": os})
                        }
                        Err(e) => json!({"id": r.id, "name": r.name, "kind": r.kind.name(), "error": e}),
                    }
                })
            })
            .collect();
        hs.into_iter().filter_map(|h| h.join().ok()).collect()
    });
    let out = json!({
        "ok": true, "ts": now, "server_id": cfg.server_id, "server_name": cfg.server_name,
        "warnings": l.warnings, "channels": cfg.channels.len(), "ai": {"enabled": cfg.ai.enabled, "provider": cfg.ai.provider.name(), "model": cfg.ai.model},
        "rules": rules,
    });
    println!("{}", serde_json::to_string_pretty(&out).unwrap_or_default());
    0
}

pub fn rpc_status(_ctx: &Ctx, _p: &Value) -> RpcResult<Reply> {
    let l = load_config();
    let st: Value = std::fs::read(status_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or(Value::Null);
    let running = crate::daemon::running_pid().is_some();
    let last = st["ts"].as_i64();
    let ai = l.config.as_ref().map(|c| {
        json!({"enabled": c.ai.enabled, "provider": c.ai.provider.name(), "model": c.ai.model, "base_url": c.ai.base_url,
               "key_present": c.ai.key().ok().flatten().is_some(), "key_file": c.ai.key_file.to_string_lossy()})
    });
    rpc::ok(json!({
        "running": running && last.map_or(false, |t| now_i() - t < 60),
        "daemon_running": running,
        "config": {
            "path": config_path().to_string_lossy(), "exists": l.exists, "loaded": l.config.is_some(),
            "errors": l.errors, "warnings": l.warnings,
            "rules": l.config.as_ref().map(|c| c.rules.len()), "channels": l.config.as_ref().map(|c| c.channels.len()),
            "ai": ai, "http_client": http::client(),
        },
        "daemon_config_errors": st.get("errors").cloned().unwrap_or(json!([])),
        "last_evaluation": last,
        "stale": running && last.map_or(true, |t| now_i() - t > 60),
        "open_incidents": st.get("open_incidents").cloned().unwrap_or(json!(0)),
        "rules": st.get("rules").cloned().unwrap_or(json!([])),
    }))
}

pub fn rpc_validate(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let v = p.get("config").ok_or_else(|| RpcError::invalid("missing 'config'"))?;
    let (cfg, errors, warnings) = parse_config(v);
    rpc::ok(json!({
        "ok": cfg.is_some(), "errors": errors, "warnings": warnings,
        "rules": cfg.as_ref().map(|c| c.rules.iter().map(|r| json!({"id": r.id, "name": r.name, "kind": r.kind.name()})).collect::<Vec<_>>()),
        "channels": cfg.as_ref().map(|c| c.channels.len()),
    }))
}

/// sentinel.test: a synthetic incident through the channels (+ optional AI).
pub fn rpc_test(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let cfg = match p.get("config") {
        Some(v) if v.is_object() => {
            let (c, errors, _) = parse_config(v);
            c.ok_or_else(|| RpcError::invalid("config has errors").with("errors", json!(errors)))?
        }
        _ => {
            let l = load_config();
            l.config.ok_or_else(|| RpcError::new("unavailable", if l.exists { "sentinel.json has errors" } else { "no sentinel.json" }).with("errors", json!(l.errors)))?
        }
    };
    let want_ai = util::p_bool(p, "ai").unwrap_or(false);
    let only: Option<Vec<String>> = p.get("channels").and_then(|c| c.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect());
    let send_channels = p.get("channels").map_or(true, |c| c.as_bool() != Some(false));
    let now = now_i();
    let id = incidents::new_id();
    let mut inc = json!({
        "id": id, "key": format!("test|{}", id), "rule_id": "sentinel-test", "rule_name": "Sentinel test", "kind": "test", "subject": "",
        "severity": "info", "title": "Sentinel test", "detail": format!("Synthetic test incident from the Slash sentinel on {}.", cfg.server_name),
        "value": "ok", "server_id": cfg.server_id, "server_name": cfg.server_name, "fired_at": now, "resolved_at": now,
        "acknowledged": true, "notified": send_channels, "events": 1, "test": true,
        "investigation": {"status": "skipped", "provider": cfg.ai.provider.name(), "model": cfg.ai.model, "rounds": 0, "error": null},
    });
    incidents::save(&mut inc)?;
    let mut ai_res = Value::Null;
    if want_ai {
        let inv = match run_investigation(&cfg, &id, &ctx.cancel, Some(2)) {
            Ok(i) => i["investigation"].clone(),
            Err(e) => json!({"status": "failed", "error": e.message}),
        };
        ai_res = json!({"ok": inv["status"] == "done", "provider": cfg.ai.provider.name(), "model": cfg.ai.model, "summary": inv["summary"], "error": inv["error"]});
    }
    let mut deliveries = Vec::new();
    if send_channels {
        let inc = incidents::load(&id).unwrap_or(inc);
        let mut m = message_for(&cfg, &inc, State::Test, true);
        m.title = channels::title_for(State::Test, Severity::Info, &cfg.server_name, "Sentinel test");
        m.dedup_key = format!("{}:test", cfg.server_id);
        for c in cfg.channels.iter().filter(|c| c.enabled && only.as_ref().map_or(true, |o| o.contains(&c.id))) {
            let mut d = channels::send(c, &m);
            if c.kind == "pagerduty" && d.ok {
                let mut r = m.clone();
                r.state = State::Resolved;
                d = channels::send(c, &r);
            }
            let mut j = d.to_json();
            j["name"] = json!(c.name);
            deliveries.push(j);
        }
        let ds = deliveries.clone();
        let _ = incidents::update(&id, |i| i["deliveries"] = json!(ds));
    }
    rpc::ok(json!({"incident": incidents::load(&id), "deliveries": deliveries, "ai": ai_res}))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(v: Value) -> Rule {
        let mut e = Vec::new();
        let r = parse_rule(&v, "r", &mut e);
        assert!(e.is_empty(), "{:?}", e);
        r.unwrap()
    }
    fn val(v: f64) -> Obs {
        Obs::Value { value: v, shown: format!("{}%", v), detail: format!("at {}%", v) }
    }
    fn fired(t: &Option<Tr>) -> bool {
        matches!(t, Some(Tr::Fire { .. }))
    }

    #[test]
    fn for_minutes_and_hysteresis() {
        let r = rule(json!({"id":"cpu","kind":"cpu","threshold":90,"for_minutes":5}));
        assert_eq!(r.clear_margin, 3.0);
        let mut e = Engine::default();
        assert!(e.observe(&r, "", val(95.0), 0).is_none());
        assert_eq!(e.state("cpu|"), "pending");
        assert!(e.observe(&r, "", val(96.0), 180).is_none());
        assert!(fired(&e.observe(&r, "", val(97.0), 300)));
        assert!(e.observe(&r, "", val(97.0), 310).is_none(), "fires once");
        // 88 is under the threshold but inside the 3-point band: still firing.
        assert!(e.observe(&r, "", val(88.0), 320).is_none());
        assert_eq!(e.state("cpu|"), "firing");
        assert!(matches!(e.observe(&r, "", val(86.9), 330), Some(Tr::Resolve { quiet: false, .. })));
        // A dip restarts the duration.
        let mut e = Engine::default();
        e.observe(&r, "", val(95.0), 0);
        e.observe(&r, "", val(50.0), 200);
        assert!(e.observe(&r, "", val(95.0), 300).is_none());
        assert!(fired(&e.observe(&r, "", val(95.0), 600)));
    }

    #[test]
    fn per_subject_dedupe_and_sweep() {
        let r = rule(json!({"id":"d","kind":"disk","mount":"*","threshold":85,"for_minutes":0}));
        let mut e = Engine::default();
        assert!(fired(&e.observe(&r, "/", val(90.0), 0)));
        assert!(fired(&e.observe(&r, "/var", val(91.0), 0)));
        assert!(e.observe(&r, "/", val(92.0), 10).is_none());
        // /var disappears (unmounted): resolved by the sweep.
        let seen: HashSet<String> = ["/".to_string()].into();
        let t = e.sweep(&r, &seen, 20);
        assert_eq!(t.len(), 1);
        assert!(matches!(&t[0], Tr::Resolve { subject, .. } if subject == "/var"));
        // Service: absent from the failed list means recovered.
        let s = rule(json!({"id":"svc","kind":"service_failed"}));
        assert!(fired(&e.observe(&s, "nginx.service", Obs::Bad { value: "failed".into(), detail: "x".into() }, 0)));
        let t = e.sweep(&s, &HashSet::new(), 30);
        assert!(matches!(&t[0], Tr::Resolve { quiet: false, .. }));
    }

    #[test]
    fn events_repeat_then_resolve_quietly() {
        let r = rule(json!({"id":"oom","kind":"oom","resolve_after_minutes":10}));
        let mut e = Engine::default();
        let ev = || Obs::Event { value: "oom".into(), detail: "killed java".into() };
        assert!(fired(&e.observe(&r, "", ev(), 0)));
        assert!(matches!(e.observe(&r, "", ev(), 60), Some(Tr::Repeat { .. })));
        assert!(e.sweep(&r, &HashSet::new(), 300).is_empty(), "events don't need to be re-observed");
        let t = e.sweep(&r, &HashSet::new(), 60 + 600);
        assert!(matches!(&t[0], Tr::Resolve { quiet: true, .. }));
        assert!(fired(&e.observe(&r, "", ev(), 700)), "a new event opens a new incident");
    }

    #[test]
    fn restore_does_not_refire() {
        let r = rule(json!({"id":"svc","kind":"service_failed"}));
        let mut e = Engine::default();
        e.restore("svc|nginx.service", false, 0);
        assert!(e.observe(&r, "nginx.service", Obs::Bad { value: "failed".into(), detail: String::new() }, 10).is_none());
        assert!(matches!(e.observe(&r, "nginx.service", Obs::Ok { value: "ok".into(), detail: String::new() }, 20), Some(Tr::Resolve { .. })));
    }

    #[test]
    fn config_validation() {
        let good = json!({
            "server_id": "srv1", "server_name": "web-1", "cooldown_minutes": 15,
            "rules": [
                {"id":"cpu","kind":"cpu","threshold":90,"severity":"critical"},
                {"id":"disk","kind":"disk","mount":"*","threshold":85},
                {"id":"site","kind":"http","url":"https://example.com/health","expect_status":200,"max_latency_ms":2000,"contains":"ok"},
                {"id":"db","kind":"tcp","host":"10.0.0.5","port":5432},
                {"id":"tls","kind":"cert","host":"example.com","days_left":14},
                {"id":"worker","kind":"process_absent","match":"sidekiq"},
                {"id":"5xx","kind":"log_pattern","source":{"kind":"file","path":"/var/log/nginx/error.log"},"regex":"upstream timed out","count":10,"window_minutes":5},
                {"id":"ctr","kind":"container","names":["api*"],"restart_count":3,"restart_window_minutes":10},
                {"id":"svc","kind":"service_failed","units":["nginx"]},
                {"id":"oom","kind":"oom"},{"id":"ip","kind":"login"},{"id":"cfg","kind":"config_change","paths":["/etc/nginx"]},
                {"id":"swap","kind":"swap","threshold":50},{"id":"ino","kind":"inodes","mount":"/","threshold":90},{"id":"load","kind":"load","threshold":150}
            ],
            "channels": [{"id":"c1","kind":"slack","url":"https://hooks.slack.com/services/x"}],
            "ai": {"enabled": false}
        });
        let (c, errs, _) = parse_config(&good);
        assert!(errs.is_empty(), "{:?}", errs);
        let c = c.unwrap();
        assert_eq!(c.rules.len(), 15);
        assert_eq!(c.cooldown_s, 900);
        assert_eq!(c.rules[0].for_s, 300);
        assert_eq!(c.rules[0].name, "CPU > 90%");
        assert_eq!(c.rules[4].port, 443);
        assert!(unit_matches(&c.rules[8].units, "nginx.service"));
        assert!(name_matches(&c.rules[7].names, "api-1"));
        assert!(!name_matches(&c.rules[7].names, "db"));

        let bad = json!({"rules": [
            {"id":"a","kind":"cpu"},
            {"id":"a b","kind":"memory","threshold":50},
            {"id":"h","kind":"http","url":"ftp://x"},
            {"id":"l","kind":"log_pattern","source":{"kind":"journal"},"regex":"("},
            {"id":"t","kind":"tcp","host":"-oProxyCommand=x","port":1},
            {"id":"x","kind":"nope"},
            {"id":"s","kind":"cpu","threshold":90,"severity":"panic"},
            {"id":"cpu2","kind":"cpu","threshold":90},{"id":"cpu2","kind":"cpu","threshold":91}
        ], "channels": [{"id":"p","kind":"pagerduty"}], "ai": {"provider":"x"}});
        let (c, errs, _) = parse_config(&bad);
        assert!(c.is_none());
        let paths: Vec<&str> = errs.iter().map(|e| e["path"].as_str().unwrap()).collect();
        for p in ["rules[0].threshold", "rules[1].id", "rules[2].url", "rules[3].regex", "rules[4].host", "rules[5].kind", "rules[6].severity", "rules[8].id", "channels[0].key", "ai"] {
            assert!(paths.contains(&p), "missing {} in {:?}", p, paths);
        }
    }

    #[test]
    fn cert_dates_and_logins() {
        assert_eq!(parse_cert_date("Feb 29 12:30:15 2024 GMT"), Some(1709209815));
        assert_eq!(parse_cert_date("Mar  1 00:00:00 2025 GMT"), Some(util::utc_to_unix(2025, 3, 1, 0, 0, 0)));
        assert!(parse_cert_date("garbage").is_none());
        assert_eq!(ip_of_login("SSH login: deploy from 10.1.2.3 (publickey)").as_deref(), Some("10.1.2.3"));
    }

    #[test]
    fn messages_include_diagnosis_and_dedup_key() {
        let (c, _, _) = parse_config(&json!({"server_id":"srv1","server_name":"web-1","rules":[],"channels":[]}));
        let c = c.unwrap();
        let inc = json!({"rule_id":"disk","rule_name":"Disk > 85%","subject":"/var","severity":"critical","detail":"Disk /var at 91%","value":"91%","fired_at":0,
            "investigation":{"status":"done","model":"claude-opus-5-5","summary":"Logs filled the disk","likely_cause":"debug logging","evidence":["12:00 deploy api"],"suggested_fix":{"description":"rotate logs","commands":["journalctl --vacuum-size=500M"],"risk":"low"},"confidence":0.9}});
        let m = message_for(&c, &inc, State::Firing, true);
        assert_eq!(m.title, "[CRITICAL] web-1: Disk > 85% (/var)");
        assert_eq!(m.dedup_key, "srv1:disk:/var");
        assert!(m.text.contains("AI diagnosis (claude-opus-5-5, confidence 90%)"));
        assert!(m.text.contains("$ journalctl --vacuum-size=500M"));
        let mut inc2 = inc.clone();
        inc2["subject"] = json!("");
        assert_eq!(message_for(&c, &inc2, State::Firing, false).dedup_key, "srv1:disk");
        inc2["investigation"] = json!({"status":"running"});
        assert!(message_for(&c, &inc2, State::Firing, true).text.contains("in progress"));
    }

    #[test]
    fn runtime_opens_and_resolves_incidents() {
        let _g = util::test_home();
        let _ = std::fs::remove_dir_all(incidents::dir());
        let (c, _, _) = parse_config(&json!({"server_id":"s","rules":[{"id":"svc","kind":"service_failed"}],"channels":[]}));
        let cfg = Arc::new(c.unwrap());
        let mut rt = Runtime::new();
        rt.restored = true;
        let r = cfg.rules[0].clone();
        let t = rt.engine.observe(&r, "nginx.service", Obs::Bad { value: "failed".into(), detail: "nginx.service entered the failed state".into() }, 100).unwrap();
        rt.apply(&cfg, &r, t, 100);
        let open = incidents::list(0, true, 10);
        assert_eq!(open.len(), 1);
        assert_eq!(open[0]["key"], "svc|nginx.service");
        assert_eq!(open[0]["notified"], false, "no channels");
        assert_eq!(open[0]["investigation"]["status"], "skipped");
        // A daemon restart restores the open incident instead of re-firing.
        let mut rt2 = Runtime::new();
        rt2.restore();
        assert!(rt2.engine.observe(&r, "nginx.service", Obs::Bad { value: "failed".into(), detail: String::new() }, 200).is_none());
        for t in rt2.engine.sweep(&r, &HashSet::new(), 300) {
            rt2.apply(&cfg, &r, t, 300);
        }
        assert!(incidents::list(0, true, 10).is_empty());
        let all = incidents::list(0, false, 10);
        assert_eq!(all[0]["resolved_at"], 300);
        let _ = std::fs::remove_dir_all(incidents::dir());
    }
}
