//! Compact 1-minute metric history: ~/.slash/history/metrics-YYYYMMDD.bin
//! (UTC day), fixed 28-byte little-endian records:
//!   u32 ts | f32 cpu | f32 mem_pct | f32 load1 | f32 disk_pct | f32 rx_bps | f32 tx_bps

use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, RpcResult};
use serde_json::{json, Value};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

pub const RECORD: usize = 28;
pub const KEEP_DAYS: i64 = 7;

#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct Point {
    pub ts: u32,
    pub cpu: f32,
    pub mem_pct: f32,
    pub load1: f32,
    pub disk_pct: f32,
    pub rx_bps: f32,
    pub tx_bps: f32,
}

impl Point {
    pub fn encode(&self) -> [u8; RECORD] {
        let mut b = [0u8; RECORD];
        b[0..4].copy_from_slice(&self.ts.to_le_bytes());
        for (i, v) in [self.cpu, self.mem_pct, self.load1, self.disk_pct, self.rx_bps, self.tx_bps].iter().enumerate() {
            b[4 + i * 4..8 + i * 4].copy_from_slice(&v.to_le_bytes());
        }
        b
    }
    pub fn decode(b: &[u8]) -> Point {
        let f = |i: usize| f32::from_le_bytes([b[4 + i * 4], b[5 + i * 4], b[6 + i * 4], b[7 + i * 4]]);
        Point { ts: u32::from_le_bytes([b[0], b[1], b[2], b[3]]), cpu: f(0), mem_pct: f(1), load1: f(2), disk_pct: f(3), rx_bps: f(4), tx_bps: f(5) }
    }
    pub fn to_json(&self) -> Value {
        let r = |v: f32| if v.is_finite() { ((v as f64) * 10.0).round() / 10.0 } else { 0.0 };
        json!({"ts": self.ts, "cpu": r(self.cpu), "mem_pct": r(self.mem_pct), "load1": ((self.load1 as f64) * 100.0).round() / 100.0,
               "disk_pct": r(self.disk_pct), "rx_bps": (self.rx_bps as f64).round(), "tx_bps": (self.tx_bps as f64).round()})
    }
}

pub fn dir() -> PathBuf {
    util::slash_dir().join("history")
}

pub fn file_for(dir: &Path, ts: i64) -> PathBuf {
    dir.join(format!("metrics-{}.bin", util::ymd(ts)))
}

pub fn append(dir: &Path, p: &Point) -> std::io::Result<()> {
    fs::create_dir_all(dir)?;
    let path = file_for(dir, p.ts as i64);
    let mut f = fs::OpenOptions::new().create(true).append(true).open(&path)?;
    // Repair a torn trailing record (crash mid-write) by padding to a record boundary.
    let len = f.metadata()?.len();
    let rem = (len % RECORD as u64) as usize;
    if rem != 0 {
        f.set_len(len - rem as u64)?;
    }
    f.write_all(&p.encode())
}

/// Points with ts >= since, oldest first.
pub fn read(dir: &Path, since: i64, now: i64) -> Vec<Point> {
    let mut out = Vec::new();
    let mut day = since.div_euclid(86400);
    let last = now.div_euclid(86400);
    while day <= last {
        let path = file_for(dir, day * 86400);
        if let Ok(b) = fs::read(&path) {
            for chunk in b.chunks_exact(RECORD) {
                let p = Point::decode(chunk);
                if (p.ts as i64) >= since && (p.ts as i64) <= now {
                    out.push(p);
                }
            }
        }
        day += 1;
    }
    out.sort_by_key(|p| p.ts);
    out.dedup_by_key(|p| p.ts);
    out
}

pub fn count_points(dir: &Path) -> u64 {
    fs::read_dir(dir)
        .map(|rd| rd.flatten().filter(|e| e.file_name().to_string_lossy().starts_with("metrics-")).filter_map(|e| e.metadata().ok()).map(|m| m.len() / RECORD as u64).sum())
        .unwrap_or(0)
}

/// Delete day files older than KEEP_DAYS.
pub fn prune(dir: &Path, now: i64) {
    let cutoff = util::ymd(now - KEEP_DAYS * 86400);
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if let Some(d) = name.strip_prefix("metrics-").and_then(|n| n.strip_suffix(".bin")) {
                if d < cutoff.as_str() {
                    let _ = fs::remove_file(e.path());
                }
            }
        }
    }
}

/// Average points into buckets so at most `max` remain.
pub fn downsample(points: Vec<Point>, max: usize) -> Vec<Point> {
    if max == 0 || points.len() <= max {
        return points;
    }
    let per = (points.len() + max - 1) / max;
    points
        .chunks(per)
        .map(|c| {
            let n = c.len() as f32;
            let mut p = Point { ts: c[0].ts, ..Default::default() };
            for x in c {
                p.cpu += x.cpu / n;
                p.mem_pct += x.mem_pct / n;
                p.load1 += x.load1 / n;
                p.disk_pct += x.disk_pct / n;
                p.rx_bps += x.rx_bps / n;
                p.tx_bps += x.tx_bps / n;
            }
            p
        })
        .collect()
}

pub fn rpc_history(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let minutes = util::p_u64(p, "minutes").unwrap_or(60).clamp(1, (KEEP_DAYS * 24 * 60) as u64) as i64;
    let now = util::now_s() as i64;
    let pts = read(&dir(), now - minutes * 60, now);
    let pts = downsample(pts, util::p_u64(p, "max_points").unwrap_or(0) as usize);
    let points: Vec<Value> = pts.iter().map(|p| p.to_json()).collect();
    rpc::ok(json!({"points": points, "resolution_s": 60, "daemon_running": crate::daemon::running_pid().is_some()}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_and_read() {
        let d = std::env::temp_dir().join(format!("slashd-hist-{}-{}", std::process::id(), util::now_ms()));
        let base = 1709164800i64; // 2024-02-29 00:00:00 UTC
        for i in 0..3 {
            let p = Point { ts: (base - 60 + i * 60) as u32, cpu: 10.0 + i as f32, mem_pct: 50.0, load1: 0.5, disk_pct: 40.0, rx_bps: 1000.0, tx_bps: 2000.0 };
            append(&d, &p).unwrap();
        }
        assert!(file_for(&d, base - 60).ends_with("metrics-20240228.bin"));
        assert!(file_for(&d, base).ends_with("metrics-20240229.bin"));
        // Torn write repaired on next append.
        let f = file_for(&d, base);
        let mut b = fs::read(&f).unwrap();
        b.extend_from_slice(&[1, 2, 3]);
        fs::write(&f, &b).unwrap();
        append(&d, &Point { ts: (base + 180) as u32, ..Default::default() }).unwrap();
        let pts = read(&d, base - 3600, base + 3600);
        assert_eq!(pts.len(), 4);
        assert_eq!(pts[0].cpu, 10.0);
        assert_eq!(pts[2].ts as i64, base + 60);
        assert_eq!(count_points(&d), 4);
        let ds = downsample(pts.clone(), 2);
        assert_eq!(ds.len(), 2);
        assert!((ds[0].cpu - 10.5).abs() < 1e-5);
        prune(&d, base + 30 * 86400);
        assert_eq!(count_points(&d), 0);
        let _ = fs::remove_dir_all(&d);
    }
}
