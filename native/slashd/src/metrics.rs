//! System metrics from /proc, a warm background sampler, and snapshot assembly.

use crate::rpc::{self, Ctx, Reply};
use crate::util::{self, RpcResult};
use crate::{docker, log};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Pure parsers (unit-tested with fixtures)

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct CpuTimes {
    pub total: u64,
    pub idle: u64,
    pub iowait: u64,
    pub steal: u64,
}

/// Parse the `cpu` / `cpuN` lines of /proc/stat. Returns (aggregate, per-core).
pub fn parse_stat_cpus(s: &str) -> (CpuTimes, Vec<CpuTimes>) {
    let mut total = CpuTimes::default();
    let mut cores = Vec::new();
    for line in s.lines() {
        if !line.starts_with("cpu") {
            continue;
        }
        let mut it = line.split_whitespace();
        let name = it.next().unwrap_or("");
        let v: Vec<u64> = it.map(|x| x.parse().unwrap_or(0)).collect();
        if v.len() < 4 {
            continue;
        }
        let g = |i: usize| v.get(i).copied().unwrap_or(0);
        // user nice system idle iowait irq softirq steal (guest is included in user)
        let t = CpuTimes {
            total: (0..8).map(g).sum(),
            idle: g(3),
            iowait: g(4),
            steal: g(7),
        };
        if name == "cpu" {
            total = t;
        } else {
            cores.push(t);
        }
    }
    (total, cores)
}

pub fn parse_btime(s: &str) -> Option<u64> {
    s.lines().find_map(|l| l.strip_prefix("btime ").and_then(|v| v.trim().parse().ok()))
}

pub struct CpuPct {
    pub total: f64,
    pub iowait: f64,
    pub steal: f64,
}

