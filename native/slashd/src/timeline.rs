//! Merged change/event timeline for incident correlation.

use crate::drain;
use crate::metrics;
use crate::rpc::{self, Ctx, Reply};
use crate::store::Store;
use crate::track;
use crate::util::{self, RpcResult};
use crate::docker;
use serde_json::{json, Value};
use std::fs;
use std::io::Read;
use std::path::Path;
use std::time::Duration;

#[derive(Debug, Clone, PartialEq)]
pub struct Event {
    pub ts: i64,
    pub kind: &'static str,
    pub title: String,
    pub detail: String,
    pub source: String,
}

impl Event {
    fn new(ts: i64, kind: &'static str, title: impl Into<String>, detail: impl Into<String>, source: impl Into<String>) -> Event {
        Event { ts, kind, title: util::trunc_chars(&title.into(), 200), detail: util::trunc_chars(&detail.into(), 2000), source: source.into() }
    }
}

const PER_SOURCE_CAP: usize = 500;

// ---------------------------------------------------------------------------
// Store journal → config_change / slash

fn from_journal(since: i64, out: &mut Vec<Event>) {
    let st = Store::open_default();
    for e in st.entries() {
        if (e.ts as i64) < since {
            continue;
        }
        if e.op == "tracked" {
            if e.reason.as_deref() == Some("baseline") {
                continue;
            }
            let title = if e.sha256.is_none() { format!("{} deleted", e.path) } else { format!("{} changed", e.path) };
            let detail = json!({"version_id": e.version_id, "prev_sha256": e.prev_sha256, "sha256": e.sha256}).to_string();
            out.push(Event::new(e.ts as i64, "config_change", title, detail, "slashd:track"));
        } else {
            let verb = if e.op == "delete" { "Deleted" } else { "Edited" };
            let mut detail = e.reason.clone().unwrap_or_default();
            if let Some(u) = &e.user {
                detail = if detail.is_empty() { format!("by {}", u) } else { format!("{} (by {})", detail, u) };
            }
            out.push(Event::new(e.ts as i64, "slash", format!("{} {} via Slash", verb, e.path), detail, format!("slashd:{}", e.version_id)));
        }
    }
}

// ---------------------------------------------------------------------------
// Packages

fn read_maybe_gz(p: &Path) -> Option<String> {
    let f = fs::File::open(p).ok()?;
    let mut data = Vec::new();
    if p.extension().map_or(false, |e| e == "gz") {
        flate2::read::GzDecoder::new(f).take(64 << 20).read_to_end(&mut data).ok()?;
    } else {
        f.take(64 << 20).read_to_end(&mut data).ok()?;
    }
    Some(String::from_utf8_lossy(&data).into_owned())
}

/// Rotated variants newest-first: base, base.1, base.2.gz, …
fn rotated(base: &str) -> Vec<std::path::PathBuf> {
    let mut v = vec![std::path::PathBuf::from(base)];
    for i in 1..=4 {
        v.push(format!("{}.{}", base, i).into());
        v.push(format!("{}.{}.gz", base, i).into());
    }
    v.into_iter().filter(|p| p.exists()).collect()
}

/// /var/log/apt/history.log transactions.
pub fn parse_apt_history(s: &str, since: i64) -> Vec<Event> {
    let mut out = Vec::new();
    for block in s.split("\n\n") {
        let mut start = None;
        let mut cmd = String::new();
        let mut parts: Vec<(String, String)> = Vec::new();
        for line in block.lines() {
            if let Some((k, v)) = line.split_once(": ") {
                match k {
                    "Start-Date" => start = drain::extract_ts(&v.replace("  ", " ")).0,
                    "Commandline" => cmd = v.to_string(),
                    "Install" | "Upgrade" | "Remove" | "Purge" | "Downgrade" | "Reinstall" => parts.push((k.to_string(), v.to_string())),
                    _ => {}
                }
            }
        }
        let Some(ts) = start else { continue };
        if ts < since || parts.is_empty() {
            continue;
        }
        let mut names = Vec::new();
        let mut summary = Vec::new();
        for (k, v) in &parts {
            // "pkg:amd64 (1.0, 1.1), other:amd64 (2.0)" — split on "), "
            let pkgs: Vec<&str> = v.split("), ").collect();
            summary.push(format!("{} {}", k.to_lowercase(), pkgs.len()));
            for p in pkgs.iter().take(8) {
                names.push(p.split(|c| c == ':' || c == ' ').next().unwrap_or("").to_string());
            }
        }
        let title = format!("apt: {} ({})", summary.join(", "), util::trunc_chars(&names.join(" "), 120));
        out.push(Event::new(ts, "package", title, format!("{}\n{}", cmd, parts.iter().map(|(k, v)| format!("{}: {}", k, v)).collect::<Vec<_>>().join("\n")), "apt"));
    }
    out
}

