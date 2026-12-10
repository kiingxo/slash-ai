//! Content-addressed version store + append-only journal.
//!
//! Layout (under `<root>` = ~/.slash/store):
//!   objects/<aa>/<sha256>   zlib-compressed content, addressed by the sha256 of the *uncompressed* bytes
//!   journal.jsonl           one JSON entry per line, appended with O_APPEND + flock + fsync

use crate::util::{self, RpcError, RpcResult};
use flate2::read::ZlibDecoder;
use flate2::write::ZlibEncoder;
use flate2::Compression;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};

/// Objects bigger than this are not stored (the journal still records their hashes).
pub const MAX_OBJECT: u64 = 32 * 1024 * 1024;
pub const DEFAULT_CAP: u64 = 200 * 1024 * 1024;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Entry {
    pub version_id: String,
    pub ts: u64,
    pub path: String,
    pub prev_sha256: Option<String>,
    pub sha256: Option<String>,
    /// write | delete | tracked
    pub op: String,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub size: Option<u64>,
    /// Permission bits of the previous version (octal string), used by restore.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prev_mode: Option<String>,
    /// False when the content could not / must not be stored (secret, too large).
    #[serde(default = "yes")]
    pub stored: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
}

fn yes() -> bool {
    true
}

pub struct Store {
    pub root: PathBuf,
}

static COUNTER: AtomicU32 = AtomicU32::new(0);

pub fn new_version_id() -> String {
    let c = COUNTER.fetch_add(1, Ordering::Relaxed);
    let mix = (std::process::id().wrapping_mul(2654435761)) ^ c.wrapping_mul(40503) ^ (util::now_ms() as u32).rotate_left(7);
    format!("{:011x}{:05x}", util::now_ms(), mix & 0xfffff)
}

impl Store {
    pub fn open_default() -> Store {
        Store { root: util::slash_dir().join("store") }
    }

    pub fn object_path(&self, sha: &str) -> Option<PathBuf> {
        if !util::is_sha256(sha) {
            return None;
        }
        Some(self.root.join("objects").join(&sha[..2]).join(sha))
    }

    #[allow(dead_code)]
    pub fn has(&self, sha: &str) -> bool {
        self.object_path(sha).map(|p| p.exists()).unwrap_or(false)
    }

    /// Store bytes; returns the sha256. Idempotent.
    #[allow(dead_code)]
    pub fn put(&self, data: &[u8]) -> io::Result<String> {
        let sha = util::sha256_bytes(data);
        self.put_with_sha(data, &sha)?;
        Ok(sha)
    }