pub fn cpu_pct(a: &CpuTimes, b: &CpuTimes) -> CpuPct {
    let dt = b.total.saturating_sub(a.total) as f64;
    if dt <= 0.0 {
        return CpuPct { total: 0.0, iowait: 0.0, steal: 0.0 };
    }
    let idle = b.idle.saturating_sub(a.idle) as f64;
    let io = b.iowait.saturating_sub(a.iowait) as f64;
    let st = b.steal.saturating_sub(a.steal) as f64;
    CpuPct {
        total: ((dt - idle - io) / dt * 100.0).clamp(0.0, 100.0),
        iowait: (io / dt * 100.0).clamp(0.0, 100.0),
        steal: (st / dt * 100.0).clamp(0.0, 100.0),
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct MemInfo {
    pub total: u64,
    pub free: u64,
    pub available: u64,
    pub cached: u64,
    pub swap_total: u64,
    pub swap_free: u64,
}

impl MemInfo {
    pub fn used(&self) -> u64 {
        self.total.saturating_sub(self.available)
    }
    pub fn used_pct(&self) -> f64 {
        if self.total == 0 {
            0.0
        } else {
            self.used() as f64 / self.total as f64 * 100.0
        }
    }
}

/// /proc/meminfo → bytes.
pub fn parse_meminfo(s: &str) -> MemInfo {
    let mut kv: HashMap<&str, u64> = HashMap::new();
    for line in s.lines() {
        if let Some((k, v)) = line.split_once(':') {
            let n: u64 = v.split_whitespace().next().and_then(|x| x.parse().ok()).unwrap_or(0);
            kv.insert(k.trim(), n * 1024);
        }
    }
    let g = |k: &str| kv.get(k).copied().unwrap_or(0);
    let available = if kv.contains_key("MemAvailable") {
        g("MemAvailable")
    } else {
        g("MemFree") + g("Buffers") + g("Cached")
    };
    MemInfo {
        total: g("MemTotal"),
        free: g("MemFree"),
        available: available.min(g("MemTotal")),
        cached: g("Cached") + g("Buffers") + g("SReclaimable"),
        swap_total: g("SwapTotal"),
        swap_free: g("SwapFree"),
    }
}

pub fn parse_loadavg(s: &str) -> [f64; 3] {
    let v: Vec<f64> = s.split_whitespace().take(3).map(|x| x.parse().unwrap_or(0.0)).collect();
    [v.first().copied().unwrap_or(0.0), v.get(1).copied().unwrap_or(0.0), v.get(2).copied().unwrap_or(0.0)]
}

/// /proc/net/dev → (iface, rx_bytes, tx_bytes)
pub fn parse_net_dev(s: &str) -> Vec<(String, u64, u64)> {
    let mut out = Vec::new();
    for line in s.lines().skip(2) {
        let Some((name, rest)) = line.split_once(':') else { continue };
        let f: Vec<u64> = rest.split_whitespace().map(|x| x.parse().unwrap_or(0)).collect();
        if f.len() < 9 {
            continue;
        }
        out.push((name.trim().to_string(), f[0], f[8]));
    }
    out
}

fn skip_iface(name: &str) -> bool {
    name == "lo" || name.starts_with("veth") || name.starts_with("cali") || name.starts_with("flannel") || name.starts_with("cni") || name.starts_with("vxlan")
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct DiskStat {
    pub name: String,
    pub sectors_read: u64,
    pub sectors_written: u64,
    pub io_ms: u64,
}

pub fn parse_diskstats(s: &str) -> Vec<DiskStat> {
    let mut out = Vec::new();
    for line in s.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 14 {
            continue;
        }
        let n = |i: usize| f[i].parse::<u64>().unwrap_or(0);
        out.push(DiskStat { name: f[2].to_string(), sectors_read: n(5), sectors_written: n(9), io_ms: n(12) });
    }
    out
}

fn keep_disk(name: &str, have_sys_block: bool) -> bool {
    if ["loop", "ram", "zram", "fd", "sr"].iter().any(|p| name.starts_with(p)) {
        return false;
    }
    if have_sys_block {
        Path::new("/sys/block").join(name).exists()
    } else {
        true
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Mount {
    pub dev: String,
    pub mount: String,
    pub fs: String,
}

fn unescape_mount(s: &str) -> String {
    // /proc/mounts escapes space, tab, newline and backslash as \ooo
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'\\' && i + 4 <= b.len() && b[i + 1..i + 4].iter().all(|c| (b'0'..=b'7').contains(c)) {
            let v = (b[i + 1] - b'0') as u32 * 64 + (b[i + 2] - b'0') as u32 * 8 + (b[i + 3] - b'0') as u32;
            out.push(v as u8);
            i += 4;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub fn parse_mounts(s: &str) -> Vec<Mount> {
    s.lines()
        .filter_map(|l| {
            let mut it = l.split_whitespace();
            Some(Mount { dev: unescape_mount(it.next()?), mount: unescape_mount(it.next()?), fs: it.next()?.to_string() })
        })
        .collect()
}

const PSEUDO_FS: &[&str] = &[
    "proc", "sysfs", "devtmpfs", "devpts", "tmpfs", "cgroup", "cgroup2", "pstore", "bpf", "tracefs", "debugfs", "securityfs", "mqueue",
    "hugetlbfs", "configfs", "fusectl", "autofs", "binfmt_misc", "squashfs", "nsfs", "ramfs", "rpc_pipefs", "efivarfs", "selinuxfs",
    "nfs", "nfs4", "cifs", "smb3", "smbfs", "fuse.sshfs", "fuse.gvfsd-fuse", "fuse.lxcfs", "fuse.portal", "9p", "devfs", "overlay", "shm",
    "nfsd", "rootfs", "iso9660", "udf", "zfs_snapshot",
];

/// Choose the "real" filesystems worth showing.
pub fn filter_mounts(mounts: &[Mount]) -> Vec<Mount> {
    let mut by_dev: HashMap<String, Mount> = HashMap::new();
    let mut order = Vec::new();
    for m in mounts {
        let is_root = m.mount == "/";
        if !is_root && PSEUDO_FS.contains(&m.fs.as_str()) {
            continue;
        }
        if !is_root && ["proc", "sys", "dev", "run", "snap", "var/lib/docker", "var/lib/containers", "var/lib/kubelet", "boot/efi"].iter().any(|p| {
            let pre = format!("/{}", p);
            m.mount == pre || m.mount.starts_with(&(pre + "/"))
        }) {
            continue;
        }
        match by_dev.get(&m.dev) {
            Some(prev) if prev.mount.len() <= m.mount.len() => continue,
            Some(_) => {}
            None => order.push(m.dev.clone()),
        }
        by_dev.insert(m.dev.clone(), m.clone());
    }
    order.into_iter().filter_map(|d| by_dev.remove(&d)).collect()
}

#[derive(Clone, Debug, PartialEq)]
pub struct PidStat {
    pub pid: i32,
    pub comm: String,
    pub state: char,
    pub ticks: u64,
    pub rss_pages: u64,
}

/// Parse /proc/<pid>/stat. comm may contain spaces and parentheses.
pub fn parse_pid_stat(s: &str) -> Option<PidStat> {
    let open = s.find('(')?;
    let close = s.rfind(')')?;
    if close <= open {
        return None;
    }
    let pid = s[..open].trim().parse().ok()?;
    let comm = s[open + 1..close].to_string();
    let rest: Vec<&str> = s[close + 1..].split_whitespace().collect();
    // rest[0] = state (field 3); utime = field 14 → rest[11]; stime → rest[12]; rss = field 24 → rest[21]
    let state = rest.first()?.chars().next()?;
    let utime: u64 = rest.get(11)?.parse().ok()?;
    let stime: u64 = rest.get(12)?.parse().ok()?;
    let rss: i64 = rest.get(21)?.parse().ok()?;
    Some(PidStat { pid, comm, state, ticks: utime + stime, rss_pages: rss.max(0) as u64 })
}

// ---------------------------------------------------------------------------
// Statvfs

pub struct FsUsage {
    pub total: u64,
    pub used: u64,
    pub avail: u64,
    pub inodes_pct: f64,
}

pub fn statvfs(path: &str) -> Option<FsUsage> {
    let c = std::ffi::CString::new(path).ok()?;
    unsafe {
        let mut st: libc::statvfs = std::mem::zeroed();
        if libc::statvfs(c.as_ptr(), &mut st) != 0 {
            return None;
        }
        let fr = if st.f_frsize as u64 > 0 { st.f_frsize as u64 } else { st.f_bsize as u64 };
        let blocks = st.f_blocks as u64;
        let bfree = st.f_bfree as u64;
        let bavail = st.f_bavail as u64;
        let files = st.f_files as u64;
        let ffree = st.f_ffree as u64;
        Some(FsUsage {
            total: blocks * fr,
            used: blocks.saturating_sub(bfree) * fr,
            avail: bavail * fr,
            inodes_pct: if files > 0 { files.saturating_sub(ffree) as f64 / files as f64 * 100.0 } else { 0.0 },
        })
    }
}

pub fn disks() -> Vec<Value> {
    let s = util::read_file_string("/proc/self/mounts").or_else(|| util::read_file_string("/proc/mounts")).unwrap_or_default();
    let mut out = Vec::new();
    // Bind-mounted files (e.g. /etc/hosts in containers) are not filesystems worth showing.
    let mounts: Vec<Mount> = parse_mounts(&s).into_iter().filter(|m| Path::new(&m.mount).is_dir()).collect();
    for m in filter_mounts(&mounts) {
        if let Some(u) = statvfs(&m.mount) {
            if u.total == 0 {
                continue;
            }
            out.push(json!({
                "mount": m.mount, "fs": m.fs, "dev": m.dev,
                "total": u.total, "used": u.used, "avail": u.avail,
                "used_pct": r1(pct(u.used, u.used + u.avail)),
                "inodes_pct": r1(u.inodes_pct),
            }));
        }
    }
    if out.is_empty() {
        // Non-Linux / no /proc: at least report "/".
        if let Some(u) = statvfs("/") {
            out.push(json!({"mount": "/", "fs": "", "dev": "", "total": u.total, "used": u.used, "avail": u.avail,
                "used_pct": r1(pct(u.used, u.used + u.avail)), "inodes_pct": r1(u.inodes_pct)}));
        }
    }
    out
}

pub fn root_disk_pct() -> f64 {
    statvfs("/").map(|u| pct(u.used, u.used + u.avail)).unwrap_or(0.0)
}

pub fn pct(a: u64, b: u64) -> f64 {
    if b == 0 {
        0.0
    } else {
        a as f64 / b as f64 * 100.0
    }
}

pub fn r1(f: f64) -> f64 {
    if f.is_finite() {
        (f * 10.0).round() / 10.0
    } else {
        0.0
    }
}

// ---------------------------------------------------------------------------
// Samples

#[derive(Clone, Copy)]
pub struct ProcSample {
    pub ticks: u64,
    pub state: char,
    pub rss_pages: u64,
    pub uid: u32,
}

pub struct Sample {
    pub at: Instant,
    pub cpu: CpuTimes,
    pub cores: Vec<CpuTimes>,
    pub net: Vec<(String, u64, u64)>,
    pub disks: Vec<DiskStat>,
    pub procs: Option<HashMap<i32, ProcSample>>,
    pub containers: HashMap<String, u64>,
}

pub fn clk_tck() -> f64 {
    static T: OnceLock<f64> = OnceLock::new();
    *T.get_or_init(|| {
        let v = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        if v > 0 {
            v as f64
        } else {
            100.0
        }
    })
}

pub fn page_size() -> u64 {
    static T: OnceLock<u64> = OnceLock::new();
    *T.get_or_init(|| {
        let v = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        if v > 0 {
            v as u64
        } else {
            4096
        }
    })
}

fn sample_procs() -> HashMap<i32, ProcSample> {
    let mut m = HashMap::new();
    let Ok(rd) = std::fs::read_dir("/proc") else { return m };
    let mut buf = String::with_capacity(512);
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(pid) = name.to_str().and_then(|s| s.parse::<i32>().ok()) else { continue };
        buf.clear();
        let path = format!("/proc/{}/stat", pid);
        if let Ok(mut f) = std::fs::File::open(&path) {
            use std::io::Read;
            if f.read_to_string(&mut buf).is_err() {
                continue;
            }
        } else {
            continue;
        }
        let Some(ps) = parse_pid_stat(&buf) else { continue };
        let uid = std::fs::metadata(format!("/proc/{}", pid)).map(|md| md.uid()).unwrap_or(0);
        m.insert(pid, ProcSample { ticks: ps.ticks, state: ps.state, rss_pages: ps.rss_pages, uid });
    }
    m
}

pub fn take_sample(with_procs: bool, with_containers: bool) -> Sample {
    let (cpu, cores) = parse_stat_cpus(&util::read_file_string("/proc/stat").unwrap_or_default());
    let net = parse_net_dev(&util::read_file_string("/proc/net/dev").unwrap_or_default());
    let have_sys_block = Path::new("/sys/block").is_dir();
    let disks = parse_diskstats(&util::read_file_string("/proc/diskstats").unwrap_or_default())
        .into_iter()
        .filter(|d| keep_disk(&d.name, have_sys_block))
        .collect();
    let procs = if with_procs { Some(sample_procs()) } else { None };
    let mut containers = HashMap::new();
    if with_containers {
        for c in containers_cached().iter().filter(|c| c.state == "running") {
            if let Some(u) = cgroup_cpu_usec(&c.id) {
                containers.insert(c.id.clone(), u);
            }
        }
    }
    Sample { at: Instant::now(), cpu, cores, net, disks, procs, containers }
}

/// Sum of rx/tx over "real" interfaces.
pub fn net_totals(s: &Sample) -> (u64, u64) {
    s.net.iter().filter(|(n, _, _)| !skip_iface(n)).fold((0, 0), |a, (_, r, t)| (a.0 + r, a.1 + t))
}

pub fn rate(a: u64, b: u64, secs: f64) -> f64 {
    if secs <= 0.0 {
        0.0
    } else {
        b.saturating_sub(a) as f64 / secs
    }
}

// ---------------------------------------------------------------------------
// Containers (Engine API, cached) and cgroup usage

#[derive(Clone, Debug)]
pub struct Container {
    pub id: String,
    pub name: String,
    pub image: String,
    pub state: String,
    pub status: String,
    pub created: i64,
    pub started_at: Option<i64>,
    pub restarts: Option<u64>,
}

struct DockerCache {
    at: Option<Instant>,
    list: Arc<Vec<Container>>,
    inspect: HashMap<String, (String, Option<i64>, Option<u64>)>, // id -> (status, started, restarts)
}

fn docker_cache() -> &'static Mutex<DockerCache> {
    static C: OnceLock<Mutex<DockerCache>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(DockerCache { at: None, list: Arc::new(Vec::new()), inspect: HashMap::new() }))
}

/// Parse RFC 3339 (e.g. 2024-01-02T03:04:05.123456789Z or +02:00) → unix seconds.
pub fn parse_rfc3339(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() < 19 || b[4] != b'-' || b[7] != b'-' || (b[10] != b'T' && b[10] != b' ') {
        return None;
    }
    let n = |r: std::ops::Range<usize>| s.get(r)?.parse::<u32>().ok();
    let y = n(0..4)? as i64;
    if y < 1971 {
        return None;
    }
    let (mo, d, h, mi, se) = (n(5..7)?, n(8..10)?, n(11..13)?, n(14..16)?, n(17..19)?);
    let mut i = 19;
    if b.get(i) == Some(&b'.') || b.get(i) == Some(&b',') {
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
    }
    let base = util::utc_to_unix(y, mo, d, h, mi, se);
    match b.get(i) {
        Some(b'Z') | Some(b'z') => Some(base),
        Some(c @ (b'+' | b'-')) => {
            let rest = &s[i + 1..];
            let digits: String = rest.chars().filter(|c| c.is_ascii_digit()).take(4).collect();
            if digits.len() < 2 {
                return Some(base);
            }
            let oh: i64 = digits[..2].parse().ok()?;
            let om: i64 = if digits.len() >= 4 { digits[2..4].parse().ok()? } else { 0 };
            let off = oh * 3600 + om * 60;
            Some(if *c == b'+' { base - off } else { base + off })
        }
        _ => Some(base),
    }
}

pub fn containers_cached() -> Arc<Vec<Container>> {
    let cache = docker_cache();
    {
        let c = cache.lock().unwrap();
        if let Some(at) = c.at {
            if at.elapsed() < Duration::from_secs(5) {
                return c.list.clone();
            }
        }
    }
    let list = fetch_containers();
    let mut c = cache.lock().unwrap();
    c.at = Some(Instant::now());
    c.list = Arc::new(list);
    c.list.clone()
}

fn fetch_containers() -> Vec<Container> {
    let Ok(v) = docker::get_json("/containers/json?all=1", Duration::from_secs(3)) else { return Vec::new() };
    let Some(arr) = v.as_array() else { return Vec::new() };
    let mut out = Vec::new();
    let cache = docker_cache();
    for c in arr.iter().take(500) {
        let id = c.get("Id").and_then(|x| x.as_str()).unwrap_or("").to_string();
        if id.is_empty() {
            continue;
        }
        let name = c.get("Names").and_then(|n| n.as_array()).and_then(|a| a.first()).and_then(|x| x.as_str()).unwrap_or("").trim_start_matches('/').to_string();
        let status = c.get("Status").and_then(|x| x.as_str()).unwrap_or("").to_string();
        let mut ct = Container {
            name,
            image: c.get("Image").and_then(|x| x.as_str()).unwrap_or("").to_string(),
            state: c.get("State").and_then(|x| x.as_str()).unwrap_or("").to_string(),
            created: c.get("Created").and_then(|x| x.as_i64()).unwrap_or(0),
            started_at: None,
            restarts: None,
            id: id.clone(),
            status: status.clone(),
        };
        let cached = cache.lock().unwrap().inspect.get(&id).cloned();
        match cached {
            Some((st, started, restarts)) if st == status => {
                ct.started_at = started;
                ct.restarts = restarts;
            }
            _ if out.len() < 100 => {
                if let Ok(ins) = docker::get_json(&format!("/containers/{}/json", id), Duration::from_secs(2)) {
                    ct.started_at = ins.pointer("/State/StartedAt").and_then(|x| x.as_str()).and_then(parse_rfc3339);
                    ct.restarts = ins.get("RestartCount").and_then(|x| x.as_u64());
                    cache.lock().unwrap().inspect.insert(id.clone(), (status, ct.started_at, ct.restarts));
                }
            }
            _ => {}
        }
        out.push(ct);
    }
    out
}

fn first_existing(paths: &[String]) -> Option<String> {
    paths.iter().find_map(|p| util::read_file_string(p))
}

pub fn cgroup_cpu_usec(id: &str) -> Option<u64> {
    let v2 = [format!("/sys/fs/cgroup/system.slice/docker-{}.scope/cpu.stat", id), format!("/sys/fs/cgroup/docker/{}/cpu.stat", id)];
    if let Some(s) = first_existing(&v2) {
        return s.lines().find_map(|l| l.strip_prefix("usage_usec ").and_then(|v| v.trim().parse().ok()));
    }
    let v1 = [
        format!("/sys/fs/cgroup/cpu,cpuacct/docker/{}/cpuacct.usage", id),
        format!("/sys/fs/cgroup/cpuacct/docker/{}/cpuacct.usage", id),
        format!("/sys/fs/cgroup/cpu,cpuacct/system.slice/docker-{}.scope/cpuacct.usage", id),
        format!("/sys/fs/cgroup/cpuacct/system.slice/docker-{}.scope/cpuacct.usage", id),
    ];
    first_existing(&v1).and_then(|s| s.trim().parse::<u64>().ok()).map(|ns| ns / 1000)
}

pub fn cgroup_mem(id: &str) -> Option<u64> {
    for dir in [format!("/sys/fs/cgroup/system.slice/docker-{}.scope", id), format!("/sys/fs/cgroup/docker/{}", id)] {
        if let Some(cur) = util::read_file_string(format!("{}/memory.current", dir)).and_then(|s| s.trim().parse::<u64>().ok()) {
            let inactive = util::read_file_string(format!("{}/memory.stat", dir))
                .and_then(|s| s.lines().find_map(|l| l.strip_prefix("inactive_file ").and_then(|v| v.trim().parse::<u64>().ok())))
                .unwrap_or(0);
            return Some(cur.saturating_sub(inactive));
        }
    }
    let v1 = [format!("/sys/fs/cgroup/memory/docker/{}/memory.usage_in_bytes", id), format!("/sys/fs/cgroup/memory/system.slice/docker-{}.scope/memory.usage_in_bytes", id)];
    first_existing(&v1).and_then(|s| s.trim().parse().ok())
}

// ---------------------------------------------------------------------------
// Failed systemd units (cached)

pub fn services_failed() -> Vec<String> {
    static C: OnceLock<Mutex<(Option<Instant>, Vec<String>)>> = OnceLock::new();
    let c = C.get_or_init(|| Mutex::new((None, Vec::new())));
    {
        let g = c.lock().unwrap();
        if let Some(at) = g.0 {
            if at.elapsed() < Duration::from_secs(15) {
                return g.1.clone();
            }
        }
    }
    let mut v = Vec::new();
    if crate::sysinfo::has_systemd() {
        if let Ok(o) = util::run_cmd("systemctl", &["--failed", "--no-legend", "--plain", "--no-pager"], Duration::from_secs(4), 256 * 1024) {
            v = parse_failed_units(&String::from_utf8_lossy(&o.stdout));
        }
    }
    let mut g = c.lock().unwrap();
    *g = (Some(Instant::now()), v.clone());
    v
}

pub fn parse_failed_units(s: &str) -> Vec<String> {
    s.lines()
        .filter_map(|l| l.split_whitespace().find(|t| *t != "●" && *t != "*"))
        .filter(|t| t.contains('.'))
        .map(String::from)
        .collect()
}

// ---------------------------------------------------------------------------
// Snapshot

pub fn build_snapshot(prev: &Sample, cur: &Sample) -> Value {
    let secs = cur.at.duration_since(prev.at).as_secs_f64().max(0.001);
    let c = cpu_pct(&prev.cpu, &cur.cpu);
    let per_core: Vec<f64> = cur.cores.iter().enumerate().map(|(i, t)| prev.cores.get(i).map(|p| r1(cpu_pct(p, t).total)).unwrap_or(0.0)).collect();
    let mem = parse_meminfo(&util::read_file_string("/proc/meminfo").unwrap_or_default());
    let load = parse_loadavg(&util::read_file_string("/proc/loadavg").unwrap_or_default());

    let prev_net: HashMap<&str, (u64, u64)> = prev.net.iter().map(|(n, r, t)| (n.as_str(), (*r, *t))).collect();
    let net: Vec<Value> = cur
        .net
        .iter()
        .filter(|(n, _, _)| !skip_iface(n))
        .map(|(n, r, t)| {
            let (pr, pt) = prev_net.get(n.as_str()).copied().unwrap_or((*r, *t));
            json!({"iface": n, "rx_bps": rate(pr, *r, secs).round(), "tx_bps": rate(pt, *t, secs).round(), "rx_total": r, "tx_total": t})
        })
        .collect();

    let prev_disk: HashMap<&str, &DiskStat> = prev.disks.iter().map(|d| (d.name.as_str(), d)).collect();
    let diskio: Vec<Value> = cur
        .disks
        .iter()
        .map(|d| {
            let p = prev_disk.get(d.name.as_str()).copied().unwrap_or(d);
            let util_pct = (d.io_ms.saturating_sub(p.io_ms) as f64 / (secs * 1000.0) * 100.0).clamp(0.0, 100.0);
            json!({
                "dev": d.name,
                "read_bps": (rate(p.sectors_read, d.sectors_read, secs) * 512.0).round(),
                "write_bps": (rate(p.sectors_written, d.sectors_written, secs) * 512.0).round(),
                "util_pct": r1(util_pct),
            })
        })
        .collect();

    let (mut total, mut running, mut zombie) = (0u64, 0u64, 0u64);
    let mut top: Vec<Value> = Vec::new();
    if let (Some(pp), Some(cp)) = (&prev.procs, &cur.procs) {
        let tck = clk_tck();
        let page = page_size();
        let mut rows: Vec<(i32, f64, &ProcSample)> = Vec::with_capacity(cp.len());
        for (pid, s) in cp {
            total += 1;
            match s.state {
                'R' => running += 1,
                'Z' => zombie += 1,
                _ => {}
            }
            let cpu = pp.get(pid).map(|p| s.ticks.saturating_sub(p.ticks) as f64 / tck / secs * 100.0).unwrap_or(0.0);
            rows.push((*pid, cpu, s));
        }
        rows.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal).then(b.2.rss_pages.cmp(&a.2.rss_pages)));
        for (pid, cpu, s) in rows.into_iter().take(15) {
            let rss = s.rss_pages * page;
            top.push(json!({
                "pid": pid,
                "user": util::user_name(s.uid),
                "cpu_pct": r1(cpu),
                "mem_pct": r1(pct(rss, mem.total)),
                "rss": rss,
                "state": s.state.to_string(),
                "cmd": proc_cmd(pid),
            }));
        }
    }

    let containers: Vec<Value> = containers_cached()
        .iter()
        .map(|c| {
            let mut v = json!({
                "id": c.id.get(..12).unwrap_or(&c.id), "full_id": c.id, "name": c.name, "image": c.image,
                "state": c.state, "status": c.status, "created": c.created,
                "started_at": c.started_at, "restarts": c.restarts,
            });
            if c.state == "running" {
                if let (Some(a), Some(b)) = (prev.containers.get(&c.id), cur.containers.get(&c.id)) {
                    v["cpu_pct"] = json!(r1(b.saturating_sub(*a) as f64 / (secs * 1_000_000.0) * 100.0));
                }
                if let Some(m) = cgroup_mem(&c.id) {
                    v["mem"] = json!(m);
                }
            }
            v
        })
        .collect();

    json!({
        "ts": util::now_s(),
        "ts_ms": util::now_ms(),
        "cpu": {"total_pct": r1(c.total), "per_core_pct": per_core, "iowait_pct": r1(c.iowait), "steal_pct": r1(c.steal)},
        "cores": cur.cores.len(),
        "load": load,
        "mem": {
            "total": mem.total, "used": mem.used(), "available": mem.available, "cached": mem.cached,
            "free": mem.free, "used_pct": r1(mem.used_pct()),
            "swap_total": mem.swap_total, "swap_used": mem.swap_total.saturating_sub(mem.swap_free),
        },
        "disks": disks(),
        "net": net,
        "diskio": diskio,
        "procs": {"total": total, "running": running, "zombie": zombie},
        "top": top,
        "containers": containers,
        "services_failed": services_failed(),
        "uptime_s": crate::sysinfo::uptime_s(),
    })
}

pub fn proc_cmd(pid: i32) -> String {
    if let Ok(b) = std::fs::read(format!("/proc/{}/cmdline", pid)) {
        let s: String = String::from_utf8_lossy(&b).replace('\0', " ").trim().to_string();
        if !s.is_empty() {
            return util::trunc_chars(&s, 200);
        }
    }
    util::read_file_string(format!("/proc/{}/stat", pid))
        .and_then(|s| parse_pid_stat(&s))
        .map(|p| format!("[{}]", p.comm))
        .unwrap_or_default()
}

// ---------------------------------------------------------------------------
// Warm sampler for interactive sessions

struct Warm {
    prev: Option<Arc<Sample>>,
    cur: Option<Arc<Sample>>,
    last_access: Instant,
    running: bool,
}

fn warm() -> &'static Mutex<Warm> {
    static W: OnceLock<Mutex<Warm>> = OnceLock::new();
    W.get_or_init(|| Mutex::new(Warm { prev: None, cur: None, last_access: Instant::now(), running: false }))
}

