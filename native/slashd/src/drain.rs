//! Log template mining (Drain: fixed-depth prefix tree + token similarity),
//! plus timestamp / level extraction for common log formats.

use crate::util;
use regex::Regex;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::OnceLock;

pub const WILDCARD: &str = "<*>";

// ---------------------------------------------------------------------------
// Timestamps

fn num(s: &str) -> Option<u32> {
    s.parse().ok()
}

/// Parse ASCII digits from a byte slice (never panics on UTF-8 boundaries).
fn dnum(b: &[u8]) -> Option<u32> {
    if b.is_empty() || !b.iter().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let mut v = 0u32;
    for c in b {
        v = v.checked_mul(10)?.checked_add((c - b'0') as u32)?;
    }
    Some(v)
}

/// Extract a leading timestamp. Returns (unix seconds, rest of line).
pub fn extract_ts(line: &str) -> (Option<i64>, &str) {
    let l = line.trim_start();
    let lb = l.strip_prefix('[').unwrap_or(l);
    let b = lb.as_bytes();
    // ISO-8601 / RFC 3339 / "YYYY-MM-DD HH:MM:SS"
    if b.len() >= 19 && b[4] == b'-' && b[7] == b'-' && (b[10] == b'T' || b[10] == b' ') && b[13] == b':' && b[16] == b':' && b[..4].iter().all(|c| c.is_ascii_digit()) {
        let (y, mo, d, h, mi, s) = match (dnum(&b[0..4]), dnum(&b[5..7]), dnum(&b[8..10]), dnum(&b[11..13]), dnum(&b[14..16]), dnum(&b[17..19])) {
            (Some(y), Some(mo), Some(d), Some(h), Some(mi), Some(s)) => (y as i64, mo, d, h, mi, s),
            _ => return (None, line),
        };
        let mut i = 19;
        if i < b.len() && (b[i] == b'.' || b[i] == b',') {
            i += 1;
            while i < b.len() && b[i].is_ascii_digit() {
                i += 1;
            }
        }
        let mut ts = None;
        if i < b.len() && (b[i] == b'Z' || b[i] == b'z') {
            ts = Some(util::utc_to_unix(y, mo, d, h, mi, s));
            i += 1;
        } else if i < b.len() && (b[i] == b'+' || b[i] == b'-') && i + 3 <= b.len() && b[i + 1].is_ascii_digit() && b[i + 2].is_ascii_digit() {
            let sign = if b[i] == b'+' { 1 } else { -1 };
            let oh = dnum(&b[i + 1..i + 3]).unwrap_or(0) as i64;
            let mut j = i + 3;
            if j < b.len() && b[j] == b':' {
                j += 1;
            }
            let mut om = 0i64;
            if j + 2 <= b.len() && b[j].is_ascii_digit() && b[j + 1].is_ascii_digit() {
                om = dnum(&b[j..j + 2]).unwrap_or(0) as i64;
                j += 2;
            }
            ts = Some(util::utc_to_unix(y, mo, d, h, mi, s) - sign * (oh * 3600 + om * 60));
            i = j;
        }
        let ts = ts.unwrap_or_else(|| util::local_to_unix(y, mo, d, h, mi, s));
        let mut rest = &lb[i..];
        rest = rest.strip_prefix(']').unwrap_or(rest);
        return (Some(ts), rest.trim_start());
    }
    // Syslog: "Jan  2 15:04:05 "
    if b.len() >= 15 && b[3] == b' ' && b[9] == b':' && b[12] == b':' {
        if let Some(mo) = util::month_from_abbr(&lb[..3]) {
            let d = if b[4] == b' ' { dnum(&b[5..6]) } else { dnum(&b[4..6]) };
            let (h, mi, s) = (dnum(&b[7..9]), dnum(&b[10..12]), dnum(&b[13..15]));
            if let (Some(d), Some(h), Some(mi), Some(s)) = (d, h, mi, s) {
                let (cy, cm) = util::local_year_month();
                let y = if mo > cm + 1 { cy - 1 } else { cy };
                return (Some(util::local_to_unix(y, mo, d, h, mi, s)), lb.get(15..).unwrap_or("").trim_start());
            }
        }
    }
    // Common log format anywhere in the first 120 bytes: [10/Oct/2000:13:55:36 -0700]
    static CLF: OnceLock<Regex> = OnceLock::new();
    let clf = CLF.get_or_init(|| Regex::new(r"\[(\d{2})/([A-Za-z]{3})/(\d{4}):(\d{2}):(\d{2}):(\d{2}) ([+-])(\d{2})(\d{2})\]").unwrap());
    let mut cut = line.len().min(120);
    while !line.is_char_boundary(cut) {
        cut -= 1;
    }
    let head = &line[..cut];
    if let Some(c) = clf.captures(head) {
        let g = |i: usize| c.get(i).unwrap().as_str();
        if let (Some(mo), Some(d), Some(y), Some(h), Some(mi), Some(s)) = (util::month_from_abbr(g(2)), num(g(1)), num(g(3)), num(g(4)), num(g(5)), num(g(6))) {
            let off = (num(g(8)).unwrap_or(0) as i64) * 3600 + (num(g(9)).unwrap_or(0) as i64) * 60;
            let base = util::utc_to_unix(y as i64, mo, d, h, mi, s);
            let ts = if g(7) == "+" { base - off } else { base + off };
            return (Some(ts), line);
        }
    }
    (None, line)
}