    pub fn put_with_sha(&self, data: &[u8], sha: &str) -> io::Result<()> {
        let path = self.object_path(sha).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "bad sha"))?;
        if path.exists() {
            // Touch so pruning treats it as recently used.
            let _ = File::options().append(true).open(&path).and_then(|f| f.set_modified(std::time::SystemTime::now()));
            return Ok(());
        }
        let dir = path.parent().unwrap();
        fs::create_dir_all(dir)?;
        set_private(&self.root);
        let tmp = dir.join(format!(".tmp-{}-{}", std::process::id(), COUNTER.fetch_add(1, Ordering::Relaxed)));
        {
            let f = OpenOptions::new().write(true).create_new(true).mode_private().open(&tmp)?;
            let mut enc = ZlibEncoder::new(f, Compression::new(6));
            enc.write_all(data)?;
            let f = enc.finish()?;
            f.sync_all()?;
        }
        fs::rename(&tmp, &path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            e
        })
    }

    pub fn get(&self, sha: &str) -> RpcResult<Vec<u8>> {
        let path = self.object_path(sha).ok_or_else(|| RpcError::invalid("invalid sha256"))?;
        let f = File::open(&path).map_err(|e| {
            if e.kind() == io::ErrorKind::NotFound {
                RpcError::new("not_found", format!("object {} is not in the store (never stored or pruned)", sha))
            } else {
                RpcError::io(&e, &path)
            }
        })?;
        let mut out = Vec::new();
        ZlibDecoder::new(f).take(MAX_OBJECT + 1).read_to_end(&mut out).map_err(|e| RpcError::new("corrupt", format!("object {}: {}", sha, e)))?;
        if util::sha256_bytes(&out) != sha {
            return Err(RpcError::new("corrupt", format!("object {} failed verification", sha)));
        }
        Ok(out)
    }

    pub fn journal_path(&self) -> PathBuf {
        self.root.join("journal.jsonl")
    }

    pub fn append(&self, e: &Entry) -> io::Result<()> {
        fs::create_dir_all(&self.root)?;
        set_private(&self.root);
        let mut line = serde_json::to_vec(e).map_err(|e| io::Error::new(io::ErrorKind::Other, e))?;
        line.push(b'\n');
        let mut f = OpenOptions::new().create(true).append(true).mode_private().open(self.journal_path())?;
        let fd = f.as_raw_fd();
        unsafe {
            libc::flock(fd, libc::LOCK_EX);
        }
        let r = f.write_all(&line).and_then(|_| f.sync_data());
        unsafe {
            libc::flock(fd, libc::LOCK_UN);
        }
        r
    }

    /// All journal entries, oldest first. Malformed lines are skipped.
    pub fn entries(&self) -> Vec<Entry> {
        let Ok(s) = fs::read_to_string(self.journal_path()) else { return Vec::new() };
        s.lines().filter_map(|l| serde_json::from_str::<Entry>(l).ok()).collect()
    }

    pub fn find(&self, version_id: &str) -> Option<Entry> {
        self.entries().into_iter().rev().find(|e| e.version_id == version_id)
    }

    /// Total bytes used by objects and the number of objects.
    pub fn usage(&self) -> (u64, u64) {
        let mut bytes = 0;
        let mut n = 0;
        if let Ok(rd) = fs::read_dir(self.root.join("objects")) {
            for d in rd.flatten() {
                if let Ok(rd2) = fs::read_dir(d.path()) {
                    for f in rd2.flatten() {
                        if let Ok(md) = f.metadata() {
                            if md.is_file() {
                                bytes += md.len();
                                n += 1;
                            }
                        }
                    }
                }
            }
        }
        let j = fs::metadata(self.journal_path()).map(|m| m.len()).unwrap_or(0);
        (bytes + j, n)
    }

    /// Remove oldest objects until under `cap` bytes, never removing the
    /// current (latest) version of any path, nor the previous version referenced
    /// by each path's latest entry (so the most recent change can always be undone).
    pub fn prune(&self, cap: u64) -> io::Result<u64> {
        let (used, _) = self.usage();
        if used <= cap {
            return Ok(0);
        }
        let entries = self.entries();
        let mut latest: HashMap<&str, &Entry> = HashMap::new();
        for e in &entries {
            latest.insert(e.path.as_str(), e);
        }
        let mut protected: HashSet<&str> = HashSet::new();
        for e in latest.values() {
            if let Some(s) = &e.sha256 {
                protected.insert(s);
            }
            if let Some(s) = &e.prev_sha256 {
                protected.insert(s);
            }
        }
        let mut objs: Vec<(std::time::SystemTime, u64, PathBuf, String)> = Vec::new();
        if let Ok(rd) = fs::read_dir(self.root.join("objects")) {
            for d in rd.flatten() {
                if let Ok(rd2) = fs::read_dir(d.path()) {
                    for f in rd2.flatten() {
                        let name = f.file_name().to_string_lossy().into_owned();
                        if let Ok(md) = f.metadata() {
                            if name.starts_with(".tmp-") {
                                // Stale temp file from a crash: remove if older than an hour.
                                if md.modified().map(|m| m.elapsed().map(|e| e.as_secs() > 3600).unwrap_or(false)).unwrap_or(false) {
                                    let _ = fs::remove_file(f.path());
                                }
                                continue;
                            }
                            objs.push((md.modified().unwrap_or(std::time::UNIX_EPOCH), md.len(), f.path(), name));
                        }
                    }
                }
            }
        }
        objs.sort_by_key(|o| o.0);
        let mut cur = used;
        let mut freed = 0;
        for (_, len, path, name) in objs {
            if cur <= cap {
                break;
            }
            if protected.contains(name.as_str()) {
                continue;
            }
            if fs::remove_file(&path).is_ok() {
                cur = cur.saturating_sub(len);
                freed += len;
            }
        }
        Ok(freed)
    }
}