fn sampler_thread() {
    loop {
        std::thread::sleep(Duration::from_secs(1));
        {
            let mut w = warm().lock().unwrap();
            if w.last_access.elapsed() > Duration::from_secs(90) {
                w.running = false;
                w.prev = None;
                w.cur = None;
                log!("sampler idle; stopping");
                return;
            }
        }
        let s = Arc::new(take_sample(true, true));
        let mut w = warm().lock().unwrap();
        w.prev = w.cur.take();
        w.cur = Some(s);
    }
}

/// Two recent samples (~1 s apart). The first call blocks ~300 ms.
pub fn sample_pair() -> (Arc<Sample>, Arc<Sample>) {
    {
        let mut w = warm().lock().unwrap();
        w.last_access = Instant::now();
        if !w.running {
            w.running = true;
            let _ = std::thread::Builder::new().name("sampler".into()).stack_size(256 * 1024).spawn(sampler_thread);
        }
        if let (Some(p), Some(c)) = (&w.prev, &w.cur) {
            if c.at.elapsed() < Duration::from_secs(3) {
                return (p.clone(), c.clone());
            }
        }
    }
    let a = Arc::new(take_sample(true, true));
    std::thread::sleep(Duration::from_millis(300));
    let b = Arc::new(take_sample(true, true));
    let mut w = warm().lock().unwrap();
    if w.cur.as_ref().map_or(true, |c| c.at < b.at) {
        w.prev = Some(a.clone());
        w.cur = Some(b.clone());
    }
    (a, b)
}