/// dpkg.log lines ("2024-01-01 12:00:00 upgrade pkg:amd64 1.0 1.1"), grouped per minute.
pub fn parse_dpkg_log(s: &str, since: i64) -> Vec<Event> {
    let mut groups: std::collections::BTreeMap<i64, Vec<String>> = std::collections::BTreeMap::new();
    for line in s.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 4 || !matches!(f[2], "install" | "upgrade" | "remove" | "purge") {
            continue;
        }
        let Some(ts) = drain::extract_ts(line).0 else { continue };
        if ts < since {
            continue;
        }
        let ver = if f[2] == "upgrade" && f.len() >= 6 { format!(" {} → {}", f[4], f[5]) } else { String::new() };
        groups.entry(ts / 60 * 60).or_default().push(format!("{} {}{}", f[2], f[3].split(':').next().unwrap_or(f[3]), ver));
    }
    groups
        .into_iter()
        .map(|(ts, items)| Event::new(ts, "package", format!("dpkg: {} change{}", items.len(), if items.len() == 1 { "" } else { "s" }), items.join("\n"), "dpkg"))
        .collect()
}

/// dnf.rpm.log ("2024-01-01T12:00:00+0000 SUBDEBUG Upgrade: pkg") or yum.log ("Jan 01 12:00:00 Installed: pkg").
pub fn parse_rpm_log(s: &str, since: i64, source: &str) -> Vec<Event> {
    let mut groups: std::collections::BTreeMap<i64, Vec<String>> = std::collections::BTreeMap::new();
    for line in s.lines() {
        let (ts, rest) = drain::extract_ts(line);
        let Some(ts) = ts else { continue };
        if ts < since {
            continue;
        }
        let rest = rest.trim_start_matches("SUBDEBUG").trim_start_matches("INFO").trim();
        for k in ["Installed:", "Updated:", "Erased:", "Upgrade:", "Upgraded:", "Install:", "Erase:", "Downgrade:", "Reinstall:"] {
            if let Some(p) = rest.strip_prefix(k) {
                groups.entry(ts / 60 * 60).or_default().push(format!("{} {}", k.trim_end_matches(':').to_lowercase(), p.trim()));
                break;
            }
        }
    }
    groups
        .into_iter()
        .map(|(ts, items)| Event::new(ts, "package", format!("{}: {} change{}", source, items.len(), if items.len() == 1 { "" } else { "s" }), items.join("\n"), source.to_string()))
        .collect()
}

fn packages(since: i64, out: &mut Vec<Event>) {
    let mut found = false;
    for p in rotated("/var/log/apt/history.log") {
        if let Some(s) = read_maybe_gz(&p) {
            out.extend(parse_apt_history(&s, since));
            found = true;
        }
    }
    if !found {
        for p in rotated("/var/log/dpkg.log") {
            if let Some(s) = read_maybe_gz(&p) {
                out.extend(parse_dpkg_log(&s, since));
            }
        }
    }
    for (base, src) in [("/var/log/dnf.rpm.log", "dnf"), ("/var/log/yum.log", "yum")] {
        for p in rotated(base) {
            if let Some(s) = read_maybe_gz(&p) {
                out.extend(parse_rpm_log(&s, since, src));
            }
        }
    }
}

// ---------------------------------------------------------------------------
// journald: services, OOM, logins, boots

fn journal_json(args: &[&str], since: i64, cap: usize) -> Vec<Value> {
    if util::which("journalctl").is_none() {
        return Vec::new();
    }
    let since_arg = format!("--since=@{}", since);
    let n = format!("-n{}", cap);
    let mut a: Vec<&str> = vec!["--no-pager", "-q", "-ojson", &since_arg, &n];
    a.extend_from_slice(args);
    let Ok(o) = util::run_cmd("journalctl", &a, Duration::from_secs(20), 64 << 20) else { return Vec::new() };
    o.stdout.split(|&b| b == b'\n').filter_map(|l| serde_json::from_slice::<Value>(l).ok()).collect()
}