/// Strip a syslog/journal "host ident[pid]: " prefix, keeping "ident: ".
pub fn strip_syslog_prefix(rest: &str) -> String {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| Regex::new(r"^\S+ ([^\s:\[\]]+)(?:\[\d+\])?: ").unwrap());
    match re.captures(rest) {
        Some(c) => format!("{}: {}", c.get(1).unwrap().as_str(), &rest[c.get(0).unwrap().end()..]),
        None => rest.to_string(),
    }
}

// ---------------------------------------------------------------------------
// Levels

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub enum Level {
    Error = 0,
    Warn = 1,
    Info = 2,
    Unknown = 3,
}

impl Level {
    pub fn as_str(&self) -> &'static str {
        match self {
            Level::Error => "error",
            Level::Warn => "warn",
            Level::Info => "info",
            Level::Unknown => "unknown",
        }
    }
    /// syslog priority 0..7
    pub fn from_priority(p: u32) -> Level {
        match p {
            0..=3 => Level::Error,
            4 => Level::Warn,
            5..=7 => Level::Info,
            _ => Level::Unknown,
        }
    }
}

pub fn guess_level(line: &str) -> Level {
    static STATUS: OnceLock<Regex> = OnceLock::new();
    let mut best = Level::Unknown;
    for w in line.split(|c: char| !c.is_ascii_alphanumeric()) {
        if w.is_empty() || w.len() > 12 {
            continue;
        }
        let lw = w.to_ascii_lowercase();
        let l = match lw.as_str() {
            "error" | "err" | "fatal" | "panic" | "exception" | "failed" | "failure" | "critical" | "crit" | "emerg" | "emergency" | "alert" | "traceback" | "segfault" | "oom" | "unhandled" | "crash" | "crashed" | "killed" | "refused" | "denied" | "abort" | "aborted" | "e" => {
                if lw == "e" && w != "E" {
                    continue;
                }
                Level::Error
            }
            "warn" | "warning" | "warnings" | "deprecated" | "retry" | "retrying" | "timeout" | "slow" | "w" => {
                if lw == "w" && w != "W" {
                    continue;
                }
                Level::Warn
            }
            "info" | "notice" | "debug" | "trace" | "i" | "d" => {
                if (lw == "i" && w != "I") || (lw == "d" && w != "D") {
                    continue;
                }
                Level::Info
            }
            _ => continue,
        };
        if l < best {
            best = l;
            if best == Level::Error {
                return best;
            }
        }
    }
    // HTTP access logs: "GET /x HTTP/1.1" 502 …
    let re = STATUS.get_or_init(|| Regex::new(r#"HTTP/[\d.]+" ([1-5])\d\d "#).unwrap());
    if let Some(c) = re.captures(line) {
        let l = match c.get(1).unwrap().as_str() {
            "5" => Level::Error,
            "4" => Level::Warn,
            _ => Level::Info,
        };
        if l < best {
            best = l;
        }
    }
    best
}

// ---------------------------------------------------------------------------
// Masking / tokenising

pub fn mask(msg: &str) -> String {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(concat!(
            r#""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'"#,                                   // quoted strings
            r"|\b[a-zA-Z][a-zA-Z0-9+.\-]*://\S+",                                      // URLs
            r"|\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b", // UUIDs
            r"|\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b",                                  // IPv4[:port]
            r"|\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b",                        // IPv6-ish
            r"|(?:/[\w.\-@%+~=]+){2,}/?",                                              // paths
            r"|\b0x[0-9a-fA-F]+\b",                                                    // hex literals
            r"|\b[0-9a-f]{8,}\b",                                                      // hashes / ids
            r"|\b\d+(?:[.:,]\d+)*(?:[a-zA-Z]{1,3})?\b",                                // numbers (+units)
        ))
        .unwrap()
    });
    re.replace_all(msg, WILDCARD).into_owned()
}