pub fn snapshot() -> Value {
    let (a, b) = sample_pair();
    build_snapshot(&a, &b)
}

pub fn rpc_snapshot(_ctx: &Ctx, _p: &Value) -> RpcResult<Reply> {
    rpc::ok(snapshot())
}

pub fn rpc_stream(ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let interval = util::p_u64(p, "interval_ms").unwrap_or(2000).max(500).min(3_600_000);
    ctx.start_stream();
    loop {
        let t0 = Instant::now();
        if !ctx.emit(snapshot()) {
            break;
        }
        let spent = t0.elapsed();
        let wait = Duration::from_millis(interval).saturating_sub(spent);
        if !ctx.sleep(wait) {
            break;
        }
    }
    Ok(Reply::Streamed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const STAT: &str = "cpu  10132153 290696 3084719 46828483 16683 0 25195 0 175628 0\n\
cpu0 1393280 32966 572056 13343292 6130 0 17875 0 23933 0\n\
cpu1 1335422 29973 510393 13465474 2876 0 3196 5 18573 0\n\
intr 1462898\nctxt 115315133\nbtime 1700000000\nprocesses 3\n";

    #[test]
    fn stat_cpus() {
        let (t, cores) = parse_stat_cpus(STAT);
        assert_eq!(cores.len(), 2);
        assert_eq!(t.idle, 46828483);
        assert_eq!(t.iowait, 16683);
        assert_eq!(t.total, 10132153 + 290696 + 3084719 + 46828483 + 16683 + 25195);
        assert_eq!(cores[1].steal, 5);
        assert_eq!(parse_btime(STAT), Some(1700000000));
        let a = CpuTimes { total: 1000, idle: 800, iowait: 50, steal: 10 };
        let b = CpuTimes { total: 2000, idle: 1500, iowait: 100, steal: 20 };
        let p = cpu_pct(&a, &b);
        assert!((p.total - 25.0).abs() < 1e-9);
        assert!((p.iowait - 5.0).abs() < 1e-9);
        assert!((p.steal - 1.0).abs() < 1e-9);
    }

    #[test]
    fn meminfo() {
        let s = "MemTotal:        2000 kB\nMemFree:          300 kB\nMemAvailable:    1000 kB\nBuffers:          100 kB\nCached:           400 kB\nSReclaimable:      50 kB\nSwapTotal:       1024 kB\nSwapFree:         512 kB\n";
        let m = parse_meminfo(s);
        assert_eq!(m.total, 2000 * 1024);
        assert_eq!(m.available, 1000 * 1024);
        assert_eq!(m.used(), 1000 * 1024);
        assert_eq!(m.cached, 550 * 1024);
        assert_eq!(m.swap_total - m.swap_free, 512 * 1024);
        // Old kernels without MemAvailable
        let m = parse_meminfo("MemTotal: 1000 kB\nMemFree: 100 kB\nBuffers: 50 kB\nCached: 150 kB\n");
        assert_eq!(m.available, 300 * 1024);
    }

    #[test]
    fn loadavg_netdev_diskstats() {
        assert_eq!(parse_loadavg("0.52 0.58 0.59 2/1201 12345\n"), [0.52, 0.58, 0.59]);
        let nd = "Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n    lo: 1000 10 0 0 0 0 0 0 1000 10 0 0 0 0 0 0\n  eth0: 123456 789 0 0 0 0 0 0 654321 987 0 0 0 0 0 0\n";
        let n = parse_net_dev(nd);
        assert_eq!(n.len(), 2);
        assert_eq!(n[1], ("eth0".to_string(), 123456, 654321));
        let ds = "   8       0 sda 4136 1316 266062 3340 4390 7466 108938 5436 0 4428 9776 0 0 0 0\n   7       0 loop0 1 0 2 0 0 0 0 0 0 0 0 0 0 0 0\n";
        let d = parse_diskstats(ds);
        assert_eq!(d[0], DiskStat { name: "sda".into(), sectors_read: 266062, sectors_written: 108938, io_ms: 4428 });
        assert!(!keep_disk("loop0", false));
        assert!(keep_disk("nvme0n1", false));
    }

    #[test]
    fn mounts() {
        let s = "sysfs /sys sysfs rw 0 0\nproc /proc proc rw 0 0\n/dev/sda1 / ext4 rw 0 0\ntmpfs /run tmpfs rw 0 0\n/dev/sda1 /var/lib/docker/overlay2 ext4 rw 0 0\n/dev/sdb1 /mnt/my\\040data xfs rw 0 0\n/dev/sda1 /srv/bind ext4 rw 0 0\noverlay /var/lib/docker/overlay2/x/merged overlay rw 0 0\n";
        let m = filter_mounts(&parse_mounts(s));
        let names: Vec<&str> = m.iter().map(|m| m.mount.as_str()).collect();
        assert_eq!(names, vec!["/", "/mnt/my data"]);
        // Container: root on overlay is kept.
        let m = filter_mounts(&parse_mounts("overlay / overlay rw 0 0\nproc /proc proc rw 0 0\n"));
        assert_eq!(m.len(), 1);
    }

    #[test]
    fn pid_stat() {
        let s = "1234 (my (weird) proc) S 1 1234 1234 0 -1 4194560 1000 0 0 0 250 50 0 0 20 0 4 0 12345 123456789 2048 18446744073709551615 1 1 0 0 0 0 0 4096 0 0 0 0 17 3 0 0 0 0 0";
        let p = parse_pid_stat(s).unwrap();
        assert_eq!(p.pid, 1234);
        assert_eq!(p.comm, "my (weird) proc");
        assert_eq!(p.state, 'S');
        assert_eq!(p.ticks, 300);
        assert_eq!(p.rss_pages, 2048);
        assert!(parse_pid_stat("12 )x( S").is_none());
        assert!(parse_pid_stat("garbage").is_none());
    }

    #[test]
    fn rfc3339() {
        assert_eq!(parse_rfc3339("2024-02-29T12:30:15.123456789Z"), Some(1709209815));
        assert_eq!(parse_rfc3339("2024-02-29T14:30:15+02:00"), Some(1709209815));
        assert_eq!(parse_rfc3339("0001-01-01T00:00:00Z"), None);
    }

    #[test]
    fn failed_units() {
        let s = "● nginx.service loaded failed failed A high performance web server\nfoo.timer loaded failed failed Foo\n";
        assert_eq!(parse_failed_units(s), vec!["nginx.service", "foo.timer"]);
    }
}