fn jmsg(v: &Value) -> Option<String> {
    match v.get("MESSAGE")? {
        Value::String(s) => Some(s.clone()),
        Value::Array(a) => Some(String::from_utf8_lossy(&a.iter().filter_map(|b| b.as_u64().map(|x| x as u8)).collect::<Vec<_>>()).into_owned()),
        _ => None,
    }
}

fn jts(v: &Value) -> Option<i64> {
    v.get("__REALTIME_TIMESTAMP")?.as_str()?.parse::<i64>().ok().map(|us| us / 1_000_000)
}

/// Classify a PID-1 message into a service event title.
pub fn classify_service_msg(msg: &str, unit: &str) -> Option<String> {
    let m = msg.trim();
    if unit.starts_with("session-") || unit.starts_with("user@") || unit.starts_with("user-runtime-dir@") || m.contains("Session ") || m.contains("User Manager") || m.contains("user-runtime-dir") {
        return None;
    }
    if unit.ends_with(".timer") || unit.ends_with(".mount") || unit.ends_with(".slice") || unit.ends_with(".scope") || unit.ends_with(".device") || unit.ends_with(".socket") {
        return None;
    }
    // Routine timer-driven units (apt-daily, logrotate, …) are noise unless they fail.
    let noisy = ["apt-daily", "man-db", "logrotate", "fstrim", "e2scrub", "systemd-tmpfiles", "motd-news", "phpsessionclean", "sysstat", "certbot", "dpkg-db-backup", "update-notifier"];
    let failed = m.contains("Failed") || m.contains("failed") || m.contains("Main process exited") || m.contains("core-dump") || m.contains("Scheduled restart job");
    if !failed && noisy.iter().any(|n| unit.starts_with(n)) {
        return None;
    }
    let u = if unit.is_empty() { "unit".to_string() } else { unit.to_string() };
    if m.contains("Scheduled restart job") {
        return Some(format!("{} restarting (crash loop?)", u));
    }
    if failed {
        return Some(format!("{} failed", u));
    }
    if m.starts_with("Started ") {
        return Some(format!("{} started", u));
    }
    if m.starts_with("Stopped ") {
        return Some(format!("{} stopped", u));
    }
    if m.starts_with("Reloaded ") {
        return Some(format!("{} reloaded", u));
    }
    if m.starts_with("Finished ") {
        return None;
    }
    None
}

fn services(since: i64, out: &mut Vec<Event>) {
    let mut n = 0;
    for v in journal_json(&["_PID=1"], since, 5000).iter().rev() {
        let Some(msg) = jmsg(v) else { continue };
        let Some(ts) = jts(v) else { continue };
        let unit = v.get("UNIT").and_then(|u| u.as_str()).unwrap_or("");
        if let Some(title) = classify_service_msg(&msg, unit) {
            out.push(Event::new(ts, "service", title, msg, "systemd"));
            n += 1;
            if n >= PER_SOURCE_CAP {
                break;
            }
        }
    }
    // Also user-scope units when running as non-root is not useful; skip.
}

pub fn parse_oom(msg: &str) -> Option<String> {
    // "Out of memory: Killed process 1234 (java) total-vm:..." / "Memory cgroup out of memory: Killed process …"
    let i = msg.find("Killed process ")?;
    let rest = &msg[i + "Killed process ".len()..];
    let pid = rest.split_whitespace().next().unwrap_or("");
    let name = rest.find('(').and_then(|a| rest[a + 1..].find(')').map(|b| &rest[a + 1..a + 1 + b])).unwrap_or("?");
    Some(format!("OOM killer killed {} (pid {})", name, pid))
}

fn ooms(since: i64, out: &mut Vec<Event>) {
    let mut found = false;
    for v in journal_json(&["-k"], since, 20000) {
        let Some(msg) = jmsg(&v) else { continue };
        if let (Some(title), Some(ts)) = (parse_oom(&msg), jts(&v)) {
            out.push(Event::new(ts, "oom", title, msg, "kernel"));
            found = true;
        }
    }
    if found || util::which("journalctl").is_some() {
        return;
    }
    // No journal: dmesg (timestamps relative to boot).
    let Ok(o) = util::run_cmd("dmesg", &[], Duration::from_secs(5), 8 << 20) else { return };
    let btime = metrics::parse_btime(&util::read_file_string("/proc/stat").unwrap_or_default()).unwrap_or(0) as i64;
    for line in String::from_utf8_lossy(&o.stdout).lines() {
        let Some(title) = parse_oom(line) else { continue };
        let rel = line.trim_start_matches('[').split(']').next().and_then(|t| t.trim().parse::<f64>().ok()).unwrap_or(0.0);
        let ts = btime + rel as i64;
        if ts >= since {
            out.push(Event::new(ts, "oom", title, line.to_string(), "dmesg"));
        }
    }
}