pub fn tokenize(masked: &str) -> Vec<String> {
    let mut toks: Vec<String> = Vec::new();
    for t in masked.split_whitespace().take(120) {
        // Collapse tokens that are only wildcards and punctuation ("<*>:<*>", "[<*>]").
        let only_wild = t.contains(WILDCARD) && t.replace(WILDCARD, "").chars().all(|c| !c.is_alphanumeric());
        let t = if only_wild && t.len() > WILDCARD.len() { WILDCARD } else { t };
        if t == WILDCARD && toks.last().map(|l| l == WILDCARD).unwrap_or(false) {
            continue; // merge runs of wildcards
        }
        toks.push(t.to_string());
    }
    toks
}

fn has_digit_or_wild(t: &str) -> bool {
    t.contains(WILDCARD) || t.bytes().any(|c| c.is_ascii_digit())
}

// ---------------------------------------------------------------------------
// Drain

pub struct Cluster {
    pub template: Vec<String>,
    pub count: u64,
    pub first_ts: Option<i64>,
    pub last_ts: Option<i64>,
    pub sample: String,
    pub level: Level,
}

#[derive(Default)]
struct Node {
    children: HashMap<String, Node>,
    clusters: Vec<usize>,
}

pub struct Drain {
    depth: usize,
    sim_threshold: f64,
    max_children: usize,
    root: HashMap<usize, Node>,
    pub clusters: Vec<Cluster>,
    pub total: u64,
}

impl Default for Drain {
    fn default() -> Self {
        Drain::new(4, 0.5, 100)
    }
}

impl Drain {
    pub fn new(depth: usize, sim_threshold: f64, max_children: usize) -> Drain {
        Drain { depth: depth.max(3), sim_threshold, max_children, root: HashMap::new(), clusters: Vec::new(), total: 0 }
    }

    fn similarity(template: &[String], toks: &[String]) -> (f64, usize) {
        let mut same = 0;
        let mut params = 0;
        for (a, b) in template.iter().zip(toks) {
            if a == WILDCARD {
                params += 1;
                continue;
            }
            if a == b {
                same += 1;
            }
        }
        (same as f64 / template.len().max(1) as f64, params)
    }

    /// Add a message (already timestamp-stripped). Returns the cluster index.
    pub fn add(&mut self, msg: &str, ts: Option<i64>, level: Level, raw: &str) -> usize {
        self.total += 1;
        let toks = tokenize(&mask(msg));
        let toks = if toks.is_empty() { vec![String::new()] } else { toks };
        let n = toks.len();
        let max_depth = self.depth - 2;
        let max_children = self.max_children;
        let mut node = self.root.entry(n).or_default();
        for (i, t) in toks.iter().enumerate() {
            if i >= max_depth {
                break;
            }
            let key = if has_digit_or_wild(t) { WILDCARD.to_string() } else { t.clone() };
            let key = if node.children.contains_key(&key) || node.children.len() < max_children { key } else { WILDCARD.to_string() };
            node = node.children.entry(key).or_default();
        }
        // Best match in the leaf.
        let mut best: Option<(usize, f64, usize)> = None;
        for &ci in &node.clusters {
            let (sim, params) = Self::similarity(&self.clusters[ci].template, &toks);
            if best.map_or(true, |(_, bs, bp)| sim > bs || (sim == bs && params > bp)) {
                best = Some((ci, sim, params));
            }
        }
        let idx = match best {
            Some((ci, sim, _)) if sim >= self.sim_threshold => {
                let c = &mut self.clusters[ci];
                for (a, b) in c.template.iter_mut().zip(&toks) {
                    if a != b && a != WILDCARD {
                        *a = WILDCARD.to_string();
                    }
                }
                ci
            }
            _ => {
                self.clusters.push(Cluster {
                    template: toks,
                    count: 0,
                    first_ts: None,
                    last_ts: None,
                    sample: util::trunc_chars(raw, 500),
                    level: Level::Unknown,
                });
                let ci = self.clusters.len() - 1;
                node.clusters.push(ci);
                ci
            }
        };
        let c = &mut self.clusters[idx];
        c.count += 1;
        if let Some(t) = ts {
            c.first_ts = Some(c.first_ts.map_or(t, |f| f.min(t)));
            c.last_ts = Some(c.last_ts.map_or(t, |l| l.max(t)));
        }
        if level < c.level {
            c.level = level;
            if level == Level::Error {
                c.sample = util::trunc_chars(raw, 500);
            }
        }
        idx
    }

