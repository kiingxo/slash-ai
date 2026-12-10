//! Compact, human-readable text renderings of slashd data, for LLM contexts
//! (MCP tool results and the sentinel's investigation bundle).

use crate::history;
use crate::util;
use serde_json::Value;
use std::fmt::Write;

pub fn bytes(n: u64) -> String {
    const U: [&str; 6] = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
    let mut v = n as f64;
    let mut i = 0;
    while v >= 1024.0 && i < U.len() - 1 {
        v /= 1024.0;
        i += 1;
    }
    if i == 0 {
        format!("{} B", n)
    } else {
        format!("{:.1} {}", v, U[i])
    }
}

/// "12:30:15Z" (UTC clock time) for a unix timestamp.
pub fn clock(ts: i64) -> String {
    let s = ts.rem_euclid(86400);
    format!("{:02}:{:02}:{:02}Z", s / 3600, s % 3600 / 60, s % 60)
}

/// "5m ago", "3h ago", "2d ago".
pub fn ago(ts: i64) -> String {
    let d = (util::now_s() as i64 - ts).max(0);
    if d < 90 {
        format!("{}s ago", d)
    } else if d < 5400 {
        format!("{}m ago", d / 60)
    } else if d < 172800 {
        format!("{}h ago", d / 3600)
    } else {
        format!("{}d ago", d / 86400)
    }
}

fn f(v: &Value, p: &str) -> f64 {
    v.pointer(p).and_then(|x| x.as_f64()).unwrap_or(0.0)
}
fn s<'a>(v: &'a Value, p: &str) -> &'a str {
    v.pointer(p).and_then(|x| x.as_str()).unwrap_or("")
}

pub fn duration(secs: u64) -> String {
    let (d, h, m) = (secs / 86400, secs % 86400 / 3600, secs % 3600 / 60);
    if d > 0 {
        format!("{}d {}h", d, h)
    } else if h > 0 {
        format!("{}h {}m", h, m)
    } else {
        format!("{}m", m)
    }
}

/// Host summary from `hello` + `metrics.snapshot`.
pub fn overview(hello: &Value, snap: &Value) -> String {
    let mut o = String::new();
    let _ = writeln!(
        o,
        "{} — {} ({} {}, {}), {} cores, up {}",
        s(hello, "/hostname"),
        s(hello, "/os"),
        s(hello, "/kernel_name"),
        s(hello, "/kernel"),
        s(hello, "/arch"),
        hello.get("cores").and_then(|x| x.as_u64()).unwrap_or(0),
        duration(snap.get("uptime_s").and_then(|x| x.as_u64()).unwrap_or(0))
    );
    let load = snap.get("load").and_then(|l| l.as_array()).map(|a| a.iter().map(|x| format!("{:.2}", x.as_f64().unwrap_or(0.0))).collect::<Vec<_>>().join(" ")).unwrap_or_default();
    let _ = writeln!(o, "CPU {:.1}% (iowait {:.1}%, steal {:.1}%) · load {}", f(snap, "/cpu/total_pct"), f(snap, "/cpu/iowait_pct"), f(snap, "/cpu/steal_pct"), load);
    let mt = f(snap, "/mem/total") as u64;
    let st = f(snap, "/mem/swap_total") as u64;
    let _ = writeln!(
        o,
        "Memory {:.1}% used ({} of {}, {} available) · swap {} of {}",
        f(snap, "/mem/used_pct"),
        bytes(f(snap, "/mem/used") as u64),
        bytes(mt),
        bytes(f(snap, "/mem/available") as u64),
        bytes(f(snap, "/mem/swap_used") as u64),
        bytes(st)
    );
    for d in snap.get("disks").and_then(|x| x.as_array()).into_iter().flatten() {
        let _ = writeln!(o, "Disk {} {:.1}% used ({} free of {}), inodes {:.1}%", s(d, "/mount"), f(d, "/used_pct"), bytes(f(d, "/avail") as u64), bytes(f(d, "/total") as u64), f(d, "/inodes_pct"));
    }
    let failed: Vec<&str> = snap.get("services_failed").and_then(|x| x.as_array()).into_iter().flatten().filter_map(|x| x.as_str()).collect();
    let _ = writeln!(o, "Failed units: {}", if failed.is_empty() { "none".to_string() } else { failed.join(", ") });
    let cs: Vec<&Value> = snap.get("containers").and_then(|x| x.as_array()).map(|a| a.iter().collect()).unwrap_or_default();
    if !cs.is_empty() {
        let _ = writeln!(o, "Containers ({}):", cs.len());
        for c in cs.iter().take(30) {
            let restarts = c.get("restarts").and_then(|x| x.as_u64()).map(|r| format!(", restarts {}", r)).unwrap_or_default();
            let cpu = c.get("cpu_pct").and_then(|x| x.as_f64()).map(|v| format!(", cpu {:.1}%", v)).unwrap_or_default();
            let mem = c.get("mem").and_then(|x| x.as_u64()).map(|v| format!(", mem {}", bytes(v))).unwrap_or_default();
            let _ = writeln!(o, "  {} ({}) {}: {}{}{}{}", s(c, "/name"), s(c, "/image"), s(c, "/state"), s(c, "/status"), restarts, cpu, mem);
        }
    }
    let top: Vec<&Value> = snap.get("top").and_then(|x| x.as_array()).map(|a| a.iter().take(8).collect()).unwrap_or_default();
    if !top.is_empty() {
        let _ = writeln!(o, "Top processes (cpu% of one core, mem%):");
        for p in top {
            let _ = writeln!(o, "  {:>6} {:<10} {:>5.1}% {:>5.1}%  {}", p.get("pid").and_then(|x| x.as_i64()).unwrap_or(0), s(p, "/user"), f(p, "/cpu_pct"), f(p, "/mem_pct"), util::trunc_chars(s(p, "/cmd"), 100));
        }
    }
    o
}

