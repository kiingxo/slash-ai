//! "Time machine": tracked config files are versioned into the store when they
//! change; tracked git repos produce `deploy` events when HEAD moves.

use crate::rpc::{self, Ctx, Reply};
use crate::store::{self, Entry, Store};
use crate::util::{self, RpcError, RpcResult};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const MAX_TRACKED_FILE: u64 = 1024 * 1024;
const MAX_FILES_PER_ROOT: usize = 5000;
const MAX_DEPTH: usize = 6;
const SKIP_DIR_NAMES: &[&str] = &[".git", "node_modules", "vendor", ".venv", "venv", "__pycache__", ".cache", "target", "dist", "build", ".next", "logs", "log", "tmp"];

#[derive(Serialize, Deserialize, Default)]
pub struct Config {
    pub paths: Vec<String>,
}

#[derive(Serialize, Deserialize, Default, Clone)]
pub struct FileState {
    pub sha: Option<String>,
    pub size: u64,
    pub mtime: i64,
}

#[derive(Serialize, Deserialize, Default, Clone)]
pub struct RepoState {
    pub head: String,
    #[serde(default)]
    pub subject: String,
    #[serde(default)]
    pub branch: String,
}

#[derive(Serialize, Deserialize, Default)]
pub struct State {
    pub files: BTreeMap<String, FileState>,
    pub repos: BTreeMap<String, RepoState>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct DeployEvent {
    pub ts: u64,
    pub repo: String,
    pub sha: String,
    pub prev_sha: Option<String>,
    pub subject: String,
    pub branch: String,
}

fn config_path() -> PathBuf {
    util::slash_dir().join("track.json")
}
fn state_path() -> PathBuf {
    util::slash_dir().join("track-state.json")
}
pub fn deploys_path() -> PathBuf {
    util::slash_dir().join("deploys.jsonl")
}

pub fn load_config() -> Config {
    fs::read(config_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn load_state() -> State {
    fs::read(state_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn save_state(s: &State) {
    if let Ok(b) = serde_json::to_vec(s) {
        let _ = util::write_atomic_simple(&state_path(), &b);
    }
}

pub fn is_repo(dir: &Path) -> bool {
    dir.join(".git").exists()
}

fn git_dir(repo: &Path) -> Option<PathBuf> {
    let g = repo.join(".git");
    let md = fs::metadata(&g).ok()?;
    if md.is_dir() {
        return Some(g);
    }
    // Worktrees / submodules: ".git" file with "gitdir: <path>"
    let s = fs::read_to_string(&g).ok()?;
    let p = s.trim().strip_prefix("gitdir:")?.trim();
    let p = PathBuf::from(p);
    Some(if p.is_absolute() { p } else { util::normalize(&repo.join(p)) })
}

/// (head sha, branch name or "")
pub fn read_head(repo: &Path) -> Option<(String, String)> {
    let gd = git_dir(repo)?;
    let head = fs::read_to_string(gd.join("HEAD")).ok()?;
    let head = head.trim();
    if let Some(r) = head.strip_prefix("ref:") {
        let r = r.trim();
        if r.contains("..") {
            return None;
        }
        let branch = r.strip_prefix("refs/heads/").unwrap_or(r).to_string();
        // A worktree's refs live in the common dir.
        let common = fs::read_to_string(gd.join("commondir")).ok().map(|c| util::normalize(&gd.join(c.trim()))).unwrap_or_else(|| gd.clone());
        for base in [&gd, &common] {
            if let Ok(s) = fs::read_to_string(base.join(r)) {
                let s = s.trim().to_string();
                if s.len() >= 40 {
                    return Some((s, branch));
                }
            }
            if let Ok(packed) = fs::read_to_string(base.join("packed-refs")) {
                for l in packed.lines() {
                    if let Some((sha, name)) = l.split_once(' ') {
                        if name.trim() == r {
                            return Some((sha.to_string(), branch));
                        }
                    }
                }
            }
        }
        return None;
    }
    if head.len() >= 40 && head.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Some((head.to_string(), String::new()));
    }
    None
}

/// Commit subject: loose object → `git log` → reflog message.
pub fn commit_subject(repo: &Path, sha: &str) -> String {
    if !sha.bytes().all(|c| c.is_ascii_hexdigit()) || sha.len() < 40 {
        return String::new();
    }
    if let Some(gd) = git_dir(repo) {
        let p = gd.join("objects").join(&sha[..2]).join(&sha[2..]);
        if let Ok(f) = File::open(&p) {
            let mut data = Vec::new();
            if flate2::read::ZlibDecoder::new(f).take(1 << 20).read_to_end(&mut data).is_ok() {
                if let Some(s) = parse_commit_subject(&data) {
                    return s;
                }
            }
        }
    }
    let rs = repo.to_string_lossy().into_owned();
    if let Ok(o) = util::run_cmd("git", &["-c", "safe.directory=*", "-C", &rs, "log", "-1", "--format=%s", sha], Duration::from_secs(5), 4096) {
        let s = String::from_utf8_lossy(&o.stdout).trim().to_string();
        if o.status == Some(0) && !s.is_empty() {
            return util::trunc_chars(&s, 200);
        }
    }
    reflog(repo, 1).last().map(|e| e.message.clone()).unwrap_or_default()
}

pub fn parse_commit_subject(obj: &[u8]) -> Option<String> {
    let nul = memchr::memchr(0, obj)?;
    if !obj.starts_with(b"commit ") {
        return None;
    }
    let body = String::from_utf8_lossy(&obj[nul + 1..]);
    let msg = body.split_once("\n\n")?.1;
    Some(util::trunc_chars(msg.lines().next().unwrap_or("").trim(), 200))
}

pub struct ReflogEntry {
    pub old: String,
    pub new: String,
    pub ts: i64,
    pub message: String,
}

pub fn parse_reflog(s: &str) -> Vec<ReflogEntry> {
    s.lines()
        .filter_map(|l| {
            let (left, msg) = l.split_once('\t').unwrap_or((l, ""));
            let mut it = left.split(' ');
            let old = it.next()?.to_string();
            let new = it.next()?.to_string();
            let toks: Vec<&str> = left.rsplitn(3, ' ').collect();
            let ts = toks.get(1)?.parse().ok()?;
            Some(ReflogEntry { old, new, ts, message: msg.trim().to_string() })
        })
        .collect()
}

/// Last `n` reflog entries of HEAD.
pub fn reflog(repo: &Path, n: usize) -> Vec<ReflogEntry> {
    let Some(gd) = git_dir(repo) else { return Vec::new() };
    let Ok(s) = fs::read_to_string(gd.join("logs/HEAD")) else { return Vec::new() };
    let mut v = parse_reflog(&s);
    let start = v.len().saturating_sub(n);
    v.split_off(start)
}

fn is_binary_head(data: &[u8]) -> bool {
    memchr::memchr(0, &data[..data.len().min(8192)]).is_some()
}

#[derive(Default, Debug)]
pub struct ScanResult {
    pub files: usize,
    pub changed: usize,
    pub deploys: usize,
    pub roots: usize,
}

struct Scanner<'a> {
    st: &'a Store,
    state: State,
    /// path -> sha256 of its newest journal entry (loaded lazily).
    latest: Option<std::collections::HashMap<String, Option<String>>>,
    seen: HashSet<String>,
    res: ScanResult,
}

impl<'a> Scanner<'a> {
    fn journal(&mut self, path: &str, prev: Option<String>, sha: Option<String>, size: u64, reason: Option<&str>) {
        let e = Entry {
            version_id: store::new_version_id(),
            ts: util::now_s(),
            path: path.to_string(),
            prev_sha256: prev,
            sha256: sha,
            op: "tracked".into(),
            reason: reason.map(String::from),
            size: Some(size),
            prev_mode: None,
            stored: true,
            user: None,
        };
        let _ = self.st.append(&e);
    }

    fn check_file(&mut self, path: &Path, md: &fs::Metadata) {
        let key = path.to_string_lossy().into_owned();
        self.seen.insert(key.clone());
        self.res.files += 1;
        if md.len() > MAX_TRACKED_FILE || util::is_secret_path(path) {
            return;
        }
        let prev = self.state.files.get(&key).cloned();
        if let Some(p) = &prev {
            if p.size == md.len() && p.mtime == md.mtime() {
                return;
            }
        }
        let Ok(data) = fs::read(path) else { return };
        if is_binary_head(&data) {
            self.state.files.insert(key, FileState { sha: None, size: md.len(), mtime: md.mtime() });
            return;
        }
        let sha = util::sha256_bytes(&data);
        let prev_sha = prev.as_ref().and_then(|p| p.sha.clone());
        // Already journaled (e.g. written through slashd's fs.write)? Then only update state.
        let latest = self.latest.get_or_insert_with(|| {
            let mut m = std::collections::HashMap::new();
            for e in self.st.entries() {
                m.insert(e.path, e.sha256);
            }
            m
        });
        let known = prev.is_some() && latest.get(&key).map_or(false, |s| s.as_deref() == Some(sha.as_str()));
        if prev_sha.as_deref() != Some(sha.as_str()) && !known {
            if self.st.put_with_sha(&data, &sha).is_ok() {
                let reason = if prev.is_none() { Some("baseline") } else { None };
                self.journal(&key, prev_sha, Some(sha.clone()), data.len() as u64, reason);
                if prev.is_some() {
                    self.res.changed += 1;
                }
            }
        }
        self.state.files.insert(key, FileState { sha: Some(sha), size: md.len(), mtime: md.mtime() });
    }

    fn walk(&mut self, root: &Path) {
        let mut stack = vec![(root.to_path_buf(), 0usize)];
        let mut count = 0;
        while let Some((dir, depth)) = stack.pop() {
            let Ok(rd) = fs::read_dir(&dir) else { continue };
            for e in rd.flatten() {
                let name = e.file_name().to_string_lossy().into_owned();
                let Ok(ft) = e.file_type() else { continue };
                let path = e.path();
                if ft.is_dir() {
                    if depth + 1 < MAX_DEPTH && !SKIP_DIR_NAMES.contains(&name.as_str()) {
                        stack.push((path, depth + 1));
                    }
                } else if ft.is_file() {
                    if util::is_secret_name(&name) || name.ends_with(".swp") || name.ends_with('~') || name.ends_with(".log") {
                        continue;
                    }
                    if let Ok(md) = e.metadata() {
                        self.check_file(&path, &md);
                    }
                    count += 1;
                    if count >= MAX_FILES_PER_ROOT {
                        return;
                    }
                }
            }
        }
    }

    fn check_repo(&mut self, repo: &Path) {
        let key = repo.to_string_lossy().into_owned();
        let Some((head, branch)) = read_head(repo) else { return };
        let prev = self.state.repos.get(&key).cloned();
        if prev.as_ref().map(|p| p.head == head).unwrap_or(false) {
            return;
        }
        let subject = commit_subject(repo, &head);
        if let Some(p) = &prev {
            let ev = DeployEvent { ts: util::now_s(), repo: key.clone(), sha: head.clone(), prev_sha: Some(p.head.clone()), subject: subject.clone(), branch: branch.clone() };
            append_deploy(&ev);
            self.res.deploys += 1;
        }
        self.state.repos.insert(key, RepoState { head, subject, branch });
    }
}

fn append_deploy(ev: &DeployEvent) {
    use std::io::Write;
    if let Ok(mut line) = serde_json::to_vec(ev) {
        line.push(b'\n');
        let _ = fs::create_dir_all(util::slash_dir());
        if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(deploys_path()) {
            let _ = f.write_all(&line);
        }
    }
}

pub fn load_deploys() -> Vec<DeployEvent> {
    fs::read_to_string(deploys_path()).map(|s| s.lines().filter_map(|l| serde_json::from_str(l).ok()).collect()).unwrap_or_default()
}

/// Run one scan of all tracked paths (serialised across processes with flock).
pub fn scan(st: &Store) -> ScanResult {
    let cfg = load_config();
    let _ = fs::create_dir_all(util::slash_dir());
    let lock = File::create(util::slash_dir().join("track.lock")).ok();
    if let Some(l) = &lock {
        unsafe {
            libc::flock(l.as_raw_fd(), libc::LOCK_EX);
        }
    }
    let mut sc = Scanner { st, state: load_state(), latest: None, seen: HashSet::new(), res: ScanResult::default() };
    let mut roots: Vec<String> = Vec::new();
    for p in &cfg.paths {
        let path = PathBuf::from(p);
        roots.push(p.clone());
        sc.res.roots += 1;
        match fs::metadata(&path) {
            Ok(md) if md.is_file() => sc.check_file(&path, &md),
            Ok(md) if md.is_dir() => {
                if is_repo(&path) {
                    sc.check_repo(&path);
                } else {
                    sc.walk(&path);
                }
            }
            _ => {}
        }
    }
    // Deletions: previously-known files under a tracked root that vanished.
    let gone: Vec<(String, FileState)> = sc
        .state
        .files
        .iter()
        .filter(|(k, _)| !sc.seen.contains(*k))
        .filter(|(k, _)| roots.iter().any(|r| *k == r || (k.starts_with(r.as_str()) && k.as_bytes().get(r.len()) == Some(&b'/'))))
        .filter(|(k, _)| fs::symlink_metadata(k).is_err())
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    for (k, v) in gone {
        if v.sha.is_some() {
            sc.journal(&k, v.sha.clone(), None, 0, Some("deleted"));
            sc.res.changed += 1;
        }
        sc.state.files.remove(&k);
    }
    // Forget state for roots that are no longer tracked.
    sc.state.files.retain(|k, _| roots.iter().any(|r| k == r || (k.starts_with(r.as_str()) && k.as_bytes().get(r.len()) == Some(&b'/'))));
    sc.state.repos.retain(|k, _| roots.contains(k));
    save_state(&sc.state);
    if let Some(l) = &lock {
        unsafe {
            libc::flock(l.as_raw_fd(), libc::LOCK_UN);
        }
    }
    sc.res
}

// ---------------------------------------------------------------------------
// Suggestions

pub fn suggest() -> Vec<Value> {
    let mut out: Vec<Value> = Vec::new();
    let mut seen = HashSet::new();
    let mut add = |out: &mut Vec<Value>, p: &Path, kind: &str| {
        let s = p.to_string_lossy().into_owned();
        if seen.insert(s.clone()) {
            out.push(json!({"path": s, "kind": kind}));
        }
    };
    for p in [
        "/etc/nginx", "/etc/caddy", "/etc/systemd/system", "/etc/apache2", "/etc/httpd", "/etc/haproxy", "/etc/traefik",
        "/etc/docker/daemon.json", "/etc/crontab", "/etc/cron.d", "/etc/ssh/sshd_config", "/etc/fstab", "/etc/hosts",
        "/etc/redis", "/etc/postgresql", "/etc/mysql", "/etc/supervisor", "/etc/logrotate.d", "/etc/sysctl.conf", "/etc/ufw",
    ] {
        if Path::new(p).exists() {
            add(&mut out, Path::new(p), "config");
        }
    }
    let home = util::home_dir();
    let mut roots: Vec<PathBuf> = vec![PathBuf::from("/srv"), PathBuf::from("/opt"), PathBuf::from("/var/www")];
    if home != Path::new("/") {
        roots.push(home);
    }
    let mut budget = 5000usize;
    for root in roots {
        let mut stack = vec![(root, 0usize)];
        while let Some((dir, depth)) = stack.pop() {
            if budget == 0 {
                break;
            }
            budget -= 1;
            let Ok(rd) = fs::read_dir(&dir) else { continue };
            if depth > 0 && is_repo(&dir) {
                add(&mut out, &dir, "repo");
            }
            for e in rd.flatten() {
                let name = e.file_name().to_string_lossy().into_owned();
                let Ok(ft) = e.file_type() else { continue };
                if ft.is_file() {
                    let lname = name.to_ascii_lowercase();
                    if matches!(lname.as_str(), "docker-compose.yml" | "docker-compose.yaml" | "compose.yml" | "compose.yaml") || (lname.starts_with("docker-compose.") && (lname.ends_with(".yml") || lname.ends_with(".yaml"))) {
                        add(&mut out, &e.path(), "compose");
                    }
                } else if ft.is_dir() && depth < 3 && !name.starts_with('.') && !SKIP_DIR_NAMES.contains(&name.as_str()) && name != "snap" && name != "go" {
                    stack.push((e.path(), depth + 1));
                }
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// RPC

pub fn rpc_get(_ctx: &Ctx, _p: &Value) -> RpcResult<Reply> {
    let cfg = load_config();
    let state = load_state();
    rpc::ok(json!({"paths": cfg.paths, "files_tracked": state.files.len(), "repos_tracked": state.repos.len()}))
}

pub fn rpc_set(_ctx: &Ctx, p: &Value) -> RpcResult<Reply> {
    let arr = p.get("paths").and_then(|v| v.as_array()).ok_or_else(|| RpcError::invalid("'paths' must be an array"))?;
    let mut paths: Vec<String> = Vec::new();
    let mut rejected: Vec<Value> = Vec::new();
    for v in arr.iter().take(500) {
        let Some(s) = v.as_str() else { continue };
        let pb = util::resolve_path(s)?;
        if pb == Path::new("/") || ["/proc", "/sys", "/dev", "/run"].iter().any(|x| pb.starts_with(x)) {
            rejected.push(json!({"path": s, "reason": "not allowed"}));
            continue;
        }
        if util::is_secret_path(&pb) {
            rejected.push(json!({"path": s, "reason": "secret files are never stored"}));
            continue;
        }
        let ps = pb.to_string_lossy().into_owned();
        if !paths.contains(&ps) {
            paths.push(ps);
        }
    }
    let cfg = Config { paths: paths.clone() };
    let b = serde_json::to_vec_pretty(&cfg).map_err(|e| RpcError::new("internal", e.to_string()))?;
    util::write_atomic_simple(&config_path(), &b).map_err(|e| RpcError::io(&e, &config_path()))?;
    rpc::ok(json!({"paths": paths, "rejected": rejected}))
}

pub fn rpc_suggest(_ctx: &Ctx, _p: &Value) -> RpcResult<Reply> {
    let items = suggest();
    let paths: Vec<Value> = items.iter().map(|i| i["path"].clone()).collect();
    rpc::ok(json!({"paths": paths, "items": items}))
}

pub fn rpc_scan(_ctx: &Ctx, _p: &Value) -> RpcResult<Reply> {
    let st = Store::open_default();
    let r = scan(&st);
    rpc::ok(json!({"files": r.files, "changed": r.changed, "deploys": r.deploys, "roots": r.roots}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reflog_and_commit() {
        let s = "0000000000000000000000000000000000000000 1111111111111111111111111111111111111111 Jane Doe <j@x.io> 1709209815 +0000\tclone: from github.com/x/y\n\
1111111111111111111111111111111111111111 2222222222222222222222222222222222222222 Jane Doe <j@x.io> 1709300000 -0500\tpull: Fast-forward\n";
        let r = parse_reflog(s);
        assert_eq!(r.len(), 2);
        assert_eq!(r[1].ts, 1709300000);
        assert_eq!(r[1].message, "pull: Fast-forward");
        assert!(r[1].new.starts_with("2222"));
        let obj = b"commit 123\0tree abc\nparent def\nauthor A <a> 1 +0000\ncommitter A <a> 1 +0000\n\nFix the thing\n\nLonger body\n";
        assert_eq!(parse_commit_subject(obj).unwrap(), "Fix the thing");
    }

    #[test]
    fn head_resolution() {
        let d = std::env::temp_dir().join(format!("slashd-repo-{}-{}", std::process::id(), util::now_ms()));
        fs::create_dir_all(d.join(".git/refs/heads")).unwrap();
        fs::write(d.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        let sha = "a".repeat(40);
        fs::write(d.join(".git/packed-refs"), format!("# pack-refs\n{} refs/heads/main\n", sha)).unwrap();
        assert_eq!(read_head(&d).unwrap(), (sha.clone(), "main".to_string()));
        let sha2 = "b".repeat(40);
        fs::write(d.join(".git/refs/heads/main"), format!("{}\n", sha2)).unwrap();
        assert_eq!(read_head(&d).unwrap().0, sha2);
        let _ = fs::remove_dir_all(&d);
    }
}