pub fn parse_login(msg: &str) -> Option<String> {
    // "Accepted publickey for root from 1.2.3.4 port 55555 ssh2: …"
    let rest = msg.strip_prefix("Accepted ")?;
    let mut it = rest.split_whitespace();
    let method = it.next()?;
    if it.next()? != "for" {
        return None;
    }
    let user = it.next()?;
    if it.next()? != "from" {
        return None;
    }
    let ip = it.next()?;
    Some(format!("SSH login: {} from {} ({})", user, ip, method))
}

fn logins(since: i64, out: &mut Vec<Event>) {
    let mut n = 0;
    let mut any = false;
    for v in journal_json(&["SYSLOG_FACILITY=10", "SYSLOG_FACILITY=4"], since, 5000).iter().rev() {
        any = true;
        let (Some(msg), Some(ts)) = (jmsg(v), jts(v)) else { continue };
        if let Some(t) = parse_login(&msg) {
            out.push(Event::new(ts, "login", t, msg, "sshd"));
            n += 1;
            if n >= 200 {
                break;
            }
        }
    }
    if any {
        return;
    }
    for p in ["/var/log/auth.log", "/var/log/secure"] {
        let Some(s) = util::read_file_string(p) else { continue };
        for line in s.lines().rev() {
            let (ts, rest) = drain::extract_ts(line);
            let Some(ts) = ts else { continue };
            if ts < since {
                break;
            }
            let msg = drain::strip_syslog_prefix(rest);
            if let Some(t) = msg.split_once(": ").and_then(|(_, m)| parse_login(m)) {
                out.push(Event::new(ts, "login", t, msg.clone(), "auth.log"));
                n += 1;
                if n >= 200 {
                    break;
                }
            }
        }
    }
}

/// `journalctl --list-boots` lines → boot start times.
pub fn parse_list_boots(s: &str) -> Vec<i64> {
    let mut v = Vec::new();
    for line in s.lines() {
        // " -1 4f1c…  Mon 2024-01-01 12:00:00 UTC—Mon 2024-01-01 13:00:00 UTC"
        let toks: Vec<&str> = line.split_whitespace().collect();
        for (i, t) in toks.iter().enumerate() {
            if t.len() == 10 && t.as_bytes()[4] == b'-' && t.as_bytes()[7] == b'-' {
                if let Some(time) = toks.get(i + 1) {
                    let time = &time[..time.len().min(8)];
                    let tz = toks.get(i + 2).map(|z| z.split('—').next().unwrap_or("")).unwrap_or("");
                    let stamp = format!("{}T{}", t, time);
                    let ts = if tz == "UTC" { drain::extract_ts(&format!("{}Z", stamp)).0 } else { drain::extract_ts(&stamp).0 };
                    if let Some(ts) = ts {
                        v.push(ts);
                    }
                }
                break;
            }
        }
    }
    v
}

fn reboots(since: i64, out: &mut Vec<Event>) {
    let mut boots: Vec<i64> = Vec::new();
    if let Some(b) = metrics::parse_btime(&util::read_file_string("/proc/stat").unwrap_or_default()) {
        boots.push(b as i64);
    }
    if let Ok(o) = util::run_cmd("journalctl", &["--list-boots", "--no-pager", "-q"], Duration::from_secs(10), 1 << 20) {
        boots.extend(parse_list_boots(&String::from_utf8_lossy(&o.stdout)));
    }
    boots.sort();
    boots.dedup_by(|a, b| (*a - *b).abs() < 120);
    for b in boots {
        if b >= since {
            out.push(Event::new(b, "reboot", "System booted", "", "kernel"));
        }
    }
}

// ---------------------------------------------------------------------------
// Containers