/// min/avg/max over the daemon's 1-minute history.
pub fn history_summary(minutes: i64) -> String {
    let now = util::now_s() as i64;
    let pts = history::read(&history::dir(), now - minutes * 60, now);
    if pts.is_empty() {
        return format!("No metric history for the last {} minutes (is the daemon running?).\n", minutes);
    }
    let stat = |g: &dyn Fn(&history::Point) -> f32| {
        let v: Vec<f64> = pts.iter().map(|p| g(p) as f64).filter(|x| x.is_finite()).collect();
        let n = v.len().max(1) as f64;
        let (mn, mx) = v.iter().fold((f64::MAX, f64::MIN), |(a, b), x| (a.min(*x), b.max(*x)));
        let last = v.last().copied().unwrap_or(0.0);
        (mn, v.iter().sum::<f64>() / n, mx, last)
    };
    let mut o = format!("Last {} min ({} points, 1-min averages): min / avg / max / latest\n", minutes, pts.len());
    for (name, (a, b, c, d), unit) in [
        ("cpu", stat(&|p| p.cpu), "%"),
        ("mem", stat(&|p| p.mem_pct), "%"),
        ("load1", stat(&|p| p.load1), ""),
        ("disk /", stat(&|p| p.disk_pct), "%"),
    ] {
        let _ = writeln!(o, "  {:<7} {:.1}{u} / {:.1}{u} / {:.1}{u} / {:.1}{u}", name, a, b, c, d, u = unit);
    }
    let (_, rx, rxm, _) = stat(&|p| p.rx_bps);
    let (_, tx, txm, _) = stat(&|p| p.tx_bps);
    let _ = writeln!(o, "  net     rx avg {}/s max {}/s · tx avg {}/s max {}/s", bytes(rx as u64), bytes(rxm as u64), bytes(tx as u64), bytes(txm as u64));
    o
}

/// Downsampled history as a small table.
pub fn history_table(minutes: i64, max_points: usize) -> String {
    let now = util::now_s() as i64;
    let pts = history::downsample(history::read(&history::dir(), now - minutes * 60, now), max_points);
    if pts.is_empty() {
        return format!("No metric history for the last {} minutes (is the daemon running?).", minutes);
    }
    let mut o = String::from("time(UTC)   cpu%  mem%  load1 disk%  rx/s       tx/s\n");
    for p in pts {
        let _ = writeln!(o, "{}  {:>5.1} {:>5.1} {:>5.2} {:>5.1}  {:<10} {}", clock(p.ts as i64), p.cpu, p.mem_pct, p.load1, p.disk_pct, bytes(p.rx_bps as u64), bytes(p.tx_bps as u64));
    }
    o
}

/// `timeline` events → one line each (most recent `limit`).
pub fn timeline(events: &[Value], limit: usize) -> String {
    if events.is_empty() {
        return "No events.\n".into();
    }
    let start = events.len().saturating_sub(limit);
    let mut o = String::new();
    if start > 0 {
        let _ = writeln!(o, "({} older events omitted)", start);
    }
    for e in &events[start..] {
        let ts = e.get("ts").and_then(|x| x.as_i64()).unwrap_or(0);
        let detail = s(e, "/detail").lines().next().unwrap_or("").to_string();
        let detail = if detail.is_empty() || e.get("kind").and_then(|k| k.as_str()) == Some("config_change") { String::new() } else { format!(" — {}", util::trunc_chars(&detail, 160)) };
        let _ = writeln!(o, "{} {} [{}] {}{}", util::iso8601(ts).get(..10).unwrap_or(""), clock(ts), s(e, "/kind"), s(e, "/title"), detail);
    }
    o
}

/// `logs.patterns` result → one line per template.
pub fn patterns(v: &Value, limit: usize) -> String {
    let ts: Vec<&Value> = v.get("templates").and_then(|x| x.as_array()).map(|a| a.iter().take(limit).collect()).unwrap_or_default();
    let mut o = format!(
        "{} lines mined into {} templates (errors first):\n",
        v.get("total_lines").and_then(|x| x.as_u64()).unwrap_or(0),
        v.get("clusters").and_then(|x| x.as_u64()).unwrap_or(0)
    );
    for t in ts {
        let last = t.get("last_ts").and_then(|x| x.as_i64()).map(ago).unwrap_or_else(|| "?".into());
        let _ = writeln!(
            o,
            "{:>6}× [{}] {} (last {})\n        e.g. {}",
            t.get("count").and_then(|x| x.as_u64()).unwrap_or(0),
            s(t, "/level"),
            util::trunc_chars(s(t, "/template"), 300),
            last,
            util::trunc_chars(s(t, "/sample"), 300)
        );
    }
    o
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn formats() {
        assert_eq!(bytes(512), "512 B");
        assert_eq!(bytes(1536), "1.5 KiB");
        assert_eq!(clock(1709209815), "12:30:15Z");
        assert_eq!(duration(90061), "1d 1h");
        let t = timeline(&[json!({"ts":1709209815,"kind":"oom","title":"OOM killer killed java (pid 1)","detail":"Out of memory"})], 10);
        assert!(t.contains("2024-02-29 12:30:15Z [oom] OOM killer killed java"), "{}", t);
        let p = patterns(&json!({"templates":[{"template":"ERROR <*>","count":3,"level":"error","sample":"ERROR x","last_ts":0}],"total_lines":10,"clusters":2}), 5);
        assert!(p.contains("3× [error] ERROR <*>"), "{}", p);
    }
}