    /// Clusters sorted: errors first, then by count (desc).
    pub fn results(&self, limit: usize) -> Vec<Value> {
        let mut idx: Vec<usize> = (0..self.clusters.len()).collect();
        idx.sort_by(|&a, &b| {
            let (ca, cb) = (&self.clusters[a], &self.clusters[b]);
            let ea = ca.level != Level::Error;
            let eb = cb.level != Level::Error;
            ea.cmp(&eb).then(cb.count.cmp(&ca.count)).then(ca.level.cmp(&cb.level))
        });
        idx.into_iter()
            .take(limit)
            .map(|i| {
                let c = &self.clusters[i];
                json!({
                    "template": c.template.join(" "),
                    "count": c.count,
                    "first_ts": c.first_ts,
                    "last_ts": c.last_ts,
                    "sample": c.sample,
                    "level": c.level.as_str(),
                    "pct": if self.total > 0 { ((c.count as f64 / self.total as f64) * 1000.0).round() / 10.0 } else { 0.0 },
                })
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timestamps() {
        let (ts, rest) = extract_ts("2024-02-29T12:30:15.123Z GET /x");
        assert_eq!(ts, Some(1709209815));
        assert_eq!(rest, "GET /x");
        let (ts, rest) = extract_ts("2024-02-29T14:30:15+0200 host nginx[12]: hi");
        assert_eq!(ts, Some(1709209815));
        assert_eq!(strip_syslog_prefix(rest), "nginx: hi");
        let (ts, _) = extract_ts("[2024-02-29T14:30:15+02:00] x");
        assert_eq!(ts, Some(1709209815));
        let (ts, rest) = extract_ts("Feb 29 12:30:15 web sshd[99]: Accepted publickey");
        assert!(ts.is_some());
        assert_eq!(strip_syslog_prefix(rest), "sshd: Accepted publickey");
        let (ts, _) = extract_ts(r#"1.2.3.4 - - [29/Feb/2024:14:30:15 +0200] "GET / HTTP/1.1" 200 12"#);
        assert_eq!(ts, Some(1709209815));
        let (ts, rest) = extract_ts("no timestamp here");
        assert!(ts.is_none());
        assert_eq!(rest, "no timestamp here");
        // Local-time ISO without zone still parses.
        assert!(extract_ts("2024-02-29 12:30:15,123 INFO x").0.is_some());
    }

    #[test]
    fn levels() {
        assert_eq!(guess_level("level=error msg=boom"), Level::Error);
        assert_eq!(guess_level("[WARN] disk almost full"), Level::Warn);
        assert_eq!(guess_level("INFO started"), Level::Info);
        assert_eq!(guess_level("hello world"), Level::Unknown);
        assert_eq!(guess_level(r#"1.2.3.4 - - [x] "GET / HTTP/1.1" 502 12 "-""#), Level::Error);
        assert_eq!(guess_level(r#"1.2.3.4 - - [x] "GET / HTTP/1.1" 404 12 "-""#), Level::Warn);
        assert_eq!(guess_level("errors=0 all good"), Level::Unknown);
    }

    #[test]
    fn masking() {
        assert_eq!(mask("user 42 logged in from 10.0.0.1:5432"), "user <*> logged in from <*>");
        assert_eq!(mask(r#"open "/tmp/a b" failed"#), "open <*> failed");
        assert_eq!(mask("req 550e8400-e29b-41d4-a716-446655440000 done"), "req <*> done");
        assert_eq!(mask("file /var/log/app.log rotated"), "file <*> rotated");
        assert_eq!(mask("took 12.5ms id=deadbeef01"), "took <*> id=<*>");
        assert_eq!(tokenize("a <*>:<*> [<*>] <*> b"), vec!["a", "<*>", "b"]);
    }

    #[test]
    fn drain_clusters() {
        let mut d = Drain::default();
        for i in 0..50 {
            d.add(&format!("Connection from 10.0.0.{} port {} closed", i, 1000 + i), Some(100 + i as i64), Level::Info, "raw");
        }
        for i in 0..5 {
            d.add(&format!("ERROR failed to open database db{}: timeout after {}s", i, i * 3), Some(200 + i as i64), guess_level("ERROR failed"), "raw err");
        }
        d.add("Server started", None, Level::Info, "Server started");
        d.add("Server stopped", None, Level::Info, "Server stopped");
        let r = d.results(10);
        assert_eq!(d.total, 57);
        // Errors first even though they're less frequent.
        assert_eq!(r[0]["level"], "error");
        assert_eq!(r[0]["count"], 5);
        assert_eq!(r[0]["first_ts"], 200);
        assert_eq!(r[0]["last_ts"], 204);
        assert_eq!(r[1]["template"], "Connection from <*> port <*> closed");
        assert_eq!(r[1]["count"], 50);
        // Drain keys the tree on leading tokens, so these stay distinct templates.
        assert_eq!(r.len(), 4);
        // Same leading tokens + ≥50% similar → merged.
        let mut d = Drain::default();
        d.add("session opened for alice by sshd", None, Level::Info, "");
        d.add("session opened for bob by sshd", None, Level::Info, "");
        d.add("session opened for carol by cron", None, Level::Info, "");
        let r = d.results(10);
        assert_eq!(r.len(), 1);
        assert_eq!(r[0]["template"], "session opened for <*> by <*>");
    }
}