fn set_private(dir: &Path) {
    use std::os::unix::fs::PermissionsExt;
    if let Ok(md) = fs::metadata(dir) {
        if md.permissions().mode() & 0o077 != 0 {
            let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
        }
    }
}

trait PrivateMode {
    fn mode_private(&mut self) -> &mut Self;
}
impl PrivateMode for OpenOptions {
    fn mode_private(&mut self) -> &mut Self {
        use std::os::unix::fs::OpenOptionsExt;
        self.mode(0o600)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    pub fn tmpdir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("slashd-test-{}-{}-{}", name, std::process::id(), util::now_ms()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn entry(path: &str, prev: Option<&str>, sha: Option<&str>) -> Entry {
        Entry {
            version_id: new_version_id(),
            ts: util::now_s(),
            path: path.into(),
            prev_sha256: prev.map(String::from),
            sha256: sha.map(String::from),
            op: "write".into(),
            reason: None,
            size: None,
            prev_mode: None,
            stored: true,
            user: None,
        }
    }

    #[test]
    fn put_get_journal() {
        let st = Store { root: tmpdir("store") };
        let sha = st.put(b"hello world").unwrap();
        assert_eq!(sha, util::sha256_bytes(b"hello world"));
        assert!(st.has(&sha));
        assert_eq!(st.get(&sha).unwrap(), b"hello world");
        assert_eq!(st.put(b"hello world").unwrap(), sha);
        assert!(st.get("../../etc/passwd").is_err());
        assert_eq!(st.get(&util::sha256_bytes(b"nope")).unwrap_err().code, "not_found");

        let e = entry("/etc/x", None, Some(&sha));
        st.append(&e).unwrap();
        st.append(&entry("/etc/y", Some(&sha), None)).unwrap();
        let all = st.entries();
        assert_eq!(all.len(), 2);
        assert_eq!(all[0], e);
        assert_eq!(st.find(&e.version_id).unwrap().path, "/etc/x");
        let _ = fs::remove_dir_all(&st.root);
    }

    #[test]
    fn version_ids_unique() {
        let mut s = HashSet::new();
        for _ in 0..1000 {
            assert!(s.insert(new_version_id()));
        }
    }

    #[test]
    fn prune_keeps_latest() {
        let st = Store { root: tmpdir("prune") };
        // Incompressible-ish payloads so sizes are meaningful.
        let mk = |seed: u8| -> Vec<u8> { (0..20000u32).map(|i| ((i.wrapping_mul(2654435761u32) >> 13) as u8) ^ seed).collect() };
        let a = st.put(&mk(1)).unwrap();
        let b = st.put(&mk(2)).unwrap();
        let c = st.put(&mk(3)).unwrap();
        let d = st.put(&mk(4)).unwrap();
        // Make ordering deterministic: a oldest.
        for (i, sha) in [&a, &b, &c, &d].iter().enumerate() {
            let f = File::options().append(true).open(st.object_path(sha).unwrap()).unwrap();
            f.set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1000 + i as u64)).unwrap();
        }
        st.append(&entry("/p", None, Some(&a))).unwrap();
        st.append(&entry("/p", Some(&a), Some(&b))).unwrap();
        st.append(&entry("/p", Some(&b), Some(&c))).unwrap();
        st.append(&entry("/q", None, Some(&d))).unwrap();
        st.prune(1).unwrap();
        assert!(!st.has(&a));
        assert!(st.has(&b), "prev of latest kept");
        assert!(st.has(&c), "latest kept");
        assert!(st.has(&d), "latest of other path kept");
        let _ = fs::remove_dir_all(&st.root);
    }
}