fn containers(since: i64, out: &mut Vec<Event>) {
    let now = util::now_s();
    let filters = docker::qenc(r#"{"type":["container"]}"#);
    let path = format!("/events?since={}&until={}&filters={}", since, now, filters);
    let mut got_api = false;
    if let Ok(resp) = docker::get(&path, Some(Duration::from_secs(3))) {
        if resp.status < 300 {
            got_api = true;
            let mut data = Vec::new();
            let _ = resp.body.take(16 << 20).read_to_end(&mut data);
            // Events are concatenated JSON objects (one per line, usually).
            let mut n = 0;
            for v in serde_json::Deserializer::from_slice(&data).into_iter::<Value>().flatten() {
                let action = v.get("Action").or_else(|| v.get("status")).and_then(|a| a.as_str()).unwrap_or("");
                let ts = v.get("time").and_then(|t| t.as_i64()).unwrap_or(0);
                let attrs = v.pointer("/Actor/Attributes");
                let name = attrs.and_then(|a| a.get("name")).and_then(|x| x.as_str()).unwrap_or("?");
                let image = attrs.and_then(|a| a.get("image")).and_then(|x| x.as_str()).unwrap_or("");
                let title = match action {
                    "create" => format!("container {} created ({})", name, image),
                    "start" => format!("container {} started", name),
                    "restart" => format!("container {} restarted", name),
                    "stop" => format!("container {} stopped", name),
                    "kill" => continue, // followed by die
                    "die" => {
                        let code = attrs.and_then(|a| a.get("exitCode")).and_then(|x| x.as_str()).unwrap_or("?");
                        format!("container {} died (exit {})", name, code)
                    }
                    "oom" => format!("container {} hit its memory limit (OOM)", name),
                    "destroy" => format!("container {} removed", name),
                    a if a.starts_with("health_status") => {
                        if a.ends_with("unhealthy") {
                            format!("container {} unhealthy", name)
                        } else {
                            continue;
                        }
                    }
                    _ => continue,
                };
                let kind = if action == "oom" { "oom" } else { "container" };
                out.push(Event::new(ts, kind, title, image.to_string(), "docker"));
                n += 1;
                if n >= PER_SOURCE_CAP {
                    break;
                }
            }
        }
    }
    if !got_api {
        return;
    }
    // Fallback-ish complement: start times of running containers (events may have been GC'd).
    for c in metrics::containers_cached().iter() {
        if let Some(s) = c.started_at {
            if s >= since && !out.iter().any(|e| e.kind == "container" && (e.ts - s).abs() <= 2 && e.title.contains(&c.name)) {
                out.push(Event::new(s, "container", format!("container {} started", c.name), c.image.clone(), "docker"));
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Deploys (tracked git repos)

fn deploys(since: i64, out: &mut Vec<Event>) {
    let cfg = track::load_config();
    let mut seen = std::collections::HashSet::new();
    for p in &cfg.paths {
        let repo = Path::new(p);
        if !track::is_repo(repo) {
            continue;
        }
        for e in track::reflog(repo, 200) {
            if e.ts < since || e.old == e.new {
                continue;
            }
            seen.insert(e.new.clone());
            let short = e.new.get(..8).unwrap_or(&e.new);
            let subject = e.message.clone();
            out.push(Event::new(e.ts, "deploy", format!("{} → {}", repo.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(), short), format!("{}\n{}", subject, p), p.clone()));
        }
    }
    for d in track::load_deploys() {
        if (d.ts as i64) < since || seen.contains(&d.sha) {
            continue;
        }
        let short = d.sha.get(..8).unwrap_or(&d.sha);
        let name = Path::new(&d.repo).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        out.push(Event::new(d.ts as i64, "deploy", format!("{} → {}", name, short), format!("{}\n{}", d.subject, d.repo), d.repo.clone()));
    }
}

// ---------------------------------------------------------------------------

pub fn collect(since: i64, kinds: Option<&[String]>) -> Vec<Event> {
    let want = |k: &str| kinds.map_or(true, |ks| ks.iter().any(|x| x == k));
    let mut handles: Vec<std::thread::JoinHandle<Vec<Event>>> = Vec::new();
    type F = fn(i64, &mut Vec<Event>);
    let sources: Vec<(&[&str], F)> = vec![
        (&["config_change", "slash"], from_journal as F),
        (&["package"], packages),
        (&["service"], services),
        (&["oom"], ooms),
        (&["login"], logins),
        (&["reboot"], reboots),
        (&["container", "oom"], containers),
        (&["deploy"], deploys),
    ];
    for (ks, f) in sources {
        if ks.iter().any(|k| want(k)) {
            handles.push(std::thread::spawn(move || {
                let mut v = Vec::new();
                f(since, &mut v);
                v
            }));
        }
    }
    let mut all: Vec<Event> = handles.into_iter().flat_map(|h| h.join().unwrap_or_default()).filter(|e| want(e.kind)).collect();
    all.sort_by(|a, b| a.ts.cmp(&b.ts).then(a.kind.cmp(b.kind)));
    all.dedup();
    all
}

pub fn rpc_timeline(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let minutes = util::p_u64(p, "since_minutes").unwrap_or(1440).clamp(1, 60 * 24 * 90) as i64;
    let since = util::now_s() as i64 - minutes * 60;
    let kinds: Option<Vec<String>> = p.get("kinds").and_then(|k| k.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect());
    let limit = util::p_u64(p, "limit").unwrap_or(2000).clamp(1, 10000) as usize;
    let mut events = collect(since, kinds.as_deref());
    let truncated = events.len() > limit;
    if truncated {
        events = events.split_off(events.len() - limit); // keep the most recent
    }
    let v: Vec<Value> = events.iter().map(|e| json!({"ts": e.ts, "kind": e.kind, "title": e.title, "detail": e.detail, "source": e.source})).collect();
    rpc::ok(json!({"events": v, "since": since, "truncated": truncated}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apt_history() {
        let s = "\nStart-Date: 2024-02-29  12:30:15\nCommandline: apt-get upgrade -y\nUpgrade: nginx:amd64 (1.18.0-6, 1.18.0-7), openssl:amd64 (3.0.2, 3.0.3)\nEnd-Date: 2024-02-29  12:31:00\n\nStart-Date: 2020-01-01  00:00:00\nInstall: old:amd64 (1)\nEnd-Date: 2020-01-01  00:00:01\n";
        let ev = parse_apt_history(s, 1_600_000_000);
        assert_eq!(ev.len(), 1);
        assert!(ev[0].title.contains("upgrade 2"), "{}", ev[0].title);
        assert!(ev[0].title.contains("nginx"));
        assert!(ev[0].detail.contains("apt-get upgrade"));
    }

    #[test]
    fn dpkg_and_rpm() {
        let s = "2024-02-29 12:30:15 startup archives unpack\n2024-02-29 12:30:16 upgrade nginx:amd64 1.0 1.1\n2024-02-29 12:30:17 status installed nginx:amd64 1.1\n2024-02-29 12:30:20 install curl:amd64 <none> 7.0\n";
        let ev = parse_dpkg_log(s, 0);
        assert_eq!(ev.len(), 1);
        assert!(ev[0].detail.contains("upgrade nginx 1.0 → 1.1"));
        assert!(ev[0].title.contains("2 changes"));
        let r = parse_rpm_log("2024-02-29T12:30:15+0000 SUBDEBUG Upgrade: nginx-1.20-1.x86_64\n2024-02-29T12:30:16+0000 SUBDEBUG Upgraded: nginx-1.19-1.x86_64\n", 0, "dnf");
        assert_eq!(r.len(), 1);
        assert!(r[0].detail.contains("upgrade nginx-1.20"));
    }

    #[test]
    fn service_classification() {
        assert_eq!(classify_service_msg("Started nginx.service - A high performance web server.", "nginx.service").unwrap(), "nginx.service started");
        assert_eq!(classify_service_msg("nginx.service: Main process exited, code=exited, status=1/FAILURE", "nginx.service").unwrap(), "nginx.service failed");
        assert_eq!(classify_service_msg("app.service: Scheduled restart job, restart counter is at 5.", "app.service").unwrap(), "app.service restarting (crash loop?)");
        assert!(classify_service_msg("Started Session 5 of User root.", "session-5.scope").is_none());
        assert!(classify_service_msg("Started Daily apt download activities.", "apt-daily.service").is_none());
        assert!(classify_service_msg("Starting nginx...", "nginx.service").is_none());
    }

    #[test]
    fn oom_login_boots() {
        assert_eq!(parse_oom("Out of memory: Killed process 4242 (java) total-vm:123kB").unwrap(), "OOM killer killed java (pid 4242)");
        assert!(parse_oom("all fine").is_none());
        assert_eq!(parse_login("Accepted publickey for deploy from 10.1.2.3 port 5555 ssh2: ED25519 SHA256:x").unwrap(), "SSH login: deploy from 10.1.2.3 (publickey)");
        let b = parse_list_boots(" -1 6a5f2c1e4d2b4f0c9e1d6f8a7b3c2d1e Thu 2024-02-29 12:30:15 UTC—Thu 2024-02-29 13:00:00 UTC\n  0 7b6f Thu 2024-02-29 13:01:00 UTC—Thu 2024-02-29 14:00:00 UTC\n");
        assert_eq!(b, vec![1709209815, 1709211660]);
    }
}
